defmodule Forge.BacklogWaitingTest do
  @moduledoc """
  The guards of what a ticket waits on (`docs/design/workflow-grammar-v1.md` § Dependencies of a
  ticket's first start), each aimed at the rule it keeps: a dependency is a ticket of the project
  and one that is not cancelled, a number no ticket can have is nobody's rather than a crash, a
  ticket that has started goes on whatever it waits on, the claim refuses a job whose ticket began
  waiting after the pass read it, and what a ticket was admitted waiting on is in its record.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Forge.TicketFixtures, only: [merged!: 1]

  alias Forge.{Events, FakeWorker, Jobs, Milestones, Operator, Repo}
  alias Forge.Tickets.Ticket

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "wait-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    funded!(project)

    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, tmp_dir("data")))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    %{project: project, user: member_fixture(project), worker: FakeWorker.connect()}
  end

  defp ticket!(project, user, opts \\ []) do
    attrs =
      Map.merge(%{title: "T#{System.unique_integer([:positive])}", on_hold: true}, Map.new(opts))

    {:ok, ticket} = Operator.admit(project, user, attrs)
    ticket
  end

  defp fresh(ticket), do: Repo.get!(Ticket, ticket.id)

  describe "what a dependency may name" do
    test "is a ticket of the project, not another project's that has the same number",
         %{project: project, user: user} do
      {:ok, other} =
        register_owned!(%{
          name: "elsewhere-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo()
        })

      other_user = member_fixture(other)
      mine = for _n <- 1..2, do: ticket!(project, user)
      theirs = for _n <- 1..3, do: ticket!(other, other_user)

      # Their third has a number none of mine has: it is nobody's here.
      assert Enum.map(theirs, & &1.number) == [1, 2, 3]
      [_first, second] = mine

      assert {:error, :no_such_dependency} = Operator.add_dependency(second, user, 3)
      assert Forge.Tickets.Dependencies.for_tickets([second.id]) == %{}
    end

    test "is not a cancelled ticket", %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user)
      {:ok, _} = Operator.cancel(first, user)

      assert {:error, :no_such_dependency} = Operator.add_dependency(second, user, first.number)
    end

    # A ticket's number is a Postgres integer: past it the database raises where it is asked.
    test "is not a number no ticket can have", %{project: project, user: user} do
      ticket = ticket!(project, user)
      past = 3_000_000_000

      assert {:error, :no_such_dependency} = Operator.add_dependency(ticket, user, past)
      assert {:ok, _} = Operator.remove_dependency(ticket, user, past)

      assert {:error, :no_such_dependency} =
               Operator.admit(project, user, %{title: "x", on_hold: true, depends: [past]})
    end
  end

  describe "a dependency set at admission" do
    test "is an event naming who admitted the ticket, after the admission, and so is a priority",
         %{project: project, user: user} do
      first = ticket!(project, user, title: "The base")

      second = ticket!(project, user, priority: "high", depends: [first.number])

      assert [admitted, added] =
               second.id
               |> Events.for_ticket()
               |> Enum.filter(&(&1.type in ["ticket.admitted", "ticket.dependency_added"]))

      assert admitted.type == "ticket.admitted"
      assert admitted.payload["priority"] == "high"
      assert added.actor == %{"kind" => "user", "id" => user.id}
      assert %{"on" => number, "on_title" => "The base"} = added.payload
      assert number == first.number
      assert admitted.seq < added.seq
    end

    test "is no event when it says none, and a normal priority is not in the admission",
         %{project: project, user: user} do
      plain = ticket!(project, user)

      events = Events.for_ticket(plain.id)
      refute Enum.any?(events, &(&1.type == "ticket.dependency_added"))
      assert %{payload: payload} = Enum.find(events, &(&1.type == "ticket.admitted"))
      refute Map.has_key?(payload, "priority")
    end
  end

  describe "a ticket that has started" do
    test "is released whatever it waits on", %{project: project, user: user, worker: worker} do
      first = ticket!(project, user)
      second = ticket!(project, user, on_hold: false)
      [job] = Enum.filter(Jobs.for_ticket(second.id), &(&1.status == :pending))
      {:ok, _} = FakeWorker.run(job, worker, "success", doc: "refinement.md")

      {:ok, held} = Operator.hold(fresh(second), user)
      {:ok, _} = Operator.add_dependency(held, user, first.number)

      assert {:ok, released} = Operator.release(fresh(held), user)
      assert released.held_at == nil
    end
  end

  describe "the scheduler and the claim" do
    test "a job of a ticket that began waiting after the pass read it is not placed",
         %{project: project, user: user, worker: worker} do
      first = ticket!(project, user)
      second = ticket!(project, user, on_hold: false)
      [job] = Enum.filter(Jobs.for_ticket(second.id), &(&1.status == :pending))

      {:ok, _} = Operator.add_dependency(second, user, first.number)

      assert {:error, {:changed, :waiting}} = Jobs.assign(job, worker)
      assert %Jobs.Job{status: :pending} = Jobs.get!(job.id)
    end

    test "a cancelled ticket it waited on no longer keeps its job back",
         %{project: project, user: user} do
      first = ticket!(project, user)
      second = ticket!(project, user, on_hold: false)
      placeable = fn -> second.id in Enum.map(Jobs.pending(50), & &1.ticket_id) end

      {:ok, _} = Operator.add_dependency(second, user, first.number)
      refute placeable.()

      {:ok, _} = Operator.cancel(first, user)
      assert placeable.()
    end
  end

  describe "a started ticket's later job" do
    # Only a first start waits. A job of a ticket that has run is placed and claimed, whatever the
    # ticket waits on now: a claim that refused it would refuse it on every pass, and it would
    # never run.
    test "is placed and claimed though the ticket waits on an open one",
         %{project: project, user: user, worker: worker} do
      first = ticket!(project, user)
      second = ticket!(project, user, on_hold: false)
      [job] = Enum.filter(Jobs.for_ticket(second.id), &(&1.status == :pending))
      {:ok, _} = FakeWorker.run(job, worker, "success", doc: "refinement.md")

      {:ok, _} = Operator.add_dependency(fresh(second), user, first.number)
      {:ok, _} = Operator.retry(fresh(second), user)
      [again] = Enum.filter(Jobs.for_ticket(second.id), &(&1.status == :pending))

      assert second.id in Enum.map(Jobs.pending(50), & &1.ticket_id)
      assert {:ok, _} = Jobs.assign(again, worker)
    end
  end

  describe "a milestone offered for closing" do
    defp entry(project, milestone),
      do:
        Enum.find(Milestones.overview(project.id).milestones, &(&1.milestone.id == milestone.id))

    test "has no open ticket and at least one merged, and nothing else", %{
      project: project,
      user: user
    } do
      {:ok, milestone} = Operator.create_milestone(project, user, %{name: "Goal"})
      assert entry(project, milestone).offers_close == false

      cancelled = ticket!(project, user, milestone_id: milestone.id)
      {:ok, _} = Operator.cancel(cancelled, user)
      assert entry(project, milestone).offers_close == false

      done = ticket!(project, user, milestone_id: milestone.id)
      open = ticket!(project, user, milestone_id: milestone.id)
      merged!(done)
      assert entry(project, milestone).offers_close == false

      {:ok, _} = Operator.cancel(open, user)
      assert entry(project, milestone).offers_close == true
    end
  end
end
