defmodule ForgeWeb.TicketNowCardTest do
  @moduledoc """
  The *Now* card at the head of a ticket's Steps (`docs/design/ui.md` § Steps, ticket 107,
  criteria 10 and 20): drawn while the ticket's live job belongs to its current state, with what the
  agent last said as text, the scheduler's sentence in place of the words while the job waits for
  a machine, how long the ticket has been in its state, and kept current as the agent speaks.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.GitFixtures

  alias Forge.{Jobs, Projects, Tickets}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "nc-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    [job] = Jobs.for_ticket(ticket.id)
    %{project: project, ticket: ticket, job: job}
  end

  defp page(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  defp running!(job) do
    {:ok, job} = job |> Jobs.Job.progress_changeset(%{status: :running}) |> Forge.Repo.update()
    job
  end

  defp say(job, text, extra \\ %{}) do
    :ok =
      Jobs.record_harness_event(job.id, %{
        type: "job.harness.text",
        payload: Map.merge(%{text: text}, extra)
      })
  end

  test "a running job draws the card: the dot, the state, the job, its turns and its latest words",
       %{conn: conn, project: project, ticket: ticket, job: job} do
    running!(job)
    say(job, "Reading the lexer.")
    say(job, "Now writing the parser test.")

    {:ok, view, _html} = live(conn, page(project, ticket))

    assert has_element?(view, "#now-card .ui-run-dot[data-running]")
    assert has_element?(view, "#now-card .now-card-state", "refining")
    assert has_element?(view, "#now-card-job", "#1")
    assert has_element?(view, "#now-card-turns", "0 turns")
    assert has_element?(view, "#now-card-words", "Now writing the parser test.")
    refute has_element?(view, "#now-card-words", "Reading the lexer.")
    refute has_element?(view, "#now-card-wait")

    assert has_element?(
             view,
             ~s(#now-card-open[href="/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}"]),
             "Open the job"
           )
  end

  test "a job waiting for a machine says why in the scheduler's sentence, and nothing is said as if running",
       %{conn: conn, project: project, ticket: ticket, job: job} do
    # A job given more room (or run again) is pending with what its earlier run said still on
    # record: that was not said by the run being waited for.
    say(job, "What an earlier run said.")

    {:ok, view, _html} = live(conn, page(project, ticket))
    assert has_element?(view, "#now-card-wait", "Waiting for a machine.")

    :ok = Jobs.record_wait(job, "at_capacity", "Waiting for room: every machine is busy.")
    assert has_element?(view, "#now-card-wait", "Waiting for room")

    # Pending is not running: the dot is there and still, and there are no words and no turns —
    # not the earlier run's, and not a late one of its events heard now.
    say(job, "A late word of the earlier run.")
    assert has_element?(view, "#now-card .ui-run-dot")
    refute has_element?(view, "#now-card .ui-run-dot[data-running]")
    refute has_element?(view, "#now-card-words")
    refute has_element?(view, "#now-card-turns")
  end

  test "with no live job there is no card", %{
    conn: conn,
    project: project,
    ticket: ticket,
    job: job
  } do
    job |> Ecto.Changeset.change(status: :finished, outcome: :converged) |> Forge.Repo.update!()

    {:ok, view, _html} = live(conn, page(project, ticket))
    refute has_element?(view, "#now-card")
  end

  # The card says what is going on *in* the state the ticket is in: a live job of another state is
  # not it.
  test "a live job of another state is not the card's", %{
    conn: conn,
    project: project,
    ticket: ticket,
    job: job
  } do
    running!(job)
    job |> Ecto.Changeset.change(state: "planning") |> Forge.Repo.update!()

    {:ok, view, _html} = live(conn, page(project, ticket))
    refute has_element?(view, "#now-card")
  end

  test "it says how long the ticket has been in its state, from the event that put it there — a jump's too",
       %{conn: conn, project: project, ticket: ticket, job: job} do
    running!(job)

    Forge.Repo.insert!(%Forge.Events.Event{
      actor: %{"kind" => "system", "id" => nil},
      type: "transition.taken",
      payload: %{"from" => "planning", "to" => ticket.state, "jump" => true},
      ticket_id: ticket.id,
      project_id: ticket.project_id,
      inserted_at: DateTime.add(DateTime.utc_now(:second), -14 * 60, :second)
    })

    {:ok, view, _html} = live(conn, page(project, ticket))
    assert has_element?(view, "#now-card-since", "in refining for 14m")
  end

  # What an agent wrote is text, and a long unbroken word is the stylesheet's to keep inside the
  # card (`overflow-wrap`), not the markup's.
  test "the agent's words are drawn as text, never as markup", %{
    conn: conn,
    project: project,
    ticket: ticket,
    job: job
  } do
    running!(job)
    say(job, "<script>alert(1)</script> <b>bold</b>")

    {:ok, view, html} = live(conn, page(project, ticket))

    refute html =~ "<script>alert(1)"

    assert view |> element("#now-card-words") |> render() =~
             "&lt;script&gt;alert(1)&lt;/script&gt;"

    refute has_element?(view, "#now-card-words b")
  end

  test "an open page hears the agent speak, and a subagent's report is not the agent's words",
       %{conn: conn, project: project, ticket: ticket, job: job} do
    running!(job)
    say(job, "Reading the lexer.")

    {:ok, view, _html} = live(conn, page(project, ticket))
    assert has_element?(view, "#now-card-words", "Reading the lexer.")

    say(job, "Now writing the parser test.")
    assert has_element?(view, "#now-card-words", "Now writing the parser test.")

    say(job, "A subagent's findings.", %{parent_tool_use_id: "toolu_1"})
    assert has_element?(view, "#now-card-words", "Now writing the parser test.")
    refute has_element?(view, "#now-card-words", "A subagent's findings.")
  end
end
