defmodule ForgeWeb.ChatIntoTicketLiveTest do
  @moduledoc """
  A chat about a ticket whose switch is on merges into the ticket's own branch from the chat's page
  (`docs/design/own-workflow.md` § A chat merges into the ticket, `docs/design/ui.md` § A chat): the
  second merge is drawn only while the switch is on, says why when it is refused, and the press moves
  the ticket's branch and nothing of the default branch.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures, only: [funded!: 1]
  import Forge.GitFixtures
  import Phoenix.LiveViewTest

  alias Forge.{Conversations, FakeWorker, Git, Jobs, Operator, Projects, Tickets}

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

  setup :register_and_log_in_user

  setup %{user: user} do
    repo = seeded_repo(%{".forge/workflow.yml" => @workflow})

    {:ok, project} =
      Projects.register(
        %{name: "ci-#{System.unique_integer([:positive])}", repo_path: repo},
        user
      )

    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Operator.admit(project, user, %{title: "Talk it over", on_hold: false})

    # Into a human state, where nothing of the ticket runs.
    [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))

    written = %{
      "implementation.md" => "---\noutcome: done\n---\n# Done\n",
      "commit-message" => FakeWorker.commit_message()
    }

    {:ok, _job} = FakeWorker.run(job, FakeWorker.connect(), "success", written: written)
    ticket = Tickets.get!(ticket.id)
    {:ok, chat} = Conversations.open(project, "change the workflow", ticket: ticket)

    head =
      commit_to(Projects.repo_path(project), Jobs.chat_branch(chat), %{
        ".forge/workflow.yml" => String.replace(@workflow, "turns: 20", "turns: 30")
      })

    %{project: project, repo: Projects.repo_path(project), ticket: ticket, chat: chat, head: head}
  end

  test "is not drawn while the switch is off", %{conn: conn, chat: chat} do
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    refute has_element?(view, "#aside-merge-ticket-form")
  end

  test "is drawn once the switch is on, and a press merges into the ticket's branch only",
       %{conn: conn, chat: chat, ticket: ticket, user: user, repo: repo, head: head} do
    {:ok, _on} = Operator.set_workflow_edits(ticket, user, true)
    {:ok, main} = Git.resolve(repo, "refs/heads/main")

    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    assert has_element?(view, "#aside-merge-ticket-form button", "Merge into #{ticket.branch}")
    refute has_element?(view, "#aside-merge-ticket-refusal")

    view |> form("#aside-merge-ticket-form") |> render_submit()

    assert {:ok, to} = Git.resolve(repo, "refs/heads/" <> ticket.branch)
    assert Git.ancestor?(repo, head, to)
    assert Git.resolve(repo, "refs/heads/main") == {:ok, main}
    assert %{workflow_from: :branch} = Tickets.get!(ticket.id)
  end

  test "says why it is refused while a job of the ticket runs, and a press merges nothing",
       %{conn: conn, chat: chat, ticket: ticket, user: user, repo: repo} do
    {:ok, on} = Operator.set_workflow_edits(ticket, user, true)
    {:ok, before} = Git.resolve(repo, "refs/heads/" <> ticket.branch)

    {:ok, _moved} = Forge.Engine.choose(on, user.id, "implementing")

    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    assert has_element?(view, "#aside-merge-ticket-refusal", "Not into #{ticket.branch}")
    assert has_element?(view, "#aside-merge-ticket-form button[disabled]")

    render_hook(view, "decision:merge", %{"into" => "ticket"})

    assert has_element?(view, "#aside-merge-error", "Could not merge")
    assert Git.resolve(repo, "refs/heads/" <> ticket.branch) == {:ok, before}
  end

  # The merge row (`ui.md` § A chat): one row, whose meta says where the merge would go and whose panel
  # ends with the two buttons, the second refused with its reason.
  describe "the merge row" do
    setup %{chat: chat} do
      {:ok, _chat} =
        Conversations.record_turn(chat, %{
          "turn" => 1,
          "harness" => %{
            "turns" => 1,
            "usage" => 2_000,
            "cost_usd" => 0.01,
            "subtype" => "success"
          },
          "documents" => %{"commit-message" => "Change the workflow\n"}
        })

      :ok
    end

    defp open_panel(conn, chat) do
      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}?tab=talk")
      view |> element("#decision-row button[phx-click='decision:open']") |> render_click()
      view
    end

    test "says it merges cleanly into the ticket and main, and offers both", ctx do
      {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
      view = open_panel(ctx.conn, ctx.chat)

      assert has_element?(
               view,
               "#decision-row #decision-clean",
               "merges cleanly: #{ctx.ticket.branch}, main"
             )

      assert has_element?(view, "#decision-form button[name=into][value=main]", "Into main")
      refute has_element?(view, "#decision-form button[name=into][value=main][disabled]")

      assert has_element?(
               view,
               "#decision-form button[name=into][value=ticket]",
               "Into #{ctx.ticket.branch}"
             )

      refute has_element?(view, "#decision-form button[name=into][value=ticket][disabled]")
      refute has_element?(view, "#decision-into-ticket-refusal")
      refute has_element?(view, "#decision-main-refusal")
    end

    test "with the switch off it names main alone and draws one Merge button", ctx do
      view = open_panel(ctx.conn, ctx.chat)

      assert has_element?(view, "#decision-row #decision-clean", "merges cleanly into main")
      refute has_element?(view, "#decision-clean", ctx.ticket.branch)
      refute has_element?(view, "#decision-form button[name=into]")
    end

    test "says which it does not merge into, and why, while the other still works", ctx do
      {:ok, on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
      {:ok, _moved} = Forge.Engine.choose(on, ctx.user.id, "implementing")
      view = open_panel(ctx.conn, ctx.chat)

      assert has_element?(view, "#decision-row #decision-ticket-refused", ctx.ticket.branch)
      assert has_element?(view, "#decision-row #decision-clean", "merges cleanly into main")
      refute has_element?(view, "#decision-clean", ctx.ticket.branch)

      assert has_element?(view, "#decision-into-ticket-refusal", "a job of the ticket is running")
      assert has_element?(view, "#decision-form button[name=into][value=ticket][disabled]")
      refute has_element?(view, "#decision-form button[name=into][value=main][disabled]")
    end

    test "keeps the panel while only main conflicts, with Into main refused", ctx do
      {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)

      commit_to(ctx.repo, "main", %{
        ".forge/workflow.yml" => String.replace(@workflow, "turns: 20", "turns: 40")
      })

      view = open_panel(ctx.conn, ctx.chat)

      refute has_element?(view, "#decision-row", "Resolve")
      assert has_element?(view, "#decision-row #decision-conflict.text-danger")
      assert has_element?(view, "#decision-main-conflict", ".forge/workflow.yml")
      assert has_element?(view, "#decision-form button[name=into][value=main][disabled]")
      refute has_element?(view, "#decision-form button[name=into][value=ticket][disabled]")
    end

    test "offers Resolve when neither target is clean", ctx do
      {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)

      for branch <- ["main", ctx.ticket.branch] do
        commit_to(ctx.repo, branch, %{
          ".forge/workflow.yml" => String.replace(@workflow, "turns: 20", "turns: 40")
        })
      end

      {:ok, view, _html} = live(ctx.conn, ~p"/chats/#{ctx.chat.id}?tab=talk")

      assert has_element?(view, "#decision-row a", "Resolve")
    end

    test "on a wide screen puts the merge into the ticket under the merge into main", ctx do
      {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
      {:ok, view, _html} = live(ctx.conn, ~p"/chats/#{ctx.chat.id}")

      assert has_element?(view, "#aside-merge-form ~ #aside-merge-ticket-form")
    end

    test "says it conflicts with the ticket's branch, and where", ctx do
      {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)

      commit_to(ctx.repo, ctx.ticket.branch, %{
        ".forge/workflow.yml" => String.replace(@workflow, "turns: 20", "turns: 25")
      })

      view = open_panel(ctx.conn, ctx.chat)

      assert has_element?(
               view,
               "#decision-row #decision-ticket-conflict.text-danger",
               ".forge/workflow.yml"
             )

      assert has_element?(view, "#decision-row #decision-clean", "merges cleanly into main")
      assert has_element?(view, "#decision-into-ticket-conflict", ".forge/workflow.yml")
      assert has_element?(view, "#decision-form button[name=into][value=ticket][disabled]")
    end
  end

  test "with no commit message written, the panel says main is refused and the ticket is not",
       ctx do
    {:ok, _on} = Operator.set_workflow_edits(ctx.ticket, ctx.user, true)
    {:ok, view, _html} = live(ctx.conn, ~p"/chats/#{ctx.chat.id}?tab=talk")
    view |> element("#decision-row button[phx-click='decision:open']") |> render_click()

    assert has_element?(view, "#decision-main-refusal", "no commit message is written")
    assert has_element?(view, "#decision-form button[name=into][value=main][disabled]")
    refute has_element?(view, "#decision-form button[name=into][value=ticket][disabled]")
    refute has_element?(view, "#decision-clean", "main")
  end
end
