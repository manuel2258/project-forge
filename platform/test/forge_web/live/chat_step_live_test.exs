defmodule ForgeWeb.ChatStepLiveTest do
  @moduledoc """
  The Accept area of a chat step (`docs/design/ui.md` § The Accept area), on the conversation's
  page and on the ticket's: what it says before anything is written, while a reply is in flight,
  and when it can be pressed — the way forward's bar and sheet (§ The way forward) — and that a
  press sends what the page showed.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import ForgeTest.Way, only: [open!: 1, take_disabled?: 1]

  alias Forge.{Artifacts, Conversations, Jobs, Projects, Repo, Tickets}
  alias Forge.Jobs.Job

  setup :register_and_log_in_user

  @workflow """
  version: 1
  initial: refining
  states:
    refining:
      chat: true
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md]
      outcomes: [done, needs_more]
    planning:
      prompt: agents/plan.md
      inputs: [refinement.md]
      produces: [plan.md]
      budget: { turns: 5, tokens: 200k }
    review_ready: {}
  transitions:
    - { from: refining, to: planning, approve: [refinement.md] }
    - { from: refining, to: review_ready, when: needs_more }
    - { from: planning, to: review_ready }
  limits: { ticket_tokens: 5M }
  """

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "stepui-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => @workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "<b>Persist</b> scores"}, {:user, user.id})
    [chat] = Jobs.step_chats_for_ticket(ticket.id)
    %{project: project, ticket: ticket, chat: chat}
  end

  defp answered(chat, index, documents, said \\ nil) do
    run!(chat)

    if said,
      do:
        :ok =
          Jobs.record_harness_event(chat.id, %{type: "job.harness.text", payload: %{text: said}})

    {:ok, chat} =
      Conversations.record_turn(chat, %{
        "turn" => index,
        "commit" => String.duplicate("a", 40),
        "documents" => documents,
        "harness" => %{
          "turns" => 1,
          "usage" => 2_000 * index,
          "cost_usd" => 0.01 * index,
          "session_id" => "s"
        }
      })

    chat
  end

  # The row's button drops the panel; the panel holds the form.
  defp count_of(view, tab) do
    view
    |> element("#tab-#{tab}")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(".ui-count")
    |> Floki.text()
    |> String.trim()
  end

  test "before anything is written it says what is expected, and draws no button", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{})
    {:ok, view, html} = live(conn, ~p"/chats/#{chat.id}")

    # The ticket's frame (`docs/design/ui.md` § The Accept area): its title, its state and visit
    # — the subline the ticket's own page draws, mark and all, and the visit after it (UX pass,
    # B28).
    assert has_element?(view, "#top-bar .ui-top-title > .ui-top-sub", "refining · visit 1")
    {:ok, ticket_page, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

    ticket_sub =
      ticket_page
      |> element("#title-row .frame-subline")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    chat_sub =
      view
      |> element("#top-bar .ui-top-title > .ui-top-sub")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    assert chat_sub == ticket_sub <> " · visit 1"
    # Markup in the ticket title is text.
    assert html =~ "&lt;b&gt;Persist&lt;/b&gt; scores"
    assert has_element?(view, "#step-nothing-yet", "refinement.md")
    # Nothing to accept, so no bar and nothing amber (`16e`).
    refute has_element?(view, "#way-bar")

    # A phone's dock does not draw the sentence, nor a section holding nothing else: the
    # conversation needs that height, and the Steps view names the expected documents. The ticket's
    # own Steps keeps it at every width.
    assert has_element?(view, "#step-status.max-md\\:hidden")
    assert has_element?(view, "#step-nothing-yet.max-md\\:hidden")
    assert has_element?(ticket_page, "#step-nothing-yet", "refinement.md")
    refute has_element?(ticket_page, "#step-nothing-yet.max-md\\:hidden")
    refute has_element?(ticket_page, "#step-status.max-md\\:hidden")
  end

  # The conversation's page draws the ticket's frame (§ The Accept area): titled by the ticket,
  # Talk this page, and every other view the ticket's own, so Steps, Changes, Docs and Activity
  # are the ticket's whatever the address asked for.
  test "draws the ticket's frame, with the other views the ticket's", %{
    conn: conn,
    chat: chat,
    ticket: ticket,
    project: project
  } do
    answered(chat, 1, %{"refinement.md" => "# Refinement\n\nThe leaderboard.\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}?tab=docs")

    assert has_element?(view, "#top-bar .ui-top-name", "<b>Persist</b> scores")
    assert has_element?(view, ~s(#tab-talk[href="/chats/#{chat.id}"]))

    {:ok, ticket_view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

    for tab <- ~w(steps changes docs activity) do
      assert has_element?(
               view,
               ~s(#tab-#{tab}[href="/tickets/#{project.name}/#{ticket.number}?tab=#{tab}"])
             )

      # With the counts the ticket's own strip draws, from the one builder the job page uses.
      assert count_of(view, tab) == count_of(ticket_view, tab)
    end

    assert count_of(view, "docs") =~ ~r/^\d+$/

    # Talk, whatever the address said: the other views are not this page's.
    assert has_element?(view, "#messages")
    refute has_element?(view, "#docs")

    # A wide screen reads the step's document beside the conversation (`16i`).
    assert has_element?(view, "#aside-document", "refinement.md v1")
    assert has_element?(view, "#aside-document", "The leaderboard.")
    refute has_element?(view, "#chat-aside-branch")
    # Beside it, the line that resizes the column.
    assert has_element?(view, "#frame-aside-handle[role=separator][aria-controls=frame-aside]")
  end

  # One width (`ui.md` § Three layouts): going from a ticket's Steps to its step's Talk moves
  # neither the title, nor the tabs, nor the left edge of the content.
  test "the step's Talk is drawn at the width of the ticket's views", %{
    conn: conn,
    chat: chat,
    ticket: ticket,
    project: project
  } do
    answered(chat, 1, %{"refinement.md" => "# Refinement\n\nThe leaderboard.\n"})
    {:ok, talk, _html} = live(conn, ~p"/chats/#{chat.id}")

    ticket_pages =
      for tab <- ~w(steps changes docs activity) do
        {:ok, view, _html} =
          live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=#{tab}")

        {tab, render(view)}
      end

    ForgeWeb.FrameAssertions.assert_one_width([{"talk", render(talk)} | ticket_pages])
  end

  # Both pages draw the column beside the view by one rule (`StepAccept.aside_doc_name/1`), or
  # going from Steps to Talk adds a column and moves the content.
  describe "the document beside the view" do
    defp register_with(user, workflow) do
      {:ok, project} =
        Projects.register(
          %{
            name: "stepaside-#{System.unique_integer([:positive])}",
            repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
          },
          user
        )

      funded!(project)
      {:ok, ticket} = Tickets.admit(project, %{title: "Aside"}, {:user, user.id})
      {project, ticket}
    end

    defp aside_of(conn, path) do
      {:ok, view, _html} = live(conn, path)
      view |> element("#aside-document") |> render() |> Floki.parse_fragment!() |> Floki.text()
    end

    test "a step that declares nothing of its own draws the document its outcome approves", %{
      conn: conn,
      user: user
    } do
      {project, ticket} =
        register_with(user, """
        version: 1
        initial: talking
        states:
          talking:
            chat: true
            prompt: agents/refine.md
            inputs: [ticket]
          drafting:
            prompt: agents/plan.md
            produces: [refinement.md]
            budget: { turns: 5, tokens: 200k }
          review_ready: {}
        transitions:
          - { from: talking, to: review_ready, approve: [refinement.md] }
          - { from: review_ready, to: drafting }
          - { from: drafting, to: talking }
        limits: { ticket_tokens: 5M }
        """)

      [chat] = Jobs.step_chats_for_ticket(ticket.id)
      answered(chat, 1, %{"refinement.md" => "# Refinement\n\nThe leaderboard.\n"})

      for path <- [~p"/chats/#{chat.id}", ~p"/tickets/#{project.name}/#{ticket.number}"] do
        text = aside_of(conn, path)
        assert text =~ "refinement.md v1"
        assert text =~ "The leaderboard."
      end
    end

    test "a second visit draws what the first one wrote, at its latest version on the ticket", %{
      conn: conn,
      user: user
    } do
      {project, ticket} =
        register_with(user, """
        version: 1
        initial: refining
        states:
          refining:
            chat: true
            prompt: agents/refine.md
            inputs: [ticket]
            produces: [refinement.md]
          review_ready: {}
        transitions:
          - { from: refining, to: review_ready }
          - { from: review_ready, to: refining }
        limits: { ticket_tokens: 5M }
        """)

      [first] = Jobs.step_chats_for_ticket(ticket.id)
      answered(first, 1, %{"refinement.md" => "# Refinement\n\nFirst visit.\n"})
      {:ok, view, _html} = live(conn, ~p"/chats/#{first.id}")

      render_hook(view, "decision:accept", %{
        "outcome" => "done",
        "seen" => %{"refinement.md" => "1"}
      })

      {:ok, _} = Forge.Engine.choose(Tickets.get!(ticket.id), user.id, "refining")
      [_first, second] = ticket.id |> Jobs.step_chats_for_ticket() |> Enum.sort_by(& &1.attempt)
      answered(second, 1, %{})

      for path <- [~p"/chats/#{second.id}", ~p"/tickets/#{project.name}/#{ticket.number}"] do
        text = aside_of(conn, path)
        assert text =~ "refinement.md v1"
        assert text =~ "First visit."
      end

      # A visit that is over has moved the ticket on, and draws no column beside it, as the
      # ticket's own page draws none for a step it is no longer resting in.
      {:ok, old, _html} = live(conn, ~p"/chats/#{first.id}")
      assert has_element?(old, "#step-over", "accepted")
      refute has_element?(old, "#aside-document")
    end

    # `alpha.md` sorts before `zeta.md`, so the ticket page's old rule (the first document its
    # decision waits on) drew `alpha.md`; the step's own document is the one both pages draw.
    test "the step's own document is drawn, not an approved one that sorts before it", %{
      conn: conn,
      user: user
    } do
      {project, ticket} =
        register_with(user, """
        version: 1
        initial: talking
        states:
          talking:
            chat: true
            prompt: agents/refine.md
            inputs: [ticket]
            produces: [zeta.md]
          drafting:
            prompt: agents/plan.md
            produces: [alpha.md]
            budget: { turns: 5, tokens: 200k }
          review_ready: {}
        transitions:
          - { from: talking, to: review_ready, approve: [alpha.md] }
          - { from: review_ready, to: drafting }
          - { from: drafting, to: talking }
        limits: { ticket_tokens: 5M }
        """)

      [chat] = Jobs.step_chats_for_ticket(ticket.id)

      answered(chat, 1, %{
        "alpha.md" => "# Alpha\n\nThe approved one.\n",
        "zeta.md" => "# Zeta\n\nThe step's own.\n"
      })

      for path <- [~p"/chats/#{chat.id}", ~p"/tickets/#{project.name}/#{ticket.number}"] do
        text = aside_of(conn, path)
        assert text =~ "zeta.md v1"
        assert text =~ "The step's own."
      end
    end

    test "a document the step has not written is passed over for the next one that has", %{
      conn: conn,
      user: user
    } do
      {project, ticket} =
        register_with(user, """
        version: 1
        initial: talking
        states:
          talking:
            chat: true
            prompt: agents/refine.md
            inputs: [ticket]
            produces: [a.md, b.md]
          review_ready: {}
        transitions:
          - { from: talking, to: review_ready }
        limits: { ticket_tokens: 5M }
        """)

      [chat] = Jobs.step_chats_for_ticket(ticket.id)
      answered(chat, 1, %{"b.md" => "# B\n\nOnly this one.\n"})

      for path <- [~p"/chats/#{chat.id}", ~p"/tickets/#{project.name}/#{ticket.number}"] do
        text = aside_of(conn, path)
        assert text =~ "b.md v1"
        assert text =~ "Only this one."
      end
    end
  end

  # The strip reads the ticket's jobs, its documents and a diff of its whole branch, so it is
  # built when the page loads and when the ticket changes — never per streamed block, which a
  # step's conversation renders on (r3 M1); and so, for the same reason, are the details' model
  # and effort, a query each when the conversation names none. The view's own queries, counted where they run: the
  # telemetry handler runs in the process that queried, so only the page's are seen. A subagent's
  # blocks, so that nothing but the stream arrives: the agent's own words also tell the frame's
  # counts that a conversation may now be waiting, and those are read again (`Frame.follow`).
  test "streamed blocks redraw the transcript and read nothing for the strip", %{
    conn: conn,
    chat: chat
  } do
    answered(chat, 1, %{"refinement.md" => "# Refinement\n\nThe leaderboard.\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    test = self()
    handler = "chat-strip-#{System.unique_integer([:positive])}"

    ForgeTest.Telemetry.attach(
      handler,
      [:forge, :repo, :query],
      fn _event, _measurements, meta, pid ->
        if self() == pid, do: send(test, {:queried, meta.source})
      end,
      view.pid
    )

    on_exit(fn -> ForgeTest.Telemetry.detach(handler) end)

    for n <- 1..5 do
      :ok =
        Jobs.record_harness_event(chat.id, %{
          type: "job.harness.text",
          payload: %{text: "block #{n}", parent_tool_use_id: "toolu_1"}
        })
    end

    # The page holds every block, and redrew for each.
    held = :sys.get_state(view.pid).socket.assigns.talk.events
    assert Enum.count(held, &(&1.payload["parent_tool_use_id"] == "toolu_1")) == 5
    refute_received {:queried, _source}
  end

  test "a reply in flight says it is waiting, with no button", %{conn: conn, chat: chat} do
    # Nothing recorded yet: the opening is in flight.
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    assert has_element?(view, "#step-waiting", "Waiting for the reply")
    refute has_element?(view, "#way-bar")
  end

  test "several outcomes preselect none, and Accept is a second step that moves the ticket", %{
    conn: conn,
    chat: chat,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    # The bar, amber, with no forward way to name (two outcomes); the sheet only once it is pressed.
    assert has_element?(view, "#way-bar #way-other", "Pick a way forward")
    refute has_element?(view, "#way-forward")
    refute has_element?(view, "#way-sheet")
    open!(view)

    assert has_element?(view, ~s(#way-sheet input[type=radio][value="accept:done"]))
    assert has_element?(view, ~s(#way-sheet input[type=radio][value="accept:needs_more"]))
    # None preselected (plan.md § 6, `ui.md` § The Accept area), and Accept waits for a pick.
    refute has_element?(view, "#way-sheet-form input[type=radio][checked]")
    # Until a pick, the button says why it does nothing (UX pass, B20).
    assert has_element?(view, "#way-sheet #way-take[disabled]", "Pick a way")
    refute has_element?(view, "#step-documents")

    view |> form("#way-sheet-form", %{"way" => "accept:done"}) |> render_change()
    # What Accept approves is read in the sheet once an outcome is picked.
    assert has_element?(view, "#way-sheet #step-documents", "version 1, written in this visit")
    refute has_element?(view, "#way-sheet #way-take[disabled]")
    assert has_element?(view, "#way-sheet #way-take", "Accept")
    refute has_element?(view, "#way-sheet #way-take", "Pick a way")
    assert has_element?(view, "#way-sheet", "approves the latest version of refinement.md")
    assert has_element?(view, "#way-sheet #way-take[phx-disable-with]")

    view |> form("#way-sheet-form") |> render_submit()

    assert Tickets.get!(ticket.id).state == "planning"
    assert has_element?(view, "#step-over", "accepted")
    refute has_element?(view, "#way-bar")
    assert has_element?(view, "#toast", "Accepted step refining")
    # A finished step is not offered Reopen: it would be refused.
    refute has_element?(view, "button[phx-click=reopen]")
  end

  test "open questions are warned of and never answerable in the panel", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    run!(chat)

    :ok =
      Jobs.record_harness_event(chat.id, %{
        type: "job.harness.text",
        payload: %{
          text: """
          Two things are open.

          ```question
          key: rows
          text: How many rows?
          ```

          ```question
          key: rank
          text: Show the rank?
          options:
            - {label: yes, detail: Rank and score}
            - {label: no, detail: Only the score}
          ```
          """
        }
      })

    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    open!(view)

    assert has_element?(
             view,
             "#way-sheet .ui-notice",
             "2 open questions will stay unanswered"
           )

    assert has_element?(view, "#way-sheet .ui-notice", "How many rows?")
    assert has_element?(view, "#way-sheet .ui-notice", "Show the rank?")
    # Never answered in here: the panel has no question's options and no answer box.
    refute has_element?(view, "#way-sheet input[name^=answers]")
    refute has_element?(view, "#way-sheet textarea[name^=answers]")
    assert has_element?(view, "#way-sheet #way-take[disabled]", "Pick a way")
    view |> form("#way-sheet-form", %{"way" => "accept:done"}) |> render_change()
    assert has_element?(view, "#way-sheet #way-take", "Accept, go to planning")

    # Answer first folds the panel, and the question card is there under it.
    view |> element("#way-sheet-form button", "Answer first") |> render_click()
    refute has_element?(view, "#way-sheet")
    assert has_element?(view, "#answer-rows", "How many rows?")

    # On the ticket's page the same warning, and Answer first goes to the conversation.
    {:ok, page, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    open!(page)

    assert has_element?(
             page,
             "#way-sheet .ui-notice",
             "2 open questions will stay unanswered"
           )

    assert has_element?(page, ~s(#way-sheet-form a[href="/chats/#{chat.id}"]), "Answer first")
  end

  test "an outcome whose edge has no allowance left is drawn disabled and refused", %{
    conn: conn,
    user: user
  } do
    workflow =
      @workflow
      |> String.replace("when: needs_more }", "when: needs_more, max: 1 }")
      |> String.replace("limits:", "  - { from: review_ready, to: refining }\nlimits:")

    {:ok, project} =
      Projects.register(
        %{
          name: "stepmax-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "Twice"}, {:user, user.id})
    [first] = Jobs.step_chats_for_ticket(ticket.id)
    answered(first, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{first.id}")

    # Nothing was picked on this page: the press carries the outcome it was made with.
    render_hook(view, "decision:accept", %{
      "outcome" => "needs_more",
      "seen" => %{"refinement.md" => "1"}
    })

    assert Tickets.get!(ticket.id).state == "review_ready"
    {:ok, _} = Forge.Engine.choose(Tickets.get!(ticket.id), user.id, "refining")
    [_first, second] = Jobs.step_chats_for_ticket(ticket.id) |> Enum.sort_by(& &1.attempt)
    answered(second, 1, %{"refinement.md" => "# R2\n"})

    {:ok, again, _html} = live(conn, ~p"/chats/#{second.id}")
    open!(again)

    assert has_element?(
             again,
             ~s(#way-sheet input[type=radio][value="accept:needs_more"][disabled])
           )

    assert has_element?(again, "#way-sheet-form", "already taken as often as allowed")
    # One outcome is spent and the other is not: the form is there, and the card for a step with
    # nothing left to press is not.
    refute has_element?(again, "#step-blocked")
    refute has_element?(again, ~s(#way-sheet input[type=radio][value="accept:done"][disabled]))

    render_hook(again, "decision:accept", %{
      "outcome" => "needs_more",
      "seen" => %{"refinement.md" => "2"}
    })

    assert Tickets.get!(ticket.id).state == "refining"
    # Refused inside the panel, which stays open (`ui.md` § Errors stay where you acted).
    assert has_element?(
             again,
             "#way-sheet #way-error",
             "as often as the workflow allows"
           )
  end

  # The page stays connected after its viewer leaves the project: the press is checked against
  # who they are when it arrives (`Forge.Operator.accept_step/4`).
  test "a press by somebody no longer in the project accepts nothing", %{
    chat: chat,
    ticket: ticket,
    project: project,
    user: admin
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    member = Forge.AccountsFixtures.user_fixture()
    {:ok, _} = Projects.put_member(project, member, :member, admin)
    {:ok, view, _html} = live(log_in_user(build_conn(), member), ~p"/chats/#{chat.id}")

    :ok = Projects.remove_member(project, member, admin)

    render_hook(view, "decision:accept", %{
      "outcome" => "done",
      "seen" => %{"refinement.md" => "1"}
    })

    assert Tickets.get!(ticket.id).state == "refining"
    assert render(view) =~ "You are not a member of this project."
  end

  test "a step with one way out draws no picker and has it picked", %{conn: conn, user: user} do
    workflow =
      @workflow
      |> String.replace("      outcomes: [done, needs_more]\n", "")
      |> String.replace("  - { from: refining, to: review_ready, when: needs_more }\n", "")

    {:ok, project} =
      Projects.register(
        %{
          name: "stepone-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "One way"}, {:user, user.id})
    [chat] = Jobs.step_chats_for_ticket(ticket.id)
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    open!(view)

    # The one way out is the forward way: the bar names it, and the sheet has it picked.
    assert has_element?(view, "#way-bar #way-forward", "Accept, go to")
    assert has_element?(view, ~s(#way-sheet input[type=radio][value="accept:done"][checked]))
    refute has_element?(view, "#way-sheet #way-take[disabled]")
  end

  test "what was picked and the open panel come back on a rejoin", %{conn: conn, chat: chat} do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    # The client re-pushes the form's change event with what it held; a fresh mount given that
    # event draws the open panel and the pick again.
    {:ok, fresh, _html} = live(conn, ~p"/chats/#{chat.id}")

    render_hook(fresh, "way:change", %{"way" => "accept:needs_more"})

    assert has_element?(fresh, "#way-sheet")

    assert has_element?(
             fresh,
             ~s(#way-sheet input[type=radio][value="accept:needs_more"][checked])
           )

    refute has_element?(view, "#way-sheet")
  end

  test "a version written after the page drew is refused with the reason, and the page redraws",
       %{
         conn: conn,
         chat: chat,
         ticket: ticket
       } do
    chat = answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    open!(view)
    view |> form("#way-sheet-form", %{"way" => "accept:done"}) |> render_change()

    {:ok, _} =
      Conversations.record_turn(Repo.get!(Job, chat.id), %{
        "turn" => 2,
        "commit" => String.duplicate("a", 40),
        "documents" => %{"refinement.md" => "# Two\n"},
        "harness" => %{"turns" => 1, "usage" => 4_000, "cost_usd" => 0.02, "session_id" => "s"}
      })

    # The press carries the version the person's screen showed. The page has since been told of
    # version 2, but a press already in flight from the old draw still says 1.
    render_hook(view, "decision:accept", %{
      "outcome" => "done",
      "seen" => %{"refinement.md" => "1"}
    })

    assert Tickets.get!(ticket.id).state == "refining"
    assert has_element?(view, "#way-error", "changed while you were looking")
    assert has_element?(view, "#step-documents", "version 2")
    assert Artifacts.approvals(Artifacts.latest(ticket.id, "refinement.md").id) == []
  end

  test "the ticket's Decide tab shows the same area and links to the conversation", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

    assert has_element?(view, "#step-card", "This step is a conversation")
    assert has_element?(view, "#step-card a[href='/chats/#{chat.id}']")
    open!(view)
    assert has_element?(view, ~s(#way-sheet input[type=radio][value="accept:done"]))
    refute has_element?(view, "button", "Run refining again")
  end

  # Criterion 6: Talk is beside the way forward on every other view of a chat step (the strip's
  # Talk is there too, but a thumb on the bar should not have to leave it), and not on Talk itself,
  # where the strip's Talk is this page and is patched, so its drafts and its scroll stay.
  test "Talk is offered beside the way forward on every other view, and not on Talk", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})

    for tab <- ~w(steps changes docs activity) do
      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=#{tab}")

      assert has_element?(view, ~s(#way-bar #way-talk[href="/chats/#{chat.id}"]), "Talk"),
             "no Talk beside the way forward on #{tab}"

      # Another page of the platform: a navigation, not a patch the server would turn into a reload.
      assert view |> element("#way-talk") |> render() =~ ~s(data-phx-link="redirect")
    end

    {:ok, talk, _html} = live(conn, ~p"/chats/#{chat.id}")
    refute has_element?(talk, "#way-talk")
    assert has_element?(talk, "#way-bar #way-other")
    assert talk |> element("#tab-talk") |> render() =~ ~s(data-phx-link="patch")
  end

  # Criterion 7, as ticket 109 changed it: a step's title opens a panel of what the conversation
  # reaches in forge, and from it the way to the ticket's details, not the conversation's facts.
  test "a step's title opens its access panel, which leads to the ticket's details", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    assert has_element?(view, "#step-details")
    refute has_element?(view, "#chat-details")

    path = "/tickets/#{project.name}/#{ticket.number}?details=1"
    assert view |> element("#step-ticket-details") |> render() =~ path

    {:ok, page, _html} = live(conn, path)
    assert has_element?(page, "#ticket-details #details-actions")
    refute has_element?(page, ".frame-drop--details[hidden]")

    # Without `?details=1` the panel is drawn but folded.
    {:ok, closed, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    assert has_element?(closed, ".frame-drop--details[hidden]")
  end

  # The queue's item for a step that waits on its reader takes the step's Accept from the item's bar
  # (`docs/design/ui.md` § The way forward, ticket 107): the page's one decision, the same operation,
  # and the pass moves on.
  test "the queue takes a step's Accept from the item's bar", %{
    conn: conn,
    chat: chat,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"}, "The refinement is written.")
    {:ok, view, _html} = live(conn, ~p"/")

    # Two outcomes are open, so there is no forward way and none is picked for the person.
    assert has_element?(view, "#queue-dock #way-bar #way-other", "Pick a way forward")
    refute has_element?(view, "#queue-dock #way-forward")
    open!(view)
    assert take_disabled?(view)

    ForgeTest.Way.take(view, "accept:done")

    assert %{state: "planning"} = Tickets.get!(ticket.id)
    assert has_element?(view, "#queue-end")
  end

  test "a stuck ticket is offered no by-hand move while its conversation is live, and is once released",
       %{conn: conn, chat: chat, project: project, ticket: ticket} do
    chat = answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, _} = Forge.Engine.stick(Tickets.get!(ticket.id), "cost cap")

    {:ok, live_view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    refute has_element?(live_view, "#way-sheet")
    refute has_element?(live_view, ~s(input[value^="to:"]))

    {:ok, _released} = Conversations.ended(Repo.get!(Job, chat.id), nil, "idle")
    {:ok, released, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    open!(released)
    assert has_element?(released, ~s(#way-sheet input[value^="to:"]))
  end

  # Nothing reads as stopped (criterion 11): the composer stays, there is no Reopen anywhere, and
  # the sentence that said the step's conversation had stopped is gone from both pages.
  test "a step whose machine was released draws as one holding a machine", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    chat = answered(chat, 1, %{})
    {:ok, _released} = Conversations.ended(chat, nil, "idle")
    {:ok, view, html} = live(conn, ~p"/chats/#{chat.id}")

    assert has_element?(view, "#draft")
    refute has_element?(view, "button[phx-click=reopen]")
    refute has_element?(view, "#step-dormant")
    refute html =~ "Reopen"
    refute html =~ "has stopped"

    {:ok, page, html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    refute has_element?(page, "button", "Run refining again")
    refute has_element?(page, "#step-dormant")
    refute html =~ "Reopen"
    refute html =~ "has stopped"
    assert has_element?(page, "#step-card", "Talk to the agent")
  end

  # The step's own page draws no End it, on the conversation's page or the ticket's.
  test "a step's conversation is offered no End it, and a crafted end is refused in words", %{
    conn: conn,
    chat: chat
  } do
    {:ok, view, html} = live(conn, ~p"/chats/#{chat.id}")

    refute has_element?(view, ~s(button[phx-click="close"]))
    refute has_element?(view, "#chat-ending")
    refute html =~ "End it"

    render_hook(view, "close", %{})

    assert has_element?(view, "#chat-ending-error[role=alert]", "cannot be ended")
    assert Repo.get!(Job, chat.id).status in [:pending, :running]

    refute Enum.any?(
             Forge.Events.for_job(chat.id),
             &(&1.type in ["chat.ended", "chat.close_requested"])
           )
  end

  test "a step whose only way out is spent says so, and draws no button", %{
    conn: conn,
    user: user
  } do
    workflow = """
    version: 1
    initial: refining
    states:
      refining:
        chat: true
        prompt: agents/refine.md
        inputs: [ticket]
        produces: [refinement.md]
      review_ready: {}
    transitions:
      - { from: refining, to: review_ready, max: 1 }
      - { from: review_ready, to: refining }
    limits: { ticket_tokens: 5M }
    """

    {:ok, project} =
      Projects.register(
        %{
          name: "stepspent-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "Once"}, {:user, user.id})
    [first] = Jobs.step_chats_for_ticket(ticket.id)
    answered(first, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{first.id}")

    render_hook(view, "decision:accept", %{
      "outcome" => "done",
      "seen" => %{"refinement.md" => "1"}
    })

    {:ok, _} = Forge.Engine.choose(Tickets.get!(ticket.id), user.id, "refining")
    [_first, second] = ticket.id |> Jobs.step_chats_for_ticket() |> Enum.sort_by(& &1.attempt)
    answered(second, 1, %{"refinement.md" => "# R2\n"})

    {:ok, again, _html} = live(conn, ~p"/chats/#{second.id}")
    open!(again)
    assert has_element?(again, "#step-blocked", "already taken as often as allowed")
    assert take_disabled?(again)

    # The card is for a step that is open and quiet: the earlier visit is over, with every way out
    # spent as well, and says it is over; a reply in flight says it is waiting.
    {:ok, old, _html} = live(conn, ~p"/chats/#{first.id}")
    assert has_element?(old, "#step-over", "accepted")
    refute has_element?(old, "#step-blocked")

    {:ok, _event} = Conversations.send(Repo.get!(Job, second.id), "and another thing")
    {:ok, busy, _html} = live(conn, ~p"/chats/#{second.id}")
    # The bar stays, its way disabled until the reply has finished.
    open!(busy)
    assert take_disabled?(busy)
    assert has_element?(busy, "#way-sheet", "Waiting for the reply to finish.")
    refute has_element?(busy, "#step-blocked")
  end

  test "a document an earlier state was to write is said, then written by the agent and shown",
       %{conn: conn, user: user} do
    workflow = """
    version: 1
    initial: refining
    states:
      refining:
        chat: true
        prompt: agents/refine.md
        inputs: [ticket]
        produces: [notes.md]
      drafting:
        prompt: agents/plan.md
        produces: [refinement.md]
        budget: { turns: 5, tokens: 200k }
      finished: {}
    transitions:
      - { from: refining, to: finished, approve: [refinement.md] }
      - { from: finished, to: drafting }
      - { from: drafting, to: refining }
    limits: { ticket_tokens: 5M }
    """

    {:ok, project} =
      Projects.register(
        %{
          name: "stepappr-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "Never drafted"}, {:user, user.id})
    [chat] = Jobs.step_chats_for_ticket(ticket.id)
    chat = answered(chat, 1, %{})

    # Nothing written yet: that is what the area says, not a list of blocked outcomes.
    {:ok, empty, _html} = live(conn, ~p"/chats/#{chat.id}")
    assert has_element?(empty, "#step-nothing-yet")
    refute has_element?(empty, "#step-blocked")

    chat = answered(chat, 2, %{"notes.md" => "# N\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    open!(view)

    assert has_element?(
             view,
             "#step-blocked",
             "approves refinement.md, which nobody has written yet. Ask the agent to write it"
           )

    assert has_element?(view, "#step-documents", "not written yet, and an outcome approves it")
    assert take_disabled?(view)

    # Which the agent can: the document is then listed with its version, sent back as drawn, and
    # the button is there.
    answered(chat, 3, %{"refinement.md" => "# R\n"})
    {:ok, ready, _html} = live(conn, ~p"/chats/#{chat.id}")
    open!(ready)
    refute has_element?(ready, "#step-blocked")
    assert has_element?(ready, "#step-documents", "version 1, written in this visit")
    assert has_element?(ready, "#way-sheet-form input[name='seen[refinement.md]'][value='1']")
    assert has_element?(ready, "#way-sheet #way-take")
    refute take_disabled?(ready)
  end

  test "a name the client sends is shown as text, cut to the line, in the refusal", %{
    conn: conn,
    chat: chat
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

    outcome = "<img src=x onerror=alert(1)>" <> String.duplicate("x", 200)

    html =
      render_hook(view, "decision:accept", %{
        "outcome" => outcome,
        "seen" => %{"refinement.md" => "1"}
      })

    assert has_element?(view, "#way-error", "is not an outcome of this step")
    assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
    refute html =~ "<img src=x"
    # The one refusal in place, whose rule wraps anywhere (`.ui-error-note`, components.css).
    assert view |> element("#way-error") |> render() =~ "ui-error-note"
  end

  test "the paragraph that carries document names wraps at phone width", %{conn: conn, chat: chat} do
    answered(chat, 1, %{})
    {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
    assert view |> element("#step-nothing-yet") |> render() =~ "overflow-wrap:anywhere"
  end

  test "an accept pressed after the page has no step is a redraw, not a crash", %{
    conn: conn,
    project: project
  } do
    {:ok, plain} = Conversations.open(project, "hello")
    {:ok, view, _html} = live(conn, ~p"/chats/#{plain.id}")

    render_hook(view, "decision:accept", %{"outcome" => "done"})
    assert Process.alive?(view.pid)
  end

  test "the ticket's page keeps a pick and an open panel across a rejoin", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

    render_hook(view, "way:change", %{"way" => "accept:needs_more"})
    assert has_element?(view, "#way-sheet")

    assert has_element?(
             view,
             ~s(#way-sheet input[type=radio][value="accept:needs_more"][checked])
           )

    {:ok, fresh, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")
    refute has_element?(fresh, "#way-sheet")
    render_hook(fresh, "way:change", %{"way" => "accept:needs_more"})

    assert has_element?(
             fresh,
             ~s(#way-sheet input[type=radio][value="accept:needs_more"][checked])
           )
  end

  test "Steps shows the accepted step with its outcome, as a job's row does", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=steps")

    render_hook(view, "decision:accept", %{
      "outcome" => "done",
      "seen" => %{"refinement.md" => "1"}
    })

    {:ok, page, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=steps")
    assert has_element?(page, "#step-accepted-#{chat.id} span.whitespace-nowrap", "done")
    assert has_element?(page, "#step-accepted-#{chat.id}", "planning")
  end

  test "a cancelled ticket draws no step card", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket,
    user: user
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, _} = Forge.Engine.cancel(Tickets.get!(ticket.id), user.id)
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=steps")
    refute has_element?(view, "#step-card")
  end

  test "a step waiting for a missing secret says why on the ticket page too", %{
    conn: conn,
    user: user
  } do
    workflow =
      String.replace(
        @workflow,
        "    chat: true\n",
        "    chat: true\n    secrets: [STRIPE_TEST_KEY]\n"
      )

    assert workflow != @workflow

    {:ok, project} =
      Projects.register(
        %{
          name: "stepwait-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => workflow})
        },
        user
      )

    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "Needs a key"}, {:user, user.id})
    [chat] = Jobs.step_chats_for_ticket(ticket.id)
    start_server!(Forge.Jobs.Scheduler)
    Forge.Jobs.Scheduler.tick()

    {:ok, steps, _html} =
      live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=steps")

    assert has_element?(steps, "#job-#{chat.id}-waiting", "STRIPE_TEST_KEY")
    assert has_element?(steps, "#step-card #step-waiting-reason", "STRIPE_TEST_KEY")
  end

  test "a by-hand move while the step is live is refused in words that say to Accept", %{
    conn: conn,
    chat: chat,
    project: project,
    ticket: ticket
  } do
    answered(chat, 1, %{"refinement.md" => "# R\n"})
    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

    html =
      render_hook(view, "transition", %{
        "ticket" => ticket.id,
        "to" => "review_ready",
        "outcome" => "needs_more"
      })

    assert html =~ "refining is a conversation; Accept it to move on"
    assert Tickets.get!(ticket.id).state == "refining"
  end

  test "the API names a live step as one, not as an internal error" do
    conn =
      ForgeWeb.Api.FallbackController.call(
        Phoenix.ConnTest.build_conn(),
        {:error, {:step_live, "refining"}}
      )

    assert %{"error" => %{"reason" => "step_live", "detail" => detail}} = json_response(conn, 409)
    assert detail =~ "Accept"
  end
end
