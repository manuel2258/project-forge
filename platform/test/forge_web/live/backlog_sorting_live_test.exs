defmodule ForgeWeb.BacklogSortingLiveTest do
  @moduledoc """
  Sorting one backlog on the screens (`docs/design/ui.md` § The queue, § The details, § Creating
  things): a new proposal decided from its queue item, a ticket's priority and what it waits on in
  its details, the new-ticket form, the proposal reader, and the JSON API's doors for the same
  writes. The rules themselves are `Forge.BacklogSortingTest`'s; what is asked here is that each
  screen says them and sends what was chosen.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Phoenix.LiveViewTest

  alias Ecto.Multi
  alias Forge.{Milestones, Operator, Projects, Proposals, Repo, Tickets}
  alias Forge.Proposals.Decision
  alias Forge.Tickets.Ticket
  alias ForgeCore.Proposal

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "bsl-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    %{project: project}
  end

  defp ticket!(project, user, title) do
    {:ok, ticket} = Operator.admit(project, user, %{title: title, on_hold: true})
    ticket
  end

  # One proposal of a ticket's job, recorded as a result records it.
  defp propose(project, text) do
    job = job_fixture(%{ticket: ticket_fixture(%{project: project})})

    {:ok, changes} =
      Multi.new()
      |> Proposals.put_from_result(job, %{"a.md" => Proposal.parse!(text)}, %{})
      |> Repo.transaction()

    Proposals.announce(changes)
    title = Proposal.parse!(text).title
    Enum.find(Proposals.items([project.id]), &(&1.detail.title == title))
  end

  defp newest(project),
    do:
      Repo.one!(
        from t in Ticket, where: t.project_id == ^project.id, order_by: [desc: t.number], limit: 1
      )

  defp waits(ticket),
    do:
      [ticket.id]
      |> Forge.Tickets.Dependencies.for_tickets()
      |> Map.get(ticket.id, [])
      |> Enum.map(& &1.number)

  describe "a proposal in the queue" do
    test "is read there and put on hold with what was chosen", %{
      conn: conn,
      user: user,
      project: project
    } do
      first = ticket!(project, user, "First")
      {:ok, milestone} = Milestones.create(project, %{name: "Release"}, {:user, user.id})

      propose(
        project,
        "---\npriority: high\ndepends: [#{first.number}]\n---\n# Extract <b>it</b>\n\nIt is wanted."
      )

      {:ok, view, html} = live(conn, ~p"/")

      assert has_element?(view, "#queue-proposal-lead", "It is wanted.")

      assert has_element?(
               view,
               "#queue-proposal .queue-quiet",
               "Suggests high priority, waiting on ##{first.number}"
             )

      # An agent's words are text.
      refute html =~ "Extract <b>it</b>"
      assert html =~ "Extract &lt;b&gt;it&lt;/b&gt;"

      assert has_element?(view, ~s|#queue-proposal-form option[value="high"][selected]|)
      assert has_element?(view, "#queue-proposal-depends-#{first.number}")

      # It waits on an open ticket, so it cannot start, and the page says why.
      assert has_element?(view, "#queue-proposal-start[disabled]")
      assert has_element?(view, "#queue-proposal-start-why", "##{first.number}")

      view
      |> form("#queue-proposal-form", %{"milestone_id" => milestone.id, "priority" => "low"})
      |> render_submit(%{"admit" => "hold"})

      ticket = newest(project)
      assert ticket.title == "Extract <b>it</b>"
      assert ticket.priority == :low
      assert ticket.milestone_id == milestone.id
      assert ticket.held_at
      assert waits(ticket) == [first.number]
      refute has_element?(view, "#queue-proposal")
    end

    test "loses a dependency its chip takes off, and may then start", %{
      conn: conn,
      user: user,
      project: project
    } do
      first = ticket!(project, user, "First")
      propose(project, "---\ndepends: [#{first.number}]\n---\n# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#queue-proposal-depends-#{first.number} button") |> render_click()

      refute has_element?(view, "#queue-proposal-depends-#{first.number}")
      refute has_element?(view, "#queue-proposal-start[disabled]")

      view |> form("#queue-proposal-form") |> render_submit(%{"admit" => "start"})

      ticket = newest(project)
      assert ticket.title == "Next"
      assert ticket.held_at == nil
      assert waits(ticket) == []
    end

    test "keeps a dependency picked in its form", %{conn: conn, user: user, project: project} do
      first = ticket!(project, user, "First")
      propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> form("#queue-proposal-form", %{"depends_add" => to_string(first.number)})
      |> render_change()

      assert has_element?(view, "#queue-proposal-depends-#{first.number}")

      view |> form("#queue-proposal-form") |> render_submit(%{"admit" => "hold"})

      assert waits(newest(project)) == [first.number]
    end

    test "is declined with a reason from a box that opens for it", %{
      conn: conn,
      project: project
    } do
      item = propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#queue-proposal-reason")
      view |> element("#queue-proposal-decline") |> render_click()

      assert has_element?(view, "#queue-proposal-reason")
      refute has_element?(view, "#queue-proposal-admit")

      view
      |> form("#queue-proposal-form", %{"comment" => "We have it."})
      |> render_submit(%{"decision" => "declined"})

      assert %Decision{decision: :declined, comment: "We have it."} =
               Repo.get_by!(Decision, artifact_version_id: item.detail.version_id)

      refute has_element?(view, "#queue-proposal")
    end

    # Hidden and not removed, so a Cancel finds what was chosen still there.
    test "keeps its fields in the form while the reason box is open", %{
      conn: conn,
      project: project
    } do
      propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#queue-proposal-decline") |> render_click()

      assert has_element?(view, ~s|.queue-proposal-fields[hidden] select[name="priority"]|)
    end

    test "of a project with types cannot be admitted either way until one is chosen", %{
      conn: conn,
      user: user
    } do
      workflow = """
      version: 1
      initial: working
      states:
        working:
          prompt: agents/implement.md
          inputs: [ticket]
          produces: [changeset]
          budget: { turns: 5, tokens: 200k }
        review_ready: {}
      transitions:
        - { from: working, to: review_ready }
      limits: { ticket_tokens: 1M }
      """

      repo =
        seeded_repo(%{
          ".forge/workflow.yml" => nil,
          ".forge/workflows/bug.yml" => workflow,
          ".forge/workflows/feature.yml" => workflow
        })

      {:ok, typed} =
        Projects.register(
          %{name: "typed-#{System.unique_integer([:positive])}", repo_path: repo},
          user
        )

      propose(typed, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#queue-proposal-admit-face[disabled]", "Put on hold")
      assert has_element?(view, "#queue-proposal-start[disabled]")
      assert has_element?(view, "#queue-proposal-start-why", "Choose a type")

      view |> form("#queue-proposal-form", %{"ticket_type" => "bug"}) |> render_change()

      refute has_element?(view, "#queue-proposal-admit-face[disabled]")
      refute has_element?(view, "#queue-proposal-start[disabled]")
    end

    test "that cannot be read shows its text as written, and only declines", %{
      conn: conn,
      project: project
    } do
      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      {:ok, changes} =
        Multi.new()
        |> Proposals.put_from_result(job, %{}, %{
          "half.md" => %{"reason" => "no title", "raw" => "no <b>heading</b> here\n"}
        })
        |> Repo.transaction()

      Proposals.announce(changes)
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#queue-proposal-raw", "no <b>heading</b> here")
      assert has_element?(view, "#queue-proposal-decline")
      refute has_element?(view, "#queue-proposal-admit-face")
    end

    test "rewritten since the page was drawn is refused, and nothing is admitted", %{
      conn: conn,
      project: project
    } do
      item = propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      render_submit(view, "queue:proposal", %{
        "version_id" => Ecto.UUID.generate(),
        "admit" => "hold"
      })

      assert Repo.get_by(Decision, artifact_version_id: item.detail.version_id) == nil
      assert has_element?(view, "#queue-proposal")
    end
  end

  describe "a form a reconnect replays" do
    # The page after a reconnect shows the first item again, and the browser sends what was typed in
    # the form of the one it was on: that proposal is shown, its reason box open with the words, and
    # what was chosen in its fields put back.
    test "brings back the proposal it names, with what was typed", %{
      conn: conn,
      project: project
    } do
      propose(project, "# One\n\nFirst.")
      second = propose(project, "# Two\n\nSecond.")
      {:ok, view, _html} = live(conn, ~p"/")

      render_change(view, "draft:change", %{
        "draft" => "qprop-#{second.detail.artifact_id}",
        "priority" => "high",
        "comment" => "not this quarter"
      })

      assert has_element?(view, "#queue-proposal", "Two")
      assert view |> element("#queue-proposal-reason") |> render() =~ "not this quarter"
      assert has_element?(view, ~s|#queue-proposal-form option[value="high"][selected]|)
    end
  end

  describe "an event the browser made up" do
    test "does not take the queue down: a pick of several numbers, a chip of a step that has none",
         %{conn: conn, user: user, project: project} do
      first = ticket!(project, user, "First")
      item = propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/")

      # The select offers one number; an event the browser made up names two.
      render_change(view, "draft:change", %{
        "draft" => "qprop-#{item.detail.artifact_id}",
        "depends_add" => "#{first.number},4"
      })

      assert has_element?(view, "#queue-proposal-depends-#{first.number}")
      assert render(view) =~ "Next"

      {:ok, stuck} = Operator.admit(project, user, %{title: "Asked", on_hold: false})
      Repo.update_all(from(t in Ticket, where: t.id == ^stuck.id), set: [status: :stuck])
      {:ok, view, _html} = live(conn, ~p"/?item=stuck-#{stuck.id}")

      render_hook(view, "queue:depends_remove", %{"form" => "qprop-none", "number" => "3"})
      render_hook(view, "queue:depends_remove", %{"form" => "qprop-none"})
      assert render(view) =~ "Asked"
    end

    test "does not take the project's proposals down either", %{conn: conn, project: project} do
      propose(project, "# Next\n\nThen.")
      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}?view=proposals")

      render_hook(view, "proposal:depends_remove", %{"number" => "3"})
      assert render(view) =~ "Next"
    end

    test "does not take the new-ticket form down", %{conn: conn, user: user, project: project} do
      first = ticket!(project, user, "First")
      {:ok, view, _html} = live(conn, ~p"/tickets/new?project=#{project.name}")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then"}})
      |> render_change(%{"depends_add" => "#{first.number},4"})

      assert has_element?(view, "#ticket-new-depends-#{first.number}")
    end

    # The hidden field must not keep what the picker no longer draws, or Create is refused for a
    # dependency there is no chip to take off.
    test "a switch of project drops the dependencies the other project has no ticket for", %{
      conn: conn,
      user: user,
      project: project
    } do
      {:ok, other} =
        Projects.register(
          %{name: "other-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
          user
        )

      first = ticket!(project, user, "First")
      {:ok, view, _html} = live(conn, ~p"/tickets/new")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then", "project" => project.name}})
      |> render_change(%{"depends_add" => to_string(first.number)})

      assert has_element?(view, "#ticket-new-depends-#{first.number}")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then", "project" => other.name}})
      |> render_change()

      refute has_element?(view, "#ticket-new-depends-#{first.number}")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then"}})
      |> render_submit(%{"on_hold" => "true"})

      assert %Ticket{title: "Then"} =
               Repo.one!(from t in Ticket, where: t.project_id == ^other.id)
    end
  end

  describe "snoozing from a proposal" do
    test "is offered for all of them at once, and takes them all out of the queue", %{
      conn: conn,
      user: user,
      project: project
    } do
      propose(project, "# One\n\nFirst.")
      {:ok, view, _html} = live(conn, ~p"/")

      # With one waiting there is nothing to snooze together.
      view |> element("#queue-later") |> render_click()
      refute has_element?(view, "#queue-later-all")

      second = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      {:ok, changes} =
        Multi.new()
        |> Proposals.put_from_result(second, %{"b.md" => Proposal.parse!("# Two\n\nThen.")}, %{})
        |> Repo.transaction()

      Proposals.announce(changes)

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, ".queue-eyebrow", "proposal · 1 of 2")

      view |> element("#queue-later") |> render_click()
      assert has_element?(view, "#queue-later-all", "All 2 proposals in your queue")

      view |> element("#queue-later-form") |> render_submit(%{"choice" => "all:forever"})

      refute has_element?(view, "#queue-proposal")
      assert Enum.filter(Forge.Queue.read(user).items, &(&1.kind == :proposal)) == []
    end
  end

  describe "leaving every proposal for this pass" do
    test "skips them all and snoozes none", %{conn: conn, user: user, project: project} do
      propose(project, "# One\n\nFirst.")
      second = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      {:ok, changes} =
        Multi.new()
        |> Proposals.put_from_result(second, %{"b.md" => Proposal.parse!("# Two\n\nThen.")}, %{})
        |> Repo.transaction()

      Proposals.announce(changes)
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#queue-later") |> render_click()
      view |> element("#queue-later-form") |> render_submit(%{"choice" => "all:skip"})

      refute has_element?(view, "#queue-proposal")
      assert [_one, _two] = Enum.filter(Forge.Queue.read(user).items, &(&1.kind == :proposal))
    end
  end

  describe "a ticket's details" do
    test "set its priority and what it waits on, and say who waits on it", %{
      conn: conn,
      user: user,
      project: project
    } do
      first = ticket!(project, user, "First")
      second = ticket!(project, user, "Second")

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{second.number}?details=1")

      view
      |> form(~s|#ticket-details form[phx-change="set-priority"]|, %{"priority" => "high"})
      |> render_change()

      assert Repo.get!(Ticket, second.id).priority == :high

      view
      |> form("#ticket-depends form", %{"number" => to_string(first.number)})
      |> render_change()

      assert waits(second) == [first.number]
      assert has_element?(view, "#ticket-depends-#{first.number}", "First")

      {:ok, other, _html} = live(conn, ~p"/tickets/#{project.name}/#{first.number}?details=1")
      assert has_element?(other, "#ticket-dependents", "##{second.number}")

      view |> element("#ticket-depends-#{first.number} button") |> render_click()
      assert waits(second) == []
    end

    test "name the proposal it came from, and what was proposed here", %{
      conn: conn,
      user: user,
      project: project
    } do
      item = propose(project, "# Next\n\nThen.")
      source = Tickets.get_by_number!(project, item.detail.source.ticket.number)

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{source.number}?details=1")
      assert has_element?(view, "#ticket-proposals", "Next")
      open = "#ticket-proposal-open-#{item.detail.artifact_id}"
      assert has_element?(view, ~s|#{open}[href="/?item=proposal-#{item.detail.artifact_id}"]|)

      {:ok, ticket} =
        Operator.accept_proposal(item.detail.version_id, user, nil, nil, on_hold: true)

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?details=1")

      assert has_element?(
               view,
               ~s|#ticket-origin a[href="/tickets/#{project.name}/#{source.number}"]|,
               "a job of ticket ##{source.number}"
             )

      assert has_element?(view, "#ticket-origin", "as “Next”")

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{source.number}?details=1")
      assert has_element?(view, "#ticket-proposals", "##{ticket.number}")
      refute has_element?(view, open)
    end
  end

  describe "what a ticket's details say of its dependencies and proposals" do
    test "says a dependency that was cancelled, and one that was merged", %{
      conn: conn,
      user: user,
      project: project
    } do
      cancelled = ticket!(project, user, "Dropped")
      merged = ticket!(project, user, "Shipped")
      second = ticket!(project, user, "Second")
      {:ok, _} = Operator.add_dependency(second, user, cancelled.number)
      {:ok, _} = Operator.add_dependency(second, user, merged.number)
      {:ok, _} = Operator.cancel(cancelled, user)
      Repo.update_all(from(t in Ticket, where: t.id == ^merged.id), set: [status: :done])

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{second.number}?details=1")

      assert has_element?(
               view,
               "#ticket-depends-#{cancelled.number} .depends-chip-state",
               "cancelled"
             )

      assert has_element?(view, "#ticket-depends-#{merged.number} .depends-chip-state", "merged")
    end

    test "name a proposal that was declined, with its reason", %{
      conn: conn,
      user: user,
      project: project
    } do
      item = propose(project, "# Next\n\nThen.")
      source = Tickets.get_by_number!(project, item.detail.source.ticket.number)
      {:ok, _} = Operator.decline_proposal(item.detail.version_id, user, "Not this quarter")

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{source.number}?details=1")

      assert has_element?(view, "#ticket-proposals", "Next")
      assert has_element?(view, "#ticket-proposals", "declined: Not this quarter")
      refute has_element?(view, "#ticket-proposal-open-#{item.detail.artifact_id}")
    end
  end

  describe "a backlog row's menu" do
    test "draws the dependency picker once it is open, and says a refusal on its row", %{
      conn: conn,
      user: user,
      project: project
    } do
      first = ticket!(project, user, "First")
      second = ticket!(project, user, "Second")
      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/backlog")

      # Not before: a select of every ticket on every row grows with the square of the backlog.
      refute has_element?(view, "#ms-depends-#{second.id}")

      view |> element("#ms-menu-#{second.id} summary") |> render_click()

      view
      |> form("#ms-depends-#{second.id} form", %{"number" => to_string(first.number)})
      |> render_change()

      assert waits(second) == [first.number]
      assert has_element?(view, "#ms-menu-#{second.id}[open]")
      assert has_element?(view, ".ms-waits--on", "waits on ##{first.number}")

      # The other way round is a loop.
      view |> element("#ms-menu-#{first.id} summary") |> render_click()
      refute has_element?(view, "#ms-depends-#{second.id}")

      render_change(view, "add-dependency", %{
        "ticket" => first.id,
        "number" => to_string(second.number)
      })

      assert has_element?(view, "#ms-row-refusal-#{first.id}")
      assert waits(first) == []
    end
  end

  describe "the backlog page" do
    test "marks a ticket placed above the one it waits on", %{
      conn: conn,
      user: user,
      project: project
    } do
      {:ok, earlier} = Milestones.create(project, %{name: "Earlier"}, {:user, user.id})
      {:ok, current} = Milestones.create(project, %{name: "Current"}, {:user, user.id})
      {:ok, _} = Operator.set_current_milestone(project, user, current.id)

      {:ok, base} =
        Operator.admit(project, user, %{title: "Base", on_hold: true, milestone_id: earlier.id})

      {:ok, pinned} =
        Operator.admit(project, user, %{
          title: "Pinned",
          on_hold: true,
          milestone_id: current.id,
          depends: [base.number]
        })

      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/backlog")

      assert has_element?(
               view,
               ~s|[data-id="#{pinned.id}"] .ms-waits--on|,
               "waits on ##{base.number}"
             )

      assert has_element?(
               view,
               ~s|[data-id="#{pinned.id}"] .ms-waits--below|,
               "##{base.number} is placed below it"
             )

      refute has_element?(view, ~s|[data-id="#{base.id}"] .ms-waits--below|)
    end
  end

  describe "a milestone's page" do
    test "says what its tickets spent and which ticket Release the top ticket would release", %{
      conn: conn,
      user: user,
      project: project
    } do
      {:ok, milestone} = Milestones.create(project, %{name: "Goal"}, {:user, user.id})

      {:ok, ticket} =
        Operator.admit(project, user, %{title: "First", on_hold: true, milestone_id: milestone.id})

      path = ~p"/projects/#{project.name}/milestones/#{milestone.id}"
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#ms-usage", "Nothing spent yet")

      assert has_element?(
               view,
               "#ms-release-top button",
               "Release the top ticket (##{ticket.number})"
             )

      Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [usage: 1_250_000])
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#ms-usage", "spent")
      refute has_element?(view, "#ms-usage", "Nothing")
    end
  end

  describe "an open backlog page" do
    test "draws a ticket's change made somewhere else", %{
      conn: conn,
      user: user,
      project: project
    } do
      ticket = ticket!(project, user, "First")
      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/backlog")
      refute has_element?(view, "#ms-rows-none-high")

      {:ok, _} = Operator.set_priority(ticket, user, "high")

      assert has_element?(view, "#ms-rows-none-high .ms-title", "First")
    end

    # A job's end and a merge tell the queue and the ticket's page, not the project's.
    test "draws what changed where only the queue was told", %{
      conn: conn,
      user: user,
      project: project
    } do
      {:ok, ticket} = Operator.admit(project, user, %{title: "Asked", on_hold: false})
      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/backlog")
      refute has_element?(view, ".ms-waits--you")

      Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [status: :stuck])
      Forge.Events.notify(ticket.id)

      assert has_element?(view, ".ms-waits--you", "waiting on you: stuck")
    end

    test "says on a row that its ticket waits on a person", %{
      conn: conn,
      user: user,
      project: project
    } do
      {:ok, ticket} = Operator.admit(project, user, %{title: "Asked", on_hold: false})
      Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [status: :stuck])

      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/backlog")

      assert has_element?(view, ".ms-waits--you", "waiting on you: stuck")
    end
  end

  describe "a new ticket" do
    test "takes a priority and what it waits on", %{conn: conn, user: user, project: project} do
      first = ticket!(project, user, "First")
      {:ok, view, _html} = live(conn, ~p"/tickets/new?project=#{project.name}")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then"}})
      |> render_change(%{"depends_add" => to_string(first.number)})

      assert has_element?(view, "#ticket-new-depends-#{first.number}")

      view |> element("#ticket-new-depends-#{first.number} button") |> render_click()
      refute has_element?(view, "#ticket-new-depends-#{first.number}")

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then", "priority" => "high"}})
      |> render_change(%{"depends_add" => to_string(first.number)})

      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Then"}})
      |> render_submit(%{"on_hold" => "true"})

      ticket = newest(project)
      assert ticket.title == "Then"
      assert ticket.priority == :high
      assert waits(ticket) == [first.number]
    end
  end

  describe "the proposal reader" do
    test "admits with the priority and dependencies chosen in it", %{
      conn: conn,
      user: user,
      project: project
    } do
      first = ticket!(project, user, "First")
      second = ticket!(project, user, "Second")

      item =
        propose(project, "---\npriority: low\ndepends: [#{first.number}]\n---\n# Next\n\nThen.")

      id = item.detail.version_id
      {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}?view=proposals")

      assert has_element?(view, ~s|#propose-#{id} option[value="low"][selected]|)

      view
      |> element("#proposal-depends-#{id}-#{first.number} button")
      |> render_click()

      view
      |> form("#propose-#{id}", %{"depends_add" => to_string(second.number)})
      |> render_change()

      view
      |> form("#propose-#{id}", %{"priority" => "high"})
      |> render_submit(%{"admit" => "hold"})

      ticket = newest(project)
      assert ticket.title == "Next"
      assert ticket.priority == :high
      assert waits(ticket) == [second.number]
    end
  end

  describe "the JSON API" do
    setup %{user: user, project: project} do
      %{
        token: api_token_fixture(user, "mine"),
        first: ticket!(project, user, "First"),
        second: ticket!(project, user, "Second")
      }
    end

    defp as(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)
    defp api(project, ticket, tail), do: "/api/v1/tickets/#{project.name}/#{ticket.number}#{tail}"

    test "sets a priority and a dependency, and says what a ticket waits on", ctx do
      %{conn: conn, token: token, project: project, first: first, second: second} = ctx

      conn
      |> as(token)
      |> post(api(project, second, "/priority"), %{"priority" => "high"})
      |> json_response(200)

      assert Repo.get!(Ticket, second.id).priority == :high

      assert %{"error" => %{"reason" => "invalid_priority"}} =
               conn
               |> as(token)
               |> post(api(project, second, "/priority"), %{"priority" => "urgent"})
               |> json_response(422)

      conn
      |> as(token)
      |> post(api(project, second, "/dependencies"), %{"on" => first.number})
      |> json_response(200)

      assert %{"ticket" => shown} =
               conn |> as(token) |> get(api(project, second, "")) |> json_response(200)

      assert shown["priority"] == "high"
      assert shown["waits_on"] == [first.number]

      assert %{"error" => %{"reason" => "waits_on"}} =
               conn |> as(token) |> post(api(project, second, "/release")) |> json_response(409)

      assert %{"error" => %{"reason" => "dependency_cycle"}} =
               conn
               |> as(token)
               |> post(api(project, first, "/dependencies"), %{"on" => second.number})
               |> json_response(422)

      conn
      |> as(token)
      |> delete(api(project, second, "/dependencies/#{first.number}"))
      |> json_response(200)

      assert waits(second) == []
    end

    test "takes both when a ticket is opened, and lists a waiting proposal in the queue", ctx do
      %{conn: conn, token: token, project: project, first: first} = ctx

      assert %{"priority" => "low", "waits_on" => [number]} =
               conn
               |> as(token)
               |> post("/api/v1/projects/#{project.name}/tickets", %{
                 "title" => "Later",
                 "on_hold" => true,
                 "priority" => "low",
                 "depends" => [first.number]
               })
               |> json_response(201)

      assert number == first.number

      propose(project, "# Split the parser\n\nIt is large.")

      assert %{"items" => items} = conn |> as(token) |> get("/api/v1/queue") |> json_response(200)

      assert [%{"detail" => %{"title" => "Split the parser"}}] =
               Enum.filter(items, &(&1["kind"] == "proposal"))
    end
  end
end
