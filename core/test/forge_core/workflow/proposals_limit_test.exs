defmodule ForgeCore.Workflow.ProposalsLimitTest do
  @moduledoc """
  `proposals: <0..5>` on an agent state (`docs/design/ticket-proposals.md` § Any job, and its
  limit): what the parser reads, and where the validator refuses it.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Workflow.Parser

  @base """
  version: 1
  initial: refining
  commands:
    build: { run: .forge/commands/build.sh, timeout: 10m }
  states:
    refining:
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md]
      budget: { turns: 5, tokens: 200k }
    chatting:
      chat: true
      prompt: agents/chat.md
      inputs: [ticket]
      produces: [notes.md]
    building:
      invoke: [build]
      exit: { "0": done, "*": failed }
    refresh:
      on_enter: update
    review_ready: {}
  transitions:
    - { from: refining, to: chatting }
    - { from: chatting, to: building }
    - { from: building, to: refresh }
    - { from: building, to: review_ready, when: failed }
    - { from: refresh, to: review_ready }
  limits: { ticket_tokens: 1M }
  """

  defp base_map do
    {:ok, map} = YamlElixir.read_from_string(@base)
    map
  end

  defp put_state(map, state, value), do: put_in(map, ["states", state, "proposals"], value)

  defp refused(map, state) do
    case Parser.from_map(map) do
      {:ok, _} ->
        []

      {:error, errors} ->
        errors
        |> Enum.filter(&(&1.path == "states.#{state}.proposals"))
        |> Enum.map(& &1.message)
    end
  end

  test "an agent state and a chat step take 0 to 5, and nothing says nil" do
    assert {:ok, workflow} = Parser.from_map(base_map())
    assert workflow.states["refining"].proposals == nil

    for n <- 0..5, state <- ["refining", "chatting"] do
      assert {:ok, workflow} = base_map() |> put_state(state, n) |> Parser.from_map()
      assert workflow.states[state].proposals == n
    end
  end

  test "a number outside 0 to 5, or not a whole number, is refused by name" do
    for bad <- [-1, 6, 100, 2.5, "two", true, [2]] do
      assert [message] = base_map() |> put_state("refining", bad) |> refused("refining"),
             inspect(bad)

      assert message =~ "0 to 5"
    end
  end

  test "a command state, a person's state and an update state refuse it" do
    for state <- ["building", "review_ready", "refresh"] do
      assert [message] = base_map() |> put_state(state, 2) |> refused(state), state
      assert message =~ "not allowed on a"
    end
  end
end
