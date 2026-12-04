defmodule Forge.Look.SetupsTest do
  @moduledoc """
  **Why end to end.** The look setups built against real git and a real database.
  """

  use Forge.DataCase, tier: :e2e

  # Builds every setup against real git: a busy machine takes well past the default minute.
  @moduletag timeout: 300_000

  alias Forge.Look.Setups

  # One test per setup, so that each has its own database connection and its own time: all of them
  # in one test outran the sandbox's connection on a busy machine.
  for {name, module} <- Setups.all() do
    @setup_name name
    @setup_module module

    test "the setup #{name} builds, so one that rots fails the gate and not the next ticket" do
      image = ForgeTest.Config.get_env(:forge, Forge.WorkerImage)
      on_exit(fn -> ForgeTest.Config.put(:forge, Forge.WorkerImage, image || []) end)

      # A setup may stand the fake provider in for a priced one; no other test should inherit it.
      on_exit(&Forge.Provider.Fake.allow/0)

      # A look builds one setup into a database of its own, so two setups may name the same
      # person: it is built here and rolled back. The transaction has no time limit of its own:
      # `milestones` places two hundred tickets in it, and on a busy machine that outran the
      # driver's 15 seconds for a transaction, which closed the connection under the test (the
      # gate's partition 3, ticket 98). The test's own `timeout` above is the bound.
      Forge.Repo.transaction(
        fn ->
          assert %{users: users, paths: paths} = @setup_module.build()
          assert map_size(users) > 0, "#{@setup_name} has no user to log in as"

          for {path_name, path} <- paths do
            assert :ok == Forge.Look.Steps.check_path(path),
                   "#{@setup_name}: #{path_name} is not a path"
          end

          Forge.Repo.rollback(:built)
        end,
        timeout: :infinity
      )
    end
  end

  # The project page's tangled type has to draw a map, not an error: it is what a look photographs
  # for the case ticket 48 was filed about.
  test "the project setup's dev type parses, and draws its states" do
    Forge.Repo.transaction(fn ->
      Setups.Project.build()
      {:ok, %{types: types}} = Forge.Tickets.types(Forge.Projects.by_name("game"))

      assert %{workflow: {:ok, workflow}} = Enum.find(types, &(&1.name == "dev"))

      assert Enum.sort(ForgeWeb.Topology.order(workflow)) ==
               Enum.sort(~w(refining planning implementing checking reviewing presenting
                            review_ready merged rebasing))

      # What makes it the case the map was filed against, so that a tidier edit to the fixture
      # fails here and not on the next look: loops back, retries, two outcomes on one edge, and
      # the conflict edge.
      order = ForgeWeb.Topology.order(workflow)
      index = order |> Enum.with_index() |> Map.new()
      edges = ForgeCore.Workflow.edges(workflow)

      loops = for e <- edges, index[e.to] < index[e.from], do: e.when || "done"
      retries = for e <- edges, e.from == e.to, do: e.when

      assert Enum.sort(loops) ==
               Enum.sort(~w(plan_invalid checks_failed issues_found needs_review done))

      assert length(retries) == 8

      assert for(e <- edges, e.from == "reviewing", e.to == "presenting", do: e.when || "done") ==
               ["done", "budget_exhausted"]

      assert Enum.any?(edges, &(&1.from == "merged" and &1.to == "rebasing"))

      Forge.Repo.rollback(:built)
    end)
  end

  test "a setup is found by name, and an unknown one lists the others" do
    assert {:ok, Forge.Look.Setups.Ticket} = Setups.fetch("ticket")
    assert {:error, reason} = Setups.fetch("nope")
    assert reason =~ "there are: "

    for name <- Map.keys(Setups.all()), do: assert(reason =~ name)
  end
end
