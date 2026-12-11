defmodule ForgeWeb.JobReadRowTest do
  @moduledoc """
  The one line what a job reads adds to an operator page (`docs/design/tokens.md` § A job's
  access): how many versions the job opened through MCP, as a count and nothing else.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.GitFixtures

  alias Forge.{Artifacts, Jobs, Projects, Tickets}
  alias Forge.Jobs.Reads

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "arch-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    # A title that would break a layout, or inject into it, if it reached the row.
    {:ok, ticket} =
      Tickets.admit(
        project,
        %{title: "<b onclick=x>#{String.duplicate("long ", 60)}</b>"},
        :system
      )

    [job] = Jobs.for_ticket(ticket.id)
    %{project: project, ticket: ticket, job: job}
  end

  defp version_name(_version), do: "<i>plan</i>.md"

  defp row(conn, project, ticket, job) do
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}")
    view |> element(".job-read") |> render()
  end

  test "reads `nothing opened` before anything is", %{
    conn: conn,
    project: project,
    ticket: ticket,
    job: job
  } do
    html = row(conn, project, ticket, job)

    assert html =~ "read"
    assert html =~ "nothing opened"
  end

  test "counts the distinct versions opened, and shows no name", context do
    %{conn: conn, project: project, ticket: ticket, job: job} = context

    for body <- ["one", "two"] do
      {:ok, version} =
        Artifacts.record_version(
          ticket.id,
          "<i>plan</i>.md",
          :document,
          {:user, Ecto.UUID.generate()},
          %{
            content: body,
            parse: false
          }
        )

      facts = %{ticket: ticket.number, artifact: version_name(version)}
      assert Reads.record(job, version, facts) == :recorded
      assert Reads.record(job, version, facts) == :seen
    end

    html = row(conn, project, ticket, job)
    assert html =~ "2 files opened"
    refute html =~ "plan"
    refute html =~ "long"
  end

  test "draws no row of the stream for a file, however many were opened", context do
    %{conn: conn, project: project, ticket: ticket, job: job} = context

    for n <- 1..5 do
      {:ok, version} =
        Artifacts.record_version(
          ticket.id,
          "secret-name-#{n}.md",
          :document,
          {:user, Ecto.UUID.generate()},
          %{
            content: "x",
            parse: false
          }
        )

      Reads.record(job, version, %{ticket: ticket.number, artifact: "secret-name-#{n}.md"})
    end

    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}")
    html = render(view)

    assert html =~ "5 files opened"
    refute html =~ "archive_read"
    refute html =~ "version_id"
    refute html =~ "secret-name"

    {:ok, _view, ticket_html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    refute ticket_html =~ "archive_read"
    refute ticket_html =~ "version_id"
  end

  test "says `1 file opened` for one", %{conn: conn, project: project, ticket: ticket, job: job} do
    {:ok, version} =
      Artifacts.record_version(ticket.id, "plan.md", :document, {:user, Ecto.UUID.generate()}, %{
        content: "x",
        parse: false
      })

    Reads.record(job, version, %{ticket: ticket.number, artifact: "plan.md"})

    assert row(conn, project, ticket, job) =~ "1 file opened"
  end
end
