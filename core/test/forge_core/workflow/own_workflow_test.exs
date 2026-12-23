defmodule ForgeCore.Workflow.OwnWorkflowTest do
  @moduledoc """
  What core holds for a ticket that runs on a workflow read from its own branch
  (`docs/design/own-workflow.md`): the merge guard as a read rule, an update step's edge that waits
  for an approval, and the names of the secrets a workflow hands out.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeCore.{Engine, Workflow}
  alias ForgeCore.Workflow.{Parser, Transition}

  @fixture Path.expand("../../fixtures/workflow_example.yml", __DIR__)

  setup_all do
    {:ok, map} = YamlElixir.read_from_string(File.read!(@fixture))
    %{map: map}
  end

  # The edges into `merged`, which the example approves only through `review_ready`.
  defp into(workflow, to), do: Enum.filter(workflow.transitions, &(&1.to == to))

  describe "with_merge_approval/1" do
    test "adds the changeset to an edge into a merging state that did not approve it", %{map: map} do
      # An automatic edge into the merge: what an agent writing its own workflow would leave.
      map =
        Map.update!(map, "transitions", fn transitions ->
          Enum.map(transitions, fn
            %{"to" => "merged"} = edge -> Map.delete(edge, "approve")
            edge -> edge
          end)
        end)

      {:ok, workflow} = Parser.from_map(map)
      assert [%Transition{approve: []}] = into(workflow, "merged")
      refute Transition.requires_approval?(hd(into(workflow, "merged")))

      guarded = Workflow.with_merge_approval(workflow)

      assert [%Transition{approve: ["changeset"]} = edge] = into(guarded, "merged")
      assert Transition.requires_approval?(edge)
    end

    test "leaves an edge that already approves the changeset as it is, and lists it once", %{
      map: map
    } do
      {:ok, workflow} = Parser.from_map(map)
      assert [%Transition{approve: ["changeset"]}] = into(workflow, "merged")

      assert into(Workflow.with_merge_approval(workflow), "merged") == into(workflow, "merged")
    end

    test "keeps what an edge into the merge approved already, and adds the changeset after it",
         %{map: map} do
      map =
        Map.update!(map, "transitions", fn transitions ->
          Enum.map(transitions, fn
            %{"to" => "merged"} = edge -> %{edge | "approve" => ["report.md"]}
            edge -> edge
          end)
        end)

      {:ok, workflow} = Parser.from_map(map)

      assert [%Transition{approve: ["report.md", "changeset"]}] =
               into(Workflow.with_merge_approval(workflow), "merged")
    end

    # An edge that queues for the merge, or is capped, still enters a merging state: the guard is
    # about where the edge goes and not about how it is drawn.
    test "guards an edge into the merge that queues, and one that is capped, as it was drawn",
         %{map: map} do
      for extra <- [%{"queue" => true}, %{"max" => 2}] do
        map =
          Map.update!(map, "transitions", fn transitions ->
            Enum.map(transitions, fn
              %{"to" => "merged"} = edge -> edge |> Map.delete("approve") |> Map.merge(extra)
              edge -> edge
            end)
          end)

        {:ok, workflow} = Parser.from_map(map)
        [drawn] = into(workflow, "merged")

        assert [%Transition{approve: ["changeset"]} = guarded] =
                 into(Workflow.with_merge_approval(workflow), "merged")

        assert guarded == %{drawn | approve: ["changeset"]}
        assert guarded.queue == (extra["queue"] || false)
        assert guarded.max == extra["max"]
      end
    end

    # The rule is about the merge and nothing else: any other edge keeps what it declared, so a
    # ticket on its own workflow is not made to wait for a person at every step.
    test "leaves every edge that does not enter a merging state untouched", %{map: map} do
      {:ok, workflow} = Parser.from_map(map)
      guarded = Workflow.with_merge_approval(workflow)

      assert Enum.reject(guarded.transitions, &(&1.to == "merged")) ==
               Enum.reject(workflow.transitions, &(&1.to == "merged"))
    end
  end

  describe "after_update/4 when the step's edge needs an approval" do
    setup %{map: map} do
      map =
        map
        |> put_in(["states", "refresh"], %{"on_enter" => "update"})
        |> put_in(["states", "implementing", "outcomes"], ["done", "plan_invalid", "refresh"])
        |> Map.update!("transitions", fn transitions ->
          transitions ++
            [
              %{"from" => "implementing", "to" => "refresh", "when" => "refresh"},
              %{"from" => "refresh", "to" => "merged"}
            ]
        end)

      {:ok, workflow} = Parser.from_map(map)
      %{workflow: workflow}
    end

    test "waits for a person when the edge approves, and only then", %{workflow: workflow} do
      assert {:transition, %Transition{to: "merged"}} =
               Engine.after_update(workflow, "refresh", :done, %{})

      guarded = Workflow.with_merge_approval(workflow)

      assert {:approval, %Transition{to: "merged", approve: ["changeset"]}} =
               Engine.after_update(guarded, "refresh", :done, %{})
    end

    test "an edge whose max is used up is stuck before it is an approval", %{workflow: workflow} do
      guarded = Workflow.with_merge_approval(workflow)
      [edge] = Enum.filter(guarded.transitions, &(&1.from == "refresh"))
      capped = %{guarded | transitions: [%{edge | max: 1} | guarded.transitions -- [edge]]}

      assert {:stuck, {:max_exceeded, _edge}} =
               Engine.after_update(capped, "refresh", :done, %{Transition.id(edge) => 1})
    end
  end

  describe "secret_names/1" do
    test "is every name a state or a command hands out, once each, sorted", %{map: map} do
      map =
        map
        |> put_in(["states", "implementing", "secrets"], ["ZED", "ALPHA"])
        |> put_in(["states", "verifying", "secrets"], ["ALPHA"])
        |> put_in(["states", "implementing", "may_invoke"], %{"publish" => %{"max" => 1}})
        |> put_in(["commands"], %{
          "publish" => %{
            "run" => ".forge/publish.sh",
            "timeout" => "10m",
            "secrets" => ["MIDDLE"]
          }
        })

      {:ok, workflow} = Parser.from_map(map)

      assert Workflow.secret_names(workflow) == ["ALPHA", "MIDDLE", "ZED"]
    end

    test "is empty for a workflow that names none", %{map: map} do
      {:ok, workflow} = Parser.from_map(map)
      assert Workflow.secret_names(workflow) == []
    end
  end
end
