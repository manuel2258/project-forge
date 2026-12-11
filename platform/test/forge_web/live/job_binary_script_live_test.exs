defmodule ForgeWeb.JobBinaryScriptLiveTest do
  @moduledoc """
  A command's page when its script is not text (`docs/design/ui.md` § The job page): an `.exe` a
  Windows command runs is not drawn as a `<pre>` of bytes, and a script that is text is.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.GitFixtures
  import Phoenix.LiveViewTest

  alias Forge.Jobs.Commands
  alias Forge.{Projects, Tickets}

  setup :register_and_log_in_user

  @workflow """
  version: 1
  initial: parity
  defaults:
    os: windows
  commands:
    build: { run: .forge/commands/build.ps1, timeout: 5m }
    tool: { run: .forge/commands/tool.exe, timeout: 5m }
  states:
    parity:
      prompt: agents/implement.md
      produces: [implementation.md]
      budget: { turns: 20, tokens: 400k }
    checking:
      invoke: [build, tool]
      exit: { "0": done, "*": failed }
    review_ready: {}
  transitions:
    - { from: parity, to: checking }
    - { from: checking, to: review_ready }
    - { from: checking, to: parity, when: failed, max: 3 }
  limits: { ticket_tokens: 5M }
  """

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "bin-#{System.unique_integer([:positive])}",
          repo_path:
            seeded_repo(%{
              ".forge/workflow.yml" => @workflow,
              ".forge/commands/build.ps1" => "Write-Host 'building'\\n",
              ".forge/commands/tool.exe" => <<0xFF, 0xFE, 0x00, 0x01, 0x80>>
            })
        },
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Match the old binary"}, {:user, user.id})
    %{project: project, ticket: ticket}
  end

  defp command(ticket, name) do
    {:ok, job} =
      Commands.insert(Forge.Repo, ticket, Tickets.workflow(ticket), %{
        command: name,
        args: [],
        at: ticket.workflow_commit,
        state: "checking",
        parent: nil,
        batch: Ecto.UUID.generate(),
        concurrent: nil
      })

    job
  end

  defp page(conn, project, ticket, job),
    do: live(conn, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}")

  test "a script that is not text is said to be binary, with its size, and not drawn", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    {:ok, view, _html} = page(conn, project, ticket, command(ticket, "tool"))

    assert view |> element("#command-script-binary") |> render() =~ "binary script, 5 bytes"
    refute has_element?(view, "#command-script")
  end

  test "a script that is text is drawn as it always was", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    {:ok, view, _html} = page(conn, project, ticket, command(ticket, "build"))

    assert has_element?(view, "#command-script", "Write-Host 'building'")
    refute has_element?(view, "#command-script-binary")
  end

  test "a Windows command's page names its machine's operating system once it has run", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    job = command(ticket, "build")
    assert job.os == :windows

    worker = Forge.FakeWorker.connect()
    assignment = Forge.FakeWorker.assign(job, worker)
    {:ok, _} = Forge.FakeWorker.finish_command(assignment, 0)

    {:ok, view, _html} = page(conn, project, ticket, job)
    short = String.slice(worker.id, 0, 8)
    assert has_element?(view, ".job-back-row", "machine #{short} · windows")
  end
end
