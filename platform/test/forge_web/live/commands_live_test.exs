defmodule ForgeWeb.CommandsLiveTest do
  @moduledoc """
  Commands as the operator sees them (`docs/design/ui.md` § Decide and Timeline): a row on the
  ticket's Steps with its exit status and duration, indented beneath the job that invoked it,
  and a page of its own with the script, the argument vector, the commit and the log.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{FakeWorker, Jobs, Projects, Tickets}

  @workflow """
  version: 1
  initial: implementing
  commands:
    build:
      run: .forge/commands/build.sh
      produces: build.log
      timeout: 20m
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset]
      may_invoke:
        build: { max: 3 }
      budget: { turns: 20, tokens: 400k }
    checking:
      invoke: [[build, --all, "a b"]]
      exit: { 0: done, "*": failed }
    review_ready: {}
  transitions:
    - { from: implementing, to: checking }
    - { from: checking, to: review_ready }
    - { from: checking, to: implementing, when: failed }
  limits:
    ticket_tokens: 5M
  """

  setup :register_and_log_in_user

  setup %{user: user} do
    repo =
      seeded_repo(%{
        ".forge/workflow.yml" => @workflow,
        ".forge/commands/build.sh" => "#!/bin/sh\nexec make \"$@\"\n"
      })

    {:ok, project} =
      Projects.register(
        %{name: "cl-#{System.unique_integer([:positive])}", repo_path: repo},
        user
      )

    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Build it"}, {:user, user.id})
    %{project: project, ticket: ticket, worker: FakeWorker.connect()}
  end

  defp page(project, ticket, rest), do: "/tickets/#{project.name}/#{ticket.number}" <> rest

  defp commands(ticket), do: Jobs.commands_for_ticket(ticket.id)

  # An agent that invoked `build` twice, one command finished and one still pending.
  defp invoked(%{ticket: ticket, worker: worker}) do
    [job] = Jobs.for_ticket(ticket.id)
    assignment = FakeWorker.assign(job, worker)

    {:ok, _parked} =
      FakeWorker.park(assignment, [
        %{"command" => "build", "args" => ["--release"]},
        %{"command" => "build", "args" => []}
      ])

    [first, second] = ticket |> commands() |> Enum.sort_by(& &1.attempt)
    {:ok, _} = first |> FakeWorker.assign(worker) |> FakeWorker.finish_command(3, log: "boom\n")
    %{parent: job, finished: first, pending: second}
  end

  test "an agent's commands are rows beneath it, with their exit status", context do
    %{parent: parent, finished: finished, pending: pending} = invoked(context)

    {:ok, view, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=steps"))

    row = view |> element("#command-#{finished.id}") |> render()
    assert row =~ "build"
    assert row =~ ~s([&quot;--release&quot;])
    assert row =~ "exit 3"
    assert row =~ "text-danger"
    assert row =~ "pl-8"

    assert row =~
             ~p"/tickets/#{context.project.name}/#{context.ticket.number}/jobs/#{finished.id}"

    assert view |> element("#command-#{pending.id}") |> render() =~ "pending"
    assert Jobs.get!(parent.id).status == :parked
    assert render(view) =~ "parked"

    # Beneath it: after the agent's own row, in the order the work was made.
    html = render(view)
    parent_href = ~p"/tickets/#{context.project.name}/#{context.ticket.number}/jobs/#{parent.id}"
    {agent_at, _} = :binary.match(html, parent_href)
    {first_at, _} = :binary.match(html, ~s(id="command-#{finished.id}"))
    {second_at, _} = :binary.match(html, ~s(id="command-#{pending.id}"))
    assert agent_at < first_at and first_at < second_at
  end

  test "a command state's commands are its step's rows, not indented", context do
    [job] = Jobs.for_ticket(context.ticket.id)
    written = %{"implementation.md" => "---\noutcome: done\n---\n# Done\n"}
    {:ok, _} = FakeWorker.run(job, context.worker, "success", written: written)

    [build] = commands(context.ticket)
    {:ok, _} = build |> FakeWorker.assign(context.worker) |> FakeWorker.finish_command(0)

    {:ok, view, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=steps"))

    row = view |> element("#command-#{build.id}") |> render()

    assert row =~ "exit 0"
    assert row =~ "text-success"
    refute row =~ "pl-8"
  end

  # Why `failed` fired, under the command that failed, without opening the log: the end of it, from
  # a whole line. Only the batch that decided where the ticket is; an agent's own commands and an
  # older batch's failures were answered by the work after them.
  test "a command state's failed command shows the end of its log", context do
    [job] = Jobs.for_ticket(context.ticket.id)
    written = %{"implementation.md" => "---\noutcome: done\n---\n# Done\n"}
    {:ok, _} = FakeWorker.run(job, context.worker, "success", written: written)

    [build] = commands(context.ticket)
    log = String.duplicate("compiling\n", 1_000) <> "fatal: not a git repository\n"

    {:ok, _} =
      build |> FakeWorker.assign(context.worker) |> FakeWorker.finish_command(1, log: log)

    assert Tickets.get!(context.ticket.id).state == "implementing"

    {:ok, view, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=steps"))

    tail = view |> element("#command-#{build.id}-tail") |> render()
    assert tail =~ "fatal: not a git repository"
    assert tail =~ "bytes cut, of #{byte_size(log)}"
    refute tail =~ ~r/\n[a-z]{1,8}\n/

    # The decision is said beside its event, not only its type, in what Activity says happened
    # to the ticket.
    {:ok, activity, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=activity"))

    assert has_element?(activity, "#ticket-events", "statuses 1 → failed")
    assert has_element?(activity, "#ticket-events", "checking → implementing on failed")

    # The next batch passes, and the old failure is no longer shown as the reason for anything.
    [again] = Enum.filter(Jobs.for_ticket(context.ticket.id), &(&1.status == :pending))
    {:ok, _} = FakeWorker.run(again, context.worker, "success", written: written)
    [passed] = context.ticket |> commands() |> Enum.filter(&(&1.status == :pending))
    {:ok, _} = passed |> FakeWorker.assign(context.worker) |> FakeWorker.finish_command(0)

    {:ok, view, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=steps"))

    refute has_element?(view, "#command-#{build.id}-tail")
    refute has_element?(view, "#command-#{passed.id}-tail")
  end

  test "an agent's failed command shows no tail on the ticket", context do
    %{finished: finished} = invoked(context)

    {:ok, view, _html} =
      live(context.conn, page(context.project, context.ticket, "?tab=steps"))

    refute has_element?(view, "#command-#{finished.id}-tail")
  end

  test "a command's page shows the script, its arguments as a vector, its commit and log",
       context do
    %{finished: finished, parent: parent} = invoked(context)

    {:ok, view, html} =
      live(context.conn, page(context.project, context.ticket, "/jobs/#{finished.id}"))

    assert view |> element("#command-script") |> render() =~ "exec make"
    assert view |> element("#command-args") |> render() =~ "[&quot;--release&quot;]"
    assert html =~ "exit 3"
    # As the workflow writes it, `timeout: 20m`, and not as the 1200 seconds it is stored in.
    assert view |> element("#job-figures") |> render() =~ "timeout 20m"
    refute html =~ "timeout 1200s"
    assert html =~ String.slice(Jobs.spec(finished).command["at"], 0, 12)
    assert has_element?(view, ~s(a[href$="/jobs/#{parent.id}"]), "invoked by implementing")
    # Its log, read where it is, its bytes one button further (`ui.md` § Reading an artifact).
    assert has_element?(view, ~s(#command-log-file > button [data-file-type="log"]))
    assert has_element?(view, "#command-log-file > button", "build.log")

    # None of an agent's: no turns, no budget, no prompt.
    refute has_element?(view, "#job-shows")
    refute has_element?(view, "#job-turns")
    refute has_element?(view, "#job-manifest")
  end

  # Not "declares no artifact" for a command that does, and simply has not ended.
  test "a command still to run says its log comes when it ends", context do
    %{pending: pending} = invoked(context)

    {:ok, _view, html} =
      live(context.conn, page(context.project, context.ticket, "/jobs/#{pending.id}"))

    assert html =~ "recorded on the ticket once the command ends"
    refute html =~ "declares no artifact"
  end
end
