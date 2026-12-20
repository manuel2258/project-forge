defmodule ForgeWeb.StartSwitchLiveTest do
  @moduledoc """
  How the next attempt begins, chosen on the ticket page's sheet (`docs/design/ui.md` § How a
  return starts): the switch under Extend and Run again, what it opens on, the line that says what
  the picked word does, that the choice is held across a rejoin and acted on, and the job page's
  words for how an attempt began.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import ForgeTest.Way, only: [open!: 1]
  import Forge.ForgeFixtures, only: [funded!: 1]
  import Forge.GitFixtures

  alias Forge.{FakeWorker, Jobs, Projects, Repo, Tickets}
  alias Forge.Jobs.Job

  @workflow """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      inputs: [ticket]
      produces: [implementation.md]
      budget: { turns: 150, tokens: 12M }
    review_ready: {}
  transitions:
    - { from: implementing, to: review_ready }
  limits:
    ticket_tokens: 100M
  """

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "start-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => @workflow})
        },
        user
      )

    funded!(project)
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    job = run_out(ticket, FakeWorker.connect())

    %{project: project, ticket: Tickets.get!(ticket.id), job: job}
  end

  defp run_out(ticket, worker) do
    [job] = ticket.id |> Jobs.for_ticket() |> Enum.filter(&(&1.status == :pending))
    assignment = FakeWorker.assign(job, worker)

    {:ok, job} =
      FakeWorker.finish(assignment, "max_budget",
        written: %{},
        harness: %{
          "session_id" => "sess-42",
          "session_blob" => assignment["store"]["session_prefix"] <> "1.jsonl",
          "version" => "2.1.284",
          "usage" => 12_000_000,
          "context_tokens" => 412_000
        }
      )

    job
  end

  defp page(conn, project, ticket), do: live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

  defp pick(view, way, params \\ %{}) do
    unless has_element?(view, "#way-sheet"), do: open!(view)
    view |> form("#way-sheet-form", Map.put(params, "way", way)) |> render_change()
  end

  defp radio(word), do: ~s(#way-start-switch input[name="start"][value="#{word}"])

  defp pending(ticket) do
    [job] = ticket.id |> Jobs.for_ticket() |> Enum.filter(&(&1.status == :pending))
    job
  end

  describe "Extend" do
    test "has three ways, opens on carrying on and says what it does", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "extend")

      assert has_element?(view, radio("auto"))
      assert has_element?(view, radio("resume") <> "[checked]")
      assert has_element?(view, radio("compact"))
      refute has_element?(view, radio("fresh"))

      assert has_element?(view, "#way-start-label", "How it carries on")
      assert has_element?(view, "#way-start-says", "Carries on from attempt #1's session")
      assert has_element?(view, "#way-start-says", "412k")
      assert has_element?(view, ~s(#way-start-says[title="412,000 tokens"]))
    end

    test "a picked way is held, drawn again, and acted on", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "extend", %{"start" => "compact"})

      assert has_element?(view, radio("compact") <> "[checked]")
      assert has_element?(view, "#way-start-says", "Compacts attempt #1's session first")

      view
      |> form("#way-sheet-form", %{"way" => "extend", "start" => "compact"})
      |> render_submit()

      assert %{start: :compact, start_by: :person} = Jobs.Extensions.current(ctx.job.id)
    end
  end

  describe "Run again" do
    test "has four ways and opens on fresh", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "again")

      for word <- ~w(auto resume compact fresh), do: assert(has_element?(view, radio(word)))
      assert has_element?(view, "#way-start-label", "How it starts")
      assert has_element?(view, radio("fresh") <> "[checked]")
      assert has_element?(view, "#way-start-says", "Starts fresh")
      refute has_element?(view, "#way-start-says", "Carries on")
    end

    test "a choice made for Extend is not carried to Run again", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "extend", %{"start" => "compact"})
      pick(view, "again")

      assert has_element?(view, radio("fresh") <> "[checked]")
      refute has_element?(view, radio("compact") <> "[checked]")
    end

    test "left alone, starts fresh, and the job says a person chose it", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "again")
      view |> form("#way-sheet-form", %{"way" => "again"}) |> render_submit()

      assert %Job{start: :fresh, start_by: :person, resume_from_id: nil} = pending(ctx.ticket)
    end

    test "a carried way starts the new attempt on the session, and its page says how", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "again", %{"start" => "compact"})

      view
      |> form("#way-sheet-form", %{"way" => "again", "start" => "compact"})
      |> render_submit()

      job = pending(ctx.ticket)
      assert %Job{start: :compact, start_by: :person, resume_from_id: from} = job
      assert from == ctx.job.id

      {:ok, view, _html} =
        live(ctx.conn, ~p"/tickets/#{ctx.project.name}/#{ctx.ticket.number}/jobs/#{job.id}")

      assert has_element?(view, "#job-began", "Compacted the previous attempt's session")
      assert has_element?(view, "#job-chosen-by", ctx.user.email)
    end

    # An edge's event carries no `jump` key at all, which is what the page reads the edge from.
    test "a start the workflow's transition chose names the transition on the job's page", ctx do
      {:ok, _event} =
        Forge.Events.append("transition.taken", {:user, ctx.user.id}, %{
          ticket_id: ctx.ticket.id,
          payload: %{
            "from" => "reviewing",
            "to" => "implementing",
            "outcome" => "changes_requested"
          }
        })

      # Made after the edge, whatever the second the two were written in.
      job =
        ctx.job
        |> Ecto.Changeset.change(
          start: :resume,
          start_by: :transition,
          inserted_at: DateTime.add(ctx.job.inserted_at, 3600, :second)
        )
        |> Repo.update!()

      {:ok, view, _html} =
        live(ctx.conn, ~p"/tickets/#{ctx.project.name}/#{ctx.ticket.number}/jobs/#{job.id}")

      assert has_element?(
               view,
               "#job-chosen-by",
               "the workflow, on the transition (reviewing → implementing on changes_requested)"
             )
    end

    test "a start that failed is named on the job's page, with Run again starting fresh", ctx do
      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "again", %{"start" => "compact"})

      view
      |> form("#way-sheet-form", %{"way" => "again", "start" => "compact"})
      |> render_submit()

      job = pending(ctx.ticket)
      assignment = FakeWorker.assign(job, FakeWorker.connect())
      failed = %{"step" => "compaction", "reason" => "compaction refused"}

      {:ok, _ended} =
        FakeWorker.finish(assignment, "no_start", harness: %{"start_failed" => failed})

      {:ok, view, _html} =
        live(ctx.conn, ~p"/tickets/#{ctx.project.name}/#{ctx.ticket.number}/jobs/#{job.id}")

      assert has_element?(
               view,
               "#job-start-failed",
               "The compaction failed: compaction refused. Run again starts fresh."
             )
    end

    test "says so, and offers no switch, when the attempt before kept no session", ctx do
      ctx.job |> Ecto.Changeset.change(session_blob: nil) |> Repo.update!()

      {:ok, view, _html} = page(ctx.conn, ctx.project, ctx.ticket)
      pick(view, "again")

      refute has_element?(view, "#way-start-switch")
      assert has_element?(view, "#way-start-says", "kept no session to carry on")
    end
  end
end
