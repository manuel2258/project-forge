defmodule Forge.BacklogSortingTest do
  @moduledoc """
  One backlog (`docs/design/ui.md` § The backlog page, `docs/design/ticket-proposals.md`): a ticket's
  priority and what it waits on, and a new proposal as a queue item a person sorts. The rules here are
  the ones that are invisible when they hold: a ticket that never started does not start while it
  waits, a priority outranks a place, and a decision is made about the text on screen.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Forge.TicketFixtures, only: [merged!: 1]
  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.{Events, Jobs, Milestones, Operator, Proposals, Push, Queue, Repo, Tickets}
  alias Forge.Push.TestSender
  alias Forge.Tickets.Ticket
  alias ForgeCore.Proposal

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "sort-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    %{project: project, user: member_fixture(project)}
  end

  defp ticket!(project, user, opts \\ []) do
    attrs =
      Map.merge(%{title: "T#{System.unique_integer([:positive])}", on_hold: true}, Map.new(opts))

    {:ok, ticket} = Operator.admit(project, user, attrs)
    ticket
  end

  defp types(ticket), do: ticket.id |> Events.for_ticket() |> Enum.map(& &1.type)

  defp unplaced(project),
    do: Enum.map(Milestones.overview(project.id).unplaced, & &1.number)

  defp done!(ticket) do
    Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [status: :done])
    merged!(ticket)
  end

  # A job of a ticket of the project, and one proposal of it recorded as a result records it.
  defp propose(project, files) do
    job = job_fixture(%{ticket: ticket_fixture(%{project: project})})
    {:ok, changes} = record(job, files)
    Proposals.announce(changes)
    job
  end

  defp record(job, files) do
    proposals = Map.new(files, fn {file, text} -> {file, Proposal.parse!(text)} end)

    Multi.new()
    |> Proposals.put_from_result(job, proposals, %{})
    |> Repo.transaction()
  end

  defp items(user), do: Enum.filter(Queue.read(user).items, &(&1.kind == :proposal))

  describe "priority" do
    test "outranks a place: the backlog lists a high ticket before an earlier normal one",
         %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user)

      assert unplaced(project) == [first.number, second.number]

      {:ok, _} = Operator.set_priority(second, user, "high")

      assert unplaced(project) == [second.number, first.number]
      assert "ticket.priority_set" in types(second)

      assert [%{priority: :high}, %{priority: :normal}] =
               Milestones.overview(project.id).unplaced_groups
    end

    test "is a member's write, and only high, normal or low", %{project: project, user: user} do
      ticket = ticket!(project, user)
      stranger = user_fixture()

      assert {:error, _refused} = Operator.set_priority(ticket, stranger, "high")
      assert {:error, :invalid_priority} = Operator.set_priority(ticket, user, "urgent")
      assert Repo.get!(Ticket, ticket.id).priority == :normal
    end

    test "is taken at admission", %{project: project, user: user} do
      assert ticket!(project, user, priority: "low").priority == :low
    end
  end

  describe "priority and an order" do
    test "a move stays within its priority, and a new priority goes to the bottom of its group",
         %{project: project, user: user} do
      high = ticket!(project, user, priority: "high")
      second = ticket!(project, user)
      third = ticket!(project, user)

      {:ok, _} = Operator.move_ticket(third, user, :top)
      assert unplaced(project) == [high.number, third.number, second.number]

      {:ok, _} = Operator.set_priority(third, user, "high")
      assert unplaced(project) == [high.number, third.number, second.number]

      {:ok, _} = Operator.set_priority(high, user, "low")
      {:ok, _} = Operator.set_priority(second, user, "high")
      assert unplaced(project) == [third.number, second.number, high.number]
    end

    # Its own place was ahead of everything in the group it joins, and it still goes behind.
    test "a ticket that joins a priority goes behind those already in it",
         %{project: project, user: user} do
      first = ticket!(project, user)
      urgent = ticket!(project, user, priority: "high")

      {:ok, _} = Operator.set_priority(first, user, "high")

      assert unplaced(project) == [urgent.number, first.number]
    end

    test "Release the top ticket passes over one that waits and one taken over",
         %{project: project, user: user} do
      {:ok, milestone} = Operator.create_milestone(project, user, %{name: "Goal"})
      outside = ticket!(project, user)

      [waiting, taken, free] =
        for _n <- 1..3, do: ticket!(project, user, milestone_id: milestone.id)

      {:ok, _} = Operator.add_dependency(waiting, user, outside.number)
      {:ok, _} = Operator.take_over(taken, user)

      [entry] = Milestones.overview(project.id).milestones
      assert entry.top.number == free.number
    end

    test "a closed ticket keeps its priority", %{project: project, user: user} do
      ticket = ticket!(project, user)
      done!(ticket)

      assert {:error, {:not_open, :done}} =
               Operator.set_priority(Repo.get!(Ticket, ticket.id), user, "high")
    end

    test "marks a dependency placed below, reading the current milestone first",
         %{project: project, user: user} do
      {:ok, earlier} = Operator.create_milestone(project, user, %{name: "Earlier"})
      {:ok, current} = Operator.create_milestone(project, user, %{name: "Current"})
      {:ok, _} = Operator.set_current_milestone(project, user, current.id)

      base = ticket!(project, user, milestone_id: earlier.id)
      pinned = ticket!(project, user, milestone_id: current.id, depends: [base.number])

      assert Milestones.overview(project.id).marks == %{pinned.id => [base.number]}
    end
  end

  describe "the scheduler" do
    test "leaves the job of a ticket that never started and now waits, until it waits no more",
         %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user, on_hold: false)
      placeable = fn -> second.id in Enum.map(Jobs.pending(50), & &1.ticket_id) end

      assert placeable.()

      {:ok, _} = Operator.add_dependency(second, user, first.number)
      refute placeable.()

      {:ok, _} = Operator.remove_dependency(second, user, first.number)
      assert placeable.()
    end
  end

  describe "waiting on a ticket" do
    test "a never-started ticket does not start while it waits, and does once the other is merged",
         %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user)
      {:ok, _} = Operator.add_dependency(second, user, first.number)

      assert {:error, {:waits_on, [number]}} = Operator.release(second, user)
      assert number == first.number
      assert "ticket.dependency_added" in types(second)

      done!(first)

      assert {:ok, _} = Operator.release(Repo.get!(Ticket, second.id), user)
    end

    test "a cancelled ticket does not block", %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user)
      {:ok, _} = Operator.add_dependency(second, user, first.number)
      {:ok, _} = Operator.cancel(first, user)

      assert {:ok, _} = Operator.release(Repo.get!(Ticket, second.id), user)
    end

    test "is refused at admission with Start now, and not on hold", %{
      project: project,
      user: user
    } do
      first = ticket!(project, user)

      assert {:error, {:waits_on, [number]}} =
               Operator.admit(project, user, %{
                 title: "waits",
                 on_hold: false,
                 depends: [first.number]
               })

      assert number == first.number

      assert {:ok, _} =
               Operator.admit(project, user, %{
                 title: "waits",
                 on_hold: true,
                 depends: [first.number]
               })
    end

    test "refuses a loop, naming it, itself and a number no ticket of the project has",
         %{project: project, user: user} do
      a = ticket!(project, user)
      b = ticket!(project, user)
      {:ok, _} = Operator.add_dependency(a, user, b.number)

      assert {:error, {:cycle, [from | _] = loop}} = Operator.add_dependency(b, user, a.number)
      assert from == b.number
      assert List.last(loop) == b.number

      assert {:error, :no_such_dependency} = Operator.add_dependency(a, user, a.number)
      assert {:error, :no_such_dependency} = Operator.add_dependency(a, user, 9_999)
    end

    test "is a member's write", %{project: project, user: user} do
      a = ticket!(project, user)
      b = ticket!(project, user)

      assert {:error, _refused} = Operator.add_dependency(a, user_fixture(), b.number)
      {:ok, _} = Operator.add_dependency(a, user, b.number)
      assert {:error, _refused} = Operator.remove_dependency(a, user_fixture(), b.number)

      {:ok, _} = Operator.remove_dependency(a, user, b.number)
      assert "ticket.dependency_removed" in types(a)
    end
  end

  describe "a new proposal" do
    test "is one queue item for every member, with its suggestions",
         %{project: project, user: user} do
      other = member_fixture(project, :member)

      propose(project, %{
        "a.md" => "---\npriority: high\n---\n# Extract the table\n\nIt is wanted.\n\nMore."
      })

      assert [%{ref: "proposal:" <> _, ticket: nil, detail: detail}] = items(user)
      assert [_item] = items(other)
      assert items(user_fixture()) == []

      assert detail.title == "Extract the table"
      assert detail.lead == "It is wanted."
      assert detail.priority == "high"

      # Queued ones are not counted again on the project page.
      assert Proposals.open_count(user) == 0
    end

    test "a rewrite keeps the wait; a decision refuses the version that is no longer on screen",
         %{project: project, user: user} do
      job = propose(project, %{"a.md" => "# One\n\nFirst."})
      [%{ref: ref, detail: %{version_id: first}}] = items(user)

      {:ok, changes} = record(job, %{"a.md" => "# One, better\n\nSecond."})
      Proposals.announce(changes)

      assert [%{ref: ^ref, detail: %{version_id: second}}] = items(user)
      assert second != first

      assert {:error, :proposal_changed} =
               Operator.accept_proposal(first, user, nil, nil, on_hold: true)

      assert {:error, :proposal_changed} = Operator.decline_proposal(first, user, nil)
      assert [_still_waiting] = items(user)
    end

    test "is gone once decided, and reopening starts a new wait", %{project: project, user: user} do
      propose(project, %{"a.md" => "# One\n\nFirst."})

      # The first wait began long ago: a reference is the second a wait began, so two waits begun
      # within one second of each other would read the same.
      Repo.update_all(Forge.Proposals.Queued, set: [since: ~U[2020-01-01 00:00:00Z]])
      [%{ref: ref, detail: %{version_id: version}}] = items(user)

      {:ok, _} = Operator.decline_proposal(version, user, "no")
      assert items(user) == []

      {:ok, _} = Operator.reopen_proposal(version, user)

      assert [%{ref: again}] = items(user)
      assert again != ref
    end

    test "admitting it takes what it suggests, unless the person says otherwise",
         %{project: project, user: user} do
      first = ticket!(project, user)

      propose(project, %{
        "a.md" => "---\npriority: low\ndepends: #{first.number}\n---\n# Later\n\nAfter it."
      })

      [%{detail: %{version_id: version}}] = items(user)

      {:ok, ticket} = Operator.accept_proposal(version, user, nil, nil, on_hold: true)

      assert ticket.priority == :low
      assert [%{number: number}] = Forge.Tickets.Dependencies.for_tickets([ticket.id])[ticket.id]
      assert number == first.number

      assert %{title: "Later", kind: :workflow, from_ticket: %{number: _}} =
               Proposals.origin(ticket.id)

      assert Proposals.origin(first.id) == nil
    end

    test "Start now is refused while what it waits on is open, and it stays waiting",
         %{project: project, user: user} do
      first = ticket!(project, user)
      propose(project, %{"a.md" => "---\ndepends: #{first.number}\n---\n# Later\n\nAfter it."})
      [%{detail: %{version_id: version}}] = items(user)

      assert {:error, {:waits_on, _}} =
               Operator.accept_proposal(version, user, nil, nil, on_hold: false)

      assert [_still_waiting] = items(user)
    end

    test "is snoozed for the person alone", %{project: project, user: user} do
      other = member_fixture(project, :member)
      propose(project, %{"a.md" => "# One\n\nFirst."})
      [%{ref: ref}] = items(user)

      assert {:ok, 1} = Operator.snooze_proposals(user, [ref, "proposal:x:1"], "forever", nil)
      assert items(user) == []
      assert [_item] = items(other)
      assert {:error, :not_waiting} = Operator.snooze_proposals(user, ["x"], "forever", nil)
    end

    test "of another project is not a person's to decide", %{project: project, user: user} do
      propose(project, %{"a.md" => "# One\n\nFirst."})
      [%{detail: %{version_id: version}}] = items(user)

      assert {:error, _refused} = Operator.decline_proposal(version, user_fixture(), nil)
      assert [_item] = items(user)
    end
  end

  describe "what else is told of a new proposal" do
    test "is pushed once, without its text, and a rewrite is not pushed again",
         %{project: project, user: user} do
      TestSender.watch()

      {:ok, _} =
        Push.subscribe(user, %{
          "endpoint" => "https://push.example/a",
          "keys" => %{
            "p256dh" => Base.url_encode64(:crypto.strong_rand_bytes(65), padding: false),
            "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
          }
        })

      job = propose(project, %{"a.md" => "# One\n\nThe paragraph."})
      Push.flush()

      [%{detail: %{artifact_id: artifact}}] = items(user)
      assert_received {:push, "https://push.example/a", payload, _opts}
      assert payload["title"] == "Proposal on #{project.name}"
      assert payload["body"] =~ "— One"
      refute payload["body"] =~ "paragraph"
      assert payload["url"] == "/?item=proposal-#{artifact}"

      {:ok, changes} = record(job, %{"a.md" => "# One\n\nAnother paragraph."})
      Proposals.announce(changes)
      Push.flush()

      refute_received {:push, _endpoint, _payload, _opts}
    end

    test "is pushed again when it is reopened, as a new wait", %{project: project, user: user} do
      TestSender.watch()

      {:ok, _} =
        Push.subscribe(user, %{
          "endpoint" => "https://push.example/a",
          "keys" => %{
            "p256dh" => Base.url_encode64(:crypto.strong_rand_bytes(65), padding: false),
            "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
          }
        })

      propose(project, %{"a.md" => "# One\n\nFirst."})
      Push.flush()
      assert_received {:push, "https://push.example/a", _payload, _opts}

      # A wait is told apart by the second it began.
      Repo.update_all(Forge.Proposals.Queued, set: [since: ~U[2020-01-01 00:00:00Z]])
      [%{detail: %{version_id: version}}] = items(user)
      {:ok, _} = Operator.decline_proposal(version, user, "no")
      {:ok, _} = Operator.reopen_proposal(version, user)
      Push.flush()

      assert_received {:push, "https://push.example/a", payload, _opts}
      assert payload["body"] =~ "— One"
    end

    test "has a line in the command line's queue", %{project: project} do
      propose(project, %{"a.md" => "# One\n\nFirst."})

      assert Forge.CLI.queue() =~ "PROPOSAL  #{project.name}  One — from ticket #"
    end

    test "that cannot be read is an item still", %{project: project, user: user} do
      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      {:ok, changes} =
        Multi.new()
        |> Proposals.put_from_result(job, %{}, %{
          "half.md" => %{"reason" => "no title", "raw" => "no heading here\n"}
        })
        |> Repo.transaction()

      Proposals.announce(changes)

      assert [%{detail: %{readable: false, title: nil, body: "no heading here\n"}}] =
               items(user)
    end

    # What was proposed before there were queue items has no row, and a rewrite of an undecided
    # one leaves it so: it stays on the project's Proposals view.
    test "from before the queue stays out of it when rewritten", %{project: project, user: user} do
      job = propose(project, %{"a.md" => "# One\n\nFirst."})
      Repo.delete_all(Forge.Proposals.Queued)

      {:ok, changes} = record(job, %{"a.md" => "# One\n\nSecond."})
      Proposals.announce(changes)

      assert items(user) == []
      assert Proposals.open_count(user) == 1
    end
  end

  describe "the backlog a job reads" do
    test "says a priority that is not normal and what a ticket waits on",
         %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user, priority: "high", depends: [first.number])

      %{"index" => index, "tickets" => files} = Forge.Backlog.compose(project)

      assert index =~ "high priority, waits on ##{first.number}"
      file = Enum.find(files, &(&1["file"] == "#{second.number}.md"))
      assert file["content"] =~ "high priority · waits on ##{first.number}"

      plain = Enum.find(files, &(&1["file"] == "#{first.number}.md"))
      refute plain["content"] =~ "priority"
    end
  end

  describe "a list's ticket" do
    test "for_tickets/1 carries the title of what is waited on", %{project: project, user: user} do
      first = ticket!(project, user, title: "The base")
      second = ticket!(project, user)
      {:ok, _} = Operator.add_dependency(second, user, first.number)

      assert [%{title: "The base", status: :active}] =
               Forge.Tickets.Dependencies.for_tickets([second.id])[second.id]

      assert Enum.map(Tickets.all(project), & &1.number) |> Enum.sort() ==
               [first.number, second.number]
    end
  end
end
