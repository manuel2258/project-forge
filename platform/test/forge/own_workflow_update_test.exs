defmodule Forge.OwnWorkflowUpdateTest do
  @moduledoc """
  An update step on a ticket whose switch is on (`docs/design/own-workflow.md` § When a change is
  read, § The merge guard): it reads the ticket's own branch where it would read the default
  branch, and an edge it takes into a state that merges waits for a person when the pin came from
  the branch.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.AccountsFixtures
  import Forge.GitFixtures
  import Forge.MergeFixtures

  alias Forge.{Engine, Jobs, Operator, Tickets}

  @into_merge """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 10, tokens: 200k }
    refresh:
      on_enter: update
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: refresh }
    - { from: refresh, to: merged }
  limits:
    ticket_tokens: 5M
  """

  setup context do
    bare =
      seeded_repo(%{
        ".forge/workflow.yml" => Map.get(context, :workflow, update_workflow(conflict: false)),
        ".forge/agents/implement.md" => "Implement.\n"
      })

    {:ok, project} =
      register_owned!(%{
        name: "ownupd#{System.unique_integer([:positive])}",
        repo_path: bare,
        default_branch: "main"
      })

    user = user_fixture()
    join!(project, user)
    {:ok, ticket} = Tickets.admit(project, %{title: "Own it", body: "."}, {:user, user.id})
    commit_message!(ticket)
    %{project: project, bare: bare, user: user, ticket: ticket}
  end

  # The ticket's implementing job ends, and the engine takes the edge into the step, which runs.
  defp finish!(ticket) do
    job =
      ticket.id
      |> Jobs.for_ticket()
      |> Enum.filter(&(&1.state == "implementing"))
      |> List.last()
      |> Ecto.Changeset.change(status: :finished, outcome: :converged, declared_outcome: "done")
      |> Repo.update!()

    {:ok, ticket} = Engine.after_job(Tickets.get!(ticket.id), job, "done")
    ticket
  end

  test "with the switch on, the step pins the ticket's own branch", ctx do
    {:ok, ticket} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    own = commit_file_on_branch(ctx.project, ticket.branch, ".forge/agents/implement.md", "Own.")

    ticket = finish!(ticket)

    assert %{workflow_from: :branch, workflow_commit: ^own, state: "review_ready"} = ticket

    assert [%{actor: %{"kind" => "system"}, payload: %{"branch" => branch}}] =
             events_of(ticket, "ticket.repinned")

    assert branch == ticket.branch
  end

  test "with the switch off, the step pins the default branch as it always did", ctx do
    main =
      commit_to(ctx.bare, "main", %{".forge/agents/implement.md" => "On the default branch.\n"})

    commit_file_on_branch(ctx.project, ctx.ticket.branch, ".forge/agents/implement.md", "Own.")

    ticket = finish!(ctx.ticket)

    assert %{workflow_from: :default, workflow_commit: ^main} = ticket
  end

  @tag workflow: @into_merge
  test "an edge into the merge waits for a person when the pin came from the branch", ctx do
    {:ok, ticket} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    commit_file_on_branch(ctx.project, ticket.branch, ".forge/agents/implement.md", "Own.")

    ticket = finish!(ticket)

    assert %{workflow_from: :branch, state: "refresh", status: :active} = ticket
    assert %{"to" => "merged"} = ticket.pending_transition
  end

  @tag workflow: @into_merge
  test "the same edge goes through when the pin is the default branch's", ctx do
    commit_file_on_branch(ctx.project, ctx.ticket.branch, "feature.txt", "mine")

    ticket = finish!(ctx.ticket)

    assert %{workflow_from: :default} = ticket
    assert ticket.pending_transition == nil
  end

  # The git half of the step reads the switch and the pin, and the record runs a moment later under
  # the ticket's lock: a person's switch does not wait for the step's own lock.
  describe "a read made before the switch was turned off or the pin moved" do
    setup ctx do
      {:ok, on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)

      commit_file_on_branch(ctx.project, on.branch, ".forge/agents/implement.md", "Own.")

      ctx.ticket.id
      |> Jobs.for_ticket()
      |> List.last()
      |> Ecto.Changeset.change(status: :finished, outcome: :converged, declared_outcome: "done")
      |> Repo.update!()

      step = on |> Ecto.Changeset.change(state: "refresh") |> Repo.update!()
      {:apply, prepared} = Engine.own_change(step)
      {:ok, head} = Forge.Git.resolve(ctx.bare, "refs/heads/" <> on.branch)
      facts = %{head: head, default: head, to: head, retried: false, merges: [], more: 0}
      %{step: step, prepared: prepared, facts: facts}
    end

    @tag workflow: @into_merge
    test "is not written once the switch is off", ctx do
      {:ok, _off} = Operator.set_workflow_edits(ctx.step, ctx.user, false)

      Engine.record_update(ctx.step, ctx.project, {:current, ctx.facts}, {:repin, ctx.prepared})

      moved = Tickets.get!(ctx.step.id)
      assert %{workflow_from: :default, workflow_commit: pinned} = moved
      assert pinned == ctx.step.workflow_commit
      assert events_of(moved, "ticket.repinned") == []
      assert [_visit] = events_of(moved, "ticket.branch_updated")
    end

    @tag workflow: @into_merge
    test "is not written over a pin that moved", ctx do
      other = commit_file_on_branch(ctx.project, ctx.step.branch, "feature.txt", "x")

      ctx.step.id
      |> Tickets.get!()
      |> Ecto.Changeset.change(
        workflow_commit: other,
        workflow_from: :branch,
        baseline_secrets: []
      )
      |> Repo.update!()

      Engine.record_update(ctx.step, ctx.project, {:current, ctx.facts}, {:repin, ctx.prepared})

      assert %{workflow_commit: ^other} = Tickets.get!(ctx.step.id)
      assert events_of(ctx.step, "ticket.repinned") == []
    end
  end
end
