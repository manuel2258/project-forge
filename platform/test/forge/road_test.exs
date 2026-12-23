defmodule Forge.RoadTest do
  @moduledoc """
  A person's move is checked against the whole run it starts, not only its first step (ticket 91,
  `docs/design/workflow-grammar-v1.md` § Jumping, *Required inputs*, and
  `docs/design/outside-work.md` § Hand-back): a hand-back into `checking`, a command state that
  reads nothing, used to be accepted, ran the gate, and stuck on the next state's missing
  `refinement.md`. Each test aims at the part of the guard it names.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Forge.MergeFixtures, only: [road_files: 0]
  require Forge.Engine

  alias Forge.{Artifacts, Engine, FakeWorker, Jobs, Operator, Repo, Tickets}
  alias Forge.Tickets.Takeover

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "road-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo(road_files())
      })

    user = member_fixture(project)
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

    {:ok, ticket} = Operator.admit(project, user, %{title: "An idea", on_hold: false})
    %{project: project, user: user, ticket: ticket, worker: FakeWorker.connect()}
  end

  defp fresh(ticket), do: Tickets.get!(ticket.id)
  defp pending(ticket), do: Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
  defp commands(ticket), do: Jobs.commands_for_ticket(ticket.id)
  defp takeovers(ticket), do: Repo.all(from k in Takeover, where: k.ticket_id == ^ticket.id)

  # The ticket at rest in `state`, no job live: what a stuck ticket looks like.
  defp rest_in(ticket, state, status \\ :stuck) do
    for job <- Jobs.for_ticket(ticket.id), job.status in [:pending, :running] do
      job
      |> Forge.Jobs.Job.progress_changeset(%{status: :finished, outcome: :converged})
      |> Repo.update!()
    end

    ticket |> Ecto.Changeset.change(state: state, status: status) |> Repo.update!()
  end

  defp document!(ticket, name) do
    {:ok, _version} =
      Artifacts.record_version(ticket.id, name, :document, :system, %{
        content: "---\noutcome: done\n---\n# #{name}\n"
      })

    :ok
  end

  defp write!(ticket, names), do: Enum.each(names, &document!(ticket, &1))

  # What names `needs` carries, and the steps that need each.
  defp needs({:error, {:missing_input, needs}}), do: Map.new(needs)

  describe "a hand-back (criteria 1, 2, 3)" do
    test "from refining to checking, with nothing written, is refused naming every need",
         %{ticket: ticket, user: user} do
      ticket = rest_in(ticket, "refining")
      {:ok, taken} = Operator.take_over(ticket, user)

      refused = Operator.hand_back(taken, user, to: "checking")

      assert %{"refinement.md" => needing, "implementation.md" => ["reviewing"]} = needs(refused)
      assert Enum.sort(needing) == ["implementing", "reviewing"]

      still = fresh(ticket)
      assert still.state == "refining"
      assert still.takeover_id == taken.takeover_id
      assert still.held_at
      assert [%Takeover{handed_back_at: nil}] = takeovers(ticket)
      assert commands(ticket) == []
    end

    test "with the documents written first it is accepted and the check goes on to reviewing",
         %{ticket: ticket, user: user, worker: worker} do
      ticket = rest_in(ticket, "refining")
      {:ok, taken} = Operator.take_over(ticket, user)

      assert {:error, {:missing_input, _}} = Operator.hand_back(taken, user, to: "checking")
      write!(ticket, ["triage.md", "refinement.md", "implementation.md"])

      assert {:ok, %{state: "checking"}} = Operator.hand_back(fresh(ticket), user, to: "checking")

      [gate] = Enum.filter(commands(ticket), &(&1.status == :pending))
      {:ok, _} = gate |> FakeWorker.assign(worker) |> FakeWorker.finish_command(0)

      reviewing = fresh(ticket)
      assert %{state: "reviewing", status: :active} = reviewing
      assert [%{state: "reviewing"}] = pending(reviewing)
    end

    test "along a declared edge, an implementation never written is refused", %{
      ticket: ticket,
      user: user
    } do
      write!(ticket, ["triage.md", "refinement.md"])
      ticket = rest_in(ticket, "implementing")
      {:ok, taken} = Operator.take_over(ticket, user)

      refused = Operator.hand_back(taken, user, to: "checking")

      assert Map.keys(needs(refused)) == ["implementation.md"]
      assert fresh(ticket).takeover_id
    end

    test "a stuck ticket handed back to the step it rests in is refused the same way",
         %{ticket: ticket, user: user} do
      ticket = rest_in(ticket, "checking")
      {:ok, taken} = Operator.take_over(ticket, user)

      assert %{"refinement.md" => _} = needs(Operator.hand_back(taken, user))

      still = fresh(ticket)
      assert still.takeover_id == taken.takeover_id
      assert still.state == "checking"
      assert commands(ticket) == []
    end
  end

  describe "every move a person makes (criteria 4, 5, 6)" do
    test "a jump with no take-over is refused the same way", %{ticket: ticket, user: user} do
      ticket = rest_in(ticket, "refining")

      refused = Operator.transition(ticket, user, "checking")

      assert %{"refinement.md" => _, "implementation.md" => _} = needs(refused)
      assert fresh(ticket).state == "refining"
      assert commands(ticket) == []
    end

    test "a document a state on the way writes first is not missing", %{
      ticket: ticket,
      user: user
    } do
      write!(ticket, ["triage.md", "refinement.md"])
      ticket = rest_in(ticket, "refining")

      # `implementation.md` is read by `reviewing`, after `implementing` has written it.
      assert {:ok, %{state: "implementing"}} = Operator.transition(ticket, user, "implementing")
    end

    test "the walk stops where a person decides, so nothing written is no reason there", %{
      ticket: ticket,
      user: user
    } do
      ticket = rest_in(ticket, "implementing")

      # `refining → implementing` needs `refinement.md` approved: the move out of it is theirs to
      # answer when they make it.
      assert {:ok, %{state: "refining"}} = Operator.transition(ticket, user, "refining")
    end

    test "a state that waits for a person misses nothing", %{ticket: ticket, user: user} do
      ticket = rest_in(ticket, "refining")

      assert {:ok, %{state: "review_ready"}} = Operator.transition(ticket, user, "review_ready")
    end

    test "approving an edge is a door too: what the run after it reads must exist", %{
      ticket: ticket,
      user: user,
      worker: worker
    } do
      ticket = rest_in(ticket, "implementing")
      assert {:ok, %{state: "refining"}} = Operator.transition(ticket, user, "refining")

      [job] = pending(ticket)
      {:ok, _} = FakeWorker.run(job, worker, "success", doc: "refinement.md")

      # `reviewing` reads `triage.md` and nothing on the way writes it.
      refused = Engine.decide(fresh(ticket), user.id, :approved, "ok")

      assert Map.keys(needs(refused)) == ["triage.md"]
      assert fresh(ticket).state == "refining"

      document!(ticket, "triage.md")

      assert {:ok, %{state: "implementing"}} =
               Engine.decide(fresh(ticket), user.id, :approved, "ok")
    end

    test "running a stuck command state again is refused while its road lacks a document",
         %{ticket: ticket, user: user} do
      ticket = rest_in(ticket, "checking")

      assert %{"refinement.md" => _} = needs(Engine.retry(ticket, user.id))
      assert fresh(ticket).status == :stuck

      write!(ticket, ["triage.md", "refinement.md", "implementation.md"])
      assert {:ok, %{status: :active}} = Engine.retry(fresh(ticket), user.id)
    end
  end

  describe "what the readers say (criteria 7, 9, 10)" do
    test "the manifest's missing list and the refusal are the same documents", %{ticket: ticket} do
      ticket = rest_in(ticket, "refining")
      workflow = Tickets.workflow(ticket)

      assert Jobs.missing_inputs(ticket, workflow, "checking") ==
               ["refinement.md", "implementation.md", "triage.md"]

      assert Jobs.missing_needs(ticket, workflow, "implementing") == [
               {"refinement.md", ["implementing", "reviewing"]},
               {"triage.md", ["reviewing"]}
             ]

      write!(ticket, ["refinement.md", "triage.md"])
      assert Jobs.missing_inputs(ticket, workflow, "implementing") == []
    end

    test "the hand-back picker draws the same documents, the stuck step's own row included",
         %{ticket: ticket} do
      ticket = rest_in(ticket, "checking")
      steps = ForgeWeb.Components.TakeoverBand.steps(ticket, Tickets.workflow(ticket))
      expected = ["refinement.md", "implementation.md", "triage.md"]

      assert %{kind: :here, missing: ^expected} = Enum.find(steps, &(&1.name == "checking"))
      assert %{kind: :edge, missing: ^expected} = Enum.find(steps, &(&1.name == "reviewing"))

      # Not stuck, a release only continues what was held and misses nothing.
      assert %{kind: :here, missing: []} =
               ticket
               |> Ecto.Changeset.change(status: :active)
               |> Repo.update!()
               |> ForgeWeb.Components.TakeoverBand.steps(Tickets.workflow(ticket))
               |> Enum.find(&(&1.name == "checking"))
    end

    test "the refusal names every document and who needs it, clipped and quoted" do
      list = [{"refinement.md", ["implementing", "reviewing"]}, {"<b>x</b>", ["a"]}]
      words = Engine.refusal({:missing_input, list})

      assert words =~ ~s["refinement.md" (for "implementing", "reviewing")]
      assert words =~ ~s["<b>x</b>" (for "a")]
      assert words =~ "has no version yet"
      assert Engine.refused?({:missing_input, [{"a", ["b"]}]})
    end
  end
end
