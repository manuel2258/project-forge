defmodule Forge.ChatTicketMergeTest do
  @moduledoc """
  A conversation about a ticket merging its branch into the ticket's own branch
  (`docs/design/own-workflow.md` § A chat merges into the ticket, ticket 108): only while the ticket's
  switch is on and nothing of the ticket runs, recorded as a change by the person who pressed it, and
  the workflow at the new head applied at once.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Conversations, Events, FakeWorker, Git, Jobs, Operator, Projects, Tickets}

  @workflow """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
    review_ready: {}
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: review_ready }
    - { from: review_ready, to: merged, approve: [changeset] }
  limits:
    ticket_tokens: 5M
  """

  @tweaked String.replace(@workflow, "turns: 20", "turns: 30")

  @with_update """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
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

  setup do
    repo = seeded_repo(%{".forge/workflow.yml" => @workflow})

    {:ok, project} =
      register_owned!(%{name: "cm-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Operator.admit(project, user, %{title: "Talk it over", on_hold: false})
    worker = FakeWorker.connect()

    # Into a human state, where nothing of the ticket runs.
    [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))

    written = %{
      "implementation.md" => "---\noutcome: done\n---\n# Done\n",
      "commit-message" => FakeWorker.commit_message()
    }

    {:ok, _job} = FakeWorker.run(job, worker, "success", written: written)
    ticket = Tickets.get!(ticket.id)
    assert ticket.state == "review_ready"

    {:ok, chat} = Conversations.open(project, "change the workflow", ticket: ticket)

    %{
      project: project,
      repo: Projects.repo_path(project),
      user: user,
      ticket: ticket,
      chat: chat
    }
  end

  defp events(ticket, type),
    do: ticket.id |> Events.for_ticket() |> Enum.filter(&(&1.type == type))

  test "with the switch on, it merges into the ticket's branch and applies what it changed",
       ctx do
    {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    head = commit_to(ctx.repo, Jobs.chat_branch(ctx.chat), %{".forge/workflow.yml" => @tweaked})

    assert nil == Conversations.ticket_merge_refusal(ctx.chat, Tickets.get!(ctx.ticket.id))
    assert {:ok, %{to: to}} = Operator.merge_chat_into_ticket(ctx.chat, ctx.user)

    assert {:ok, ^to} = Git.resolve(ctx.repo, "refs/heads/" <> ctx.ticket.branch)
    assert Git.ancestor?(ctx.repo, head, to)

    moved = Tickets.get!(ctx.ticket.id)
    assert %{workflow_from: :branch, workflow_commit: ^to, state: "review_ready"} = moved

    assert [%{payload: %{"to" => ^to, "chat_head" => ^head}}] =
             events(moved, "chat.merged_into_ticket")

    assert [_] = events(moved, "ticket.repinned")
  end

  test "with the switch off it is refused, and nothing moves", ctx do
    commit_to(ctx.repo, Jobs.chat_branch(ctx.chat), %{".forge/workflow.yml" => @tweaked})
    {:ok, before} = Git.resolve(ctx.repo, "refs/heads/" <> ctx.ticket.branch)

    assert {:switch_off, _words} = Conversations.ticket_merge_refusal(ctx.chat, ctx.ticket)

    assert {:error, {:refused, :switch_off, _words}} =
             Operator.merge_chat_into_ticket(ctx.chat, ctx.user)

    assert {:ok, ^before} = Git.resolve(ctx.repo, "refs/heads/" <> ctx.ticket.branch)
    assert events(ctx.ticket, "chat.merged_into_ticket") == []
  end

  test "a job of the ticket that is running refuses it", ctx do
    {:ok, on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    {:ok, _moved} = Forge.Engine.choose(on, ctx.user.id, "implementing")
    commit_to(ctx.repo, Jobs.chat_branch(ctx.chat), %{".forge/workflow.yml" => @tweaked})

    assert {:job_live, _words} =
             Conversations.ticket_merge_refusal(ctx.chat, Tickets.get!(ctx.ticket.id))

    assert {:error, {:refused, :job_live, _words}} =
             Operator.merge_chat_into_ticket(ctx.chat, ctx.user)
  end

  # Each standing of the ticket that refuses a merge, and only that one: the rest of the ticket is
  # as the switch-on ticket in a human state leaves it, which merges.
  describe "the ticket's standing" do
    setup ctx do
      {:ok, on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
      %{on: Tickets.get!(on.id)}
    end

    test "a ticket that is done or cancelled is closed to it", %{chat: chat, on: on} do
      assert nil == Conversations.ticket_merge_refusal(chat, on)

      for status <- [:done, :cancelled] do
        assert {:closed, _words} =
                 Conversations.ticket_merge_refusal(chat, %{on | status: status})
      end
    end

    test "an approval waiting for a person refuses it", %{chat: chat, on: on} do
      pending = %{"from" => "review_ready", "to" => "merged", "approve" => ["changeset"]}

      assert {:approval_pending, _words} =
               Conversations.ticket_merge_refusal(chat, %{on | pending_transition: pending})
    end

    test "a ticket in the merge queue refuses it", %{chat: chat, on: on, project: project} do
      Forge.Repo.insert!(%Forge.MergeQueue.Entry{
        project_id: project.id,
        ticket_id: on.id,
        from_state: "review_ready",
        to_state: "merged",
        edge_outcome: "approved"
      })

      assert {:queued, _words} = Conversations.ticket_merge_refusal(chat, on)
    end

    test "a ticket resting in a merging state refuses it", %{chat: chat, on: on} do
      assert {:merging, _words} =
               Conversations.ticket_merge_refusal(chat, %{on | state: "merged"})
    end

    test "a ticket resting in an update step refuses it", %{chat: chat, on: on} do
      {:ok, _workflow, flat} = ForgeCore.Workflow.Parser.load(@with_update)

      assert {:updating, _words} =
               Conversations.ticket_merge_refusal(chat, %{on | state: "refresh", workflow: flat})
    end

    test "another conversation that is a step of the ticket refuses it, this one's own does not",
         %{chat: chat, on: on, project: project} do
      {:ok, other} = Conversations.open(project, "the step", ticket: on)
      make_step!(other)

      assert {:step_live, _words} = Conversations.ticket_merge_refusal(chat, on)
      # The step chat is the one merging: it is not another step.
      assert nil == Conversations.ticket_merge_refusal(other, on)
    end

    defp make_step!(chat),
      do: chat |> Ecto.Changeset.change(state: "review_ready") |> Forge.Repo.update!()
  end

  test "a chat about no ticket has none to merge into", ctx do
    {:ok, loose} = Conversations.open(ctx.project, "no ticket")

    assert {:no_ticket, _words} = Conversations.ticket_merge_refusal(loose, nil)
    assert {:error, {:refused, :no_ticket}} = Operator.merge_chat_into_ticket(loose, ctx.user)
  end

  test "a person outside the project may not", ctx do
    {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    outsider = Forge.AccountsFixtures.user_fixture()

    assert {:error, _reason} = Operator.merge_chat_into_ticket(ctx.chat, outsider)
    assert events(ctx.ticket, "chat.merged_into_ticket") == []
    assert Projects.get!(ctx.project.id)
  end
end
