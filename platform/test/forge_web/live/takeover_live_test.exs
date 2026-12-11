defmodule ForgeWeb.TakeoverLiveTest do
  @moduledoc """
  A taken-over ticket on its page and in the lists (`docs/design/ui.md` § The ticket,
  `docs/design/outside-work.md`): the one-line band with who, since when and **Copy fetch**, the line
  that fetches the branch; **Take over** in the details, asking what to do with a run that is going;
  the **hand-back** event and the steps it may continue from, refusing in place (the control that
  sends it is the foot bar's sheet, `ForgeWeb.WayForward`, tested in its own file); the stuck item of
  a branch that moved under a job (criteria 23 to 27, 30, 31).
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{FakeWorker, Git, Jobs, Operator, Projects, Tickets}
  alias ForgeWeb.Components.TakeoverBand

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "tl-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    funded!(project)

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    {:ok, ticket} = Operator.admit(project, user, %{title: "Persist scores", on_hold: false})
    %{project: project, ticket: ticket}
  end

  defp page(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  defp take_over(view), do: view |> element("#take-over-ticket") |> render_click()

  describe "taking over" do
    test "the details offer it, and the band says who, since when and how to fetch", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#take-over-ticket", "Take over")
      refute has_element?(view, "#hold-band")

      take_over(view)

      assert has_element?(view, "#hold-band")
      assert has_element?(view, "#takeover-word", "Taken over by you")
      assert has_element?(view, "#takeover-pushed", "nothing pushed")
      refute has_element?(view, "#take-over-ticket")

      # One line (`.ui-band`): the title, what was pushed, and at the right *Copy fetch*, which
      # carries the line in `data-copy` and `title` and draws no line of its own.
      assert has_element?(
               view,
               "#hold-band.ui-band .ui-band-actions #takeover-fetch-copy",
               "Copy fetch"
             )

      refute has_element?(view, "#takeover-fetch")

      button = view |> element("#takeover-fetch-copy") |> render()
      line = "git fetch #{Git.Url.for(project)} #{ticket.branch}"
      assert button =~ ~s(data-copy="#{line}")
      assert button =~ ~s(title="#{line}")
      # The line is the address and the branch, never a credential.
      refute button =~ "@"
      refute button =~ "token"

      # Hand back is the foot bar's, not the band's: no button, picker, form or note in it.
      refute has_element?(view, "#hold-band", "Hand back")
      refute has_element?(view, "#hand-back-open")
      refute has_element?(view, "#hand-back-panel")
      refute has_element?(view, "#hand-back-form")
    end

    test "commits pushed since are counted, and said to be recorded on hand-back", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      {:ok, _} = Operator.take_over(ticket, user)
      commit_file_on_branch(project, ticket.branch, "a.txt", "one")
      commit_file_on_branch(project, ticket.branch, "b.txt", "two")

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#takeover-pushed", "2 commits pushed")
      assert has_element?(view, "#takeover-pushed", "recorded when it is handed back")
    end

    test "with a run going it asks, neither preselected, and presses nothing for the person",
         ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
      assignment = FakeWorker.assign(job, FakeWorker.connect())

      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#take-over-choice")
      refute has_element?(view, "#take-over-ticket")
      refute has_element?(view, "#hold-band")
      assert has_element?(view, "#take-over-stop")
      assert has_element?(view, "#take-over-finish")

      view |> element("#take-over-stop") |> render_click()
      job_id = assignment["job_id"]
      assert_receive {:cancel, ^job_id, :ticket_cancelled}, 1_000
      assert has_element?(view, "#hold-band")
    end

    test "another member's page shows the band with their address, not *you*", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      other = member_fixture(project)
      {:ok, _} = Operator.take_over(ticket, other)

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#takeover-word", "Taken over by #{other.email}")
    end

    test "a ticket taken over by a token says so as the API names it", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx

      {:ok, _secret, writer} =
        Forge.Git.Tokens.issue(project, name: "my-pc", git: :developer, api: :write)

      {:ok, _} = Operator.take_over(ticket, writer, via: :mcp)

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#takeover-word", "API · my-pc")
    end
  end

  describe "handing back (criteria 24, 31)" do
    # The hand-back event and its operation keep every guard they had. The control that sends it
    # moved from the band's picker to the way-forward sheet, so these send the event itself.
    setup %{project: project, ticket: ticket, user: user, conn: conn} do
      {:ok, _taken} = Operator.take_over(ticket, user)
      {:ok, view, _html} = live(conn, page(project, ticket))
      %{view: view}
    end

    test "the steps it may continue from: every state, each marked and naming what it lacks",
         %{ticket: ticket} do
      ticket = Tickets.get!(ticket.id)
      workflow = Tickets.workflow(ticket)
      steps = TakeoverBand.steps(ticket, workflow)

      assert Enum.map(steps, & &1.name) == ForgeCore.Workflow.state_names(workflow)
      assert length(steps) > 2
      assert %{kind: :here, missing: []} = Enum.find(steps, &(&1.name == "refining"))
      assert %{missing: [_ | _]} = Enum.find(steps, &(&1.name == "implementing"))
    end

    test "hands back, the band goes and what was pushed is the change", ctx do
      %{view: view, project: project, ticket: ticket} = ctx
      sha = commit_file_on_branch(project, ticket.branch, "mine.txt", "from my pc")

      render_hook(view, "hand-back", %{
        "ticket" => ticket.id,
        "to" => "refining",
        "note" => "polished"
      })

      refute has_element?(view, "#hold-band")
      assert {:ok, %{sha: ^sha}} = Forge.Merge.changeset(Tickets.get!(ticket.id))
    end

    test "a step missing a document is refused where it was pressed, naming it, and stays taken over",
         %{view: view, ticket: ticket} do
      render_hook(view, "hand-back", %{
        "ticket" => ticket.id,
        "to" => "implementing",
        "note" => "<b>hi</b>"
      })

      assert has_element?(view, "#hold-band")
      # Said once, by the way forward (the band no longer says a hand-back's refusal as well).
      assert has_element?(view, "#way-action-refusal", "no version yet")
      refute has_element?(view, "#hold-refusal")
      assert Tickets.get!(ticket.id).takeover_id
    end

    test "a note over the limit is refused with the limit, never cut", %{view: view} = ctx do
      note = String.duplicate("x", Forge.Tickets.Takeover.note_limit() + 1)

      render_hook(view, "hand-back", %{
        "ticket" => ctx.ticket.id,
        "to" => "refining",
        "note" => note
      })

      assert has_element?(view, "#way-action-refusal", "2000")
      refute has_element?(view, "#hold-refusal")
      assert Tickets.get!(ctx.ticket.id).takeover_id
    end
  end

  describe "in the lists (criterion 26)" do
    test "a row says who has it, and the milestone's release is a hand-back", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      {:ok, _} = Operator.take_over(ticket, user)

      {:ok, view, _html} = live(conn, "/projects/#{project.name}")
      assert render(view) =~ "taken over · #{user.email}"
    end
  end

  describe "Activity (criterion 27)" do
    test "says who took it over and who handed it back, the commits, the note as text", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      {:ok, taken} = Operator.take_over(ticket, user, via: :page)
      commit_file_on_branch(project, ticket.branch, "mine.txt", "Fix the parser")
      {:ok, _back} = Operator.hand_back(taken, user, note: "<b>by hand</b>", via: :api)

      Forge.Events.append("ticket.work_kept", {:user, user.id}, %{
        ticket_id: ticket.id,
        payload: %{
          "merged" => true,
          "from" => String.duplicate("a", 40),
          "to" => String.duplicate("b", 40),
          "via" => "page"
        }
      })

      {:ok, view, _html} = live(conn, page(project, ticket) <> "?tab=activity")

      assert has_element?(
               view,
               "#ticket-events",
               "took it over in refining to work outside forge"
             )

      assert has_element?(view, "#ticket-events", "handed it back to refining")
      assert has_element?(view, "#ticket-events", "1 commit(s) pushed meanwhile")
      assert has_element?(view, "#ticket-events", "Fix the parser")
      assert has_element?(view, "#ticket-events", "kept the work of a job whose branch had moved")
      assert has_element?(view, "#ticket-events", "<b>by hand</b>")
      refute render(view) =~ "<b>by hand</b>"
    end
  end

  describe "a branch that moved under a job (criterion 30)" do
    # The ticket stuck as the platform leaves it: the job's own commit kept at its ref, and
    # somebody else's on the branch.
    defp stuck_for_moved_branch!(ctx, arrived, pushers \\ [], opts \\ []) do
      %{project: project, ticket: ticket} = ctx
      repo = Projects.repo_path(project)
      [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
      assignment = FakeWorker.assign(job, FakeWorker.connect())
      lease = elem(Git.resolve(repo, "refs/heads/" <> ticket.branch), 1)
      kept = commit_beside(repo, lease, "same.txt", "the job's")
      Git.pin(repo, "refs/forge/kept/#{job.id}", kept)
      {path, content} = arrived

      for pusher <- pushers,
          do:
            Forge.Events.append("branch.pushed", pusher, %{
              ticket_id: ticket.id,
              payload: %{"ref" => "refs/heads/" <> ticket.branch, "from" => lease, "to" => lease}
            })

      theirs = commit_file_on_branch(project, ticket.branch, path, content)

      FakeWorker.put_transcript(assignment)
      result = FakeWorker.result(assignment, "success", doc: "refinement.md")

      # `parked: true` is a run with no outcome of its own, as a park sends it (ticket 88).
      result =
        if opts[:parked],
          do: %{result | outcome: nil, declared_outcome: nil, commit: nil},
          else: result

      moved = %{
        "lease" => lease,
        "kept" => kept,
        "remote" => theirs,
        "outcome" => result.declared_outcome
      }

      {:ok, _} = Jobs.complete(job.id, %{result | branch_moved: moved})
      %{job: job, kept: kept, theirs: theirs}
    end

    test "says what arrived, where the work is kept and offers the ways out", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      run = stuck_for_moved_branch!(ctx, {"theirs.txt", "from a person"})

      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#moved-branch")
      assert has_element?(view, "#moved-arrived", "1 commit arrived")
      assert has_element?(view, "#moved-commits", String.slice(run.theirs, 0, 8))
      fetch = view |> element("#moved-fetch") |> render()
      assert fetch =~ "refs/forge/kept/#{run.job.id}"
      refute fetch =~ "@"
      # One control for the ways out: the card has no button of its own.
      refute has_element?(view, "#keep-work")
      refute has_element?(view, "#moved-take-over")
      assert has_element?(view, "#way-bar #way-other")
      ForgeTest.Way.open!(view)
      assert has_element?(view, "#way-sheet #way-pick-keep-work")
      assert has_element?(view, "#way-sheet #way-pick-take-over")
    end

    test "a parked run's moved branch is drawn the same, on the page and in the queue", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      run = stuck_for_moved_branch!(ctx, {"theirs.txt", "from a person"}, [], parked: true)

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#moved-branch")
      assert has_element?(view, "#moved-arrived", "1 commit arrived")
      assert has_element?(view, "#moved-fetch", "refs/forge/kept/#{run.job.id}")

      {:ok, queue, _html} = live(conn, "/")
      assert has_element?(queue, "#moved-branch")
    end

    test "names who pushed: a member by address, a token by its name, on the page and in the queue",
         ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      colleague = member_fixture(project)
      {:ok, _secret, writer} = Forge.Git.Tokens.issue(project, name: "my-pc", git: :developer)

      stuck_for_moved_branch!(
        ctx,
        {"theirs.txt", "from a person"},
        [{:user, colleague.id}, {:api, writer.id, "my-pc"}]
      )

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#moved-arrived", "Pushed by #{colleague.email}, API · my-pc")

      {:ok, queue, _html} = live(conn, "/")
      assert has_element?(queue, "#moved-arrived", "Pushed by #{colleague.email}, API · my-pc")
    end

    test "a take-over refused from the queue's item says why, in the queue", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      stuck_for_moved_branch!(ctx, {"theirs.txt", "from a person"})
      colleague = member_fixture(project)

      {:ok, queue, _html} = live(conn, "/")
      ForgeTest.Way.open!(queue)
      assert has_element?(queue, "#way-sheet #way-pick-take-over")

      # Somebody else took it over meanwhile; what this page presses is stale.
      {:ok, _} = Operator.take_over(Tickets.get!(ticket.id), colleague)
      render_click(queue, "take-over", %{"ticket" => ticket.id})

      assert has_element?(queue, "#queue-refusal", "already taken over")
    end

    test "keeps the job's work when it does not clash, and the item goes", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      stuck_for_moved_branch!(ctx, {"theirs.txt", "from a person"})

      {:ok, view, _html} = live(conn, page(project, ticket))
      ForgeTest.Way.open!(view)
      ForgeTest.Way.pick(view, "keep-work")
      ForgeTest.Way.take(view, "keep-work")

      refute has_element?(view, "#moved-branch")
      refute Tickets.get!(ticket.id).status == :stuck
    end

    test "a clash is refused naming the paths and every way out stays", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      stuck_for_moved_branch!(ctx, {"same.txt", "the person's"})

      {:ok, view, _html} = live(conn, page(project, ticket))
      ForgeTest.Way.open!(view)
      ForgeTest.Way.pick(view, "keep-work")
      ForgeTest.Way.take(view, "keep-work")

      # In the sheet it was pressed in, which stays open with every way still on it.
      assert has_element?(view, "#way-sheet-refusal", "same.txt")
      assert has_element?(view, "#way-sheet #way-pick-keep-work")
      assert has_element?(view, "#way-sheet #way-pick-take-over")
      assert Tickets.get!(ticket.id).status == :stuck
    end

    test "take it over from the item holds the ticket", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      stuck_for_moved_branch!(ctx, {"theirs.txt", "from a person"})

      {:ok, view, _html} = live(conn, page(project, ticket))
      ForgeTest.Way.open!(view)
      ForgeTest.Way.take(view, "take-over")
      assert has_element?(view, "#hold-band")
    end
  end
end
