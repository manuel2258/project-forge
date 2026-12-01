defmodule Forge.SpendRuntimeConfigTest do
  @moduledoc """
  The node's daily cap as `config/runtime.exs` reads it from the system environment. It evaluates
  the file in a VM of its own that has the variables it names (`Forge.RuntimeConfigRead`), so it
  writes no variable in the suite's.

  **Why end to end.** It is the one place the runtime configuration is read from a real system
  environment, which a lower tier may neither write nor read.
  """

  use ForgeTest.Case, tier: :e2e

  # Counted in weighted tokens since protocol 11; the dollar variable is refused rather than
  # converted, as a malformed value always was (`config/runtime.exs`).
  describe "the node's daily cap, from the environment" do
    defp runtime(env) do
      Forge.RuntimeConfigRead.read(
        [Path.expand("../../config/runtime.exs", __DIR__)],
        :test,
        env,
        ~w(FORGE_DAILY_TOKENS FORGE_DAILY_COST_USD)
      )
    end

    test "FORGE_DAILY_TOKENS takes the notation of a budget" do
      for {text, tokens} <- [
            {"4M", 4_000_000},
            {"800k", 800_000},
            {"84.2M", 84_200_000},
            {"5000", 5000}
          ] do
        assert runtime(%{"FORGE_DAILY_TOKENS" => text})[:forge][Forge.Spend][:daily_tokens] ==
                 tokens
      end
    end

    test "a value that is not a positive number of tokens stops the node starting" do
      for bad <- ["0", "-4M", "four", "4G", "", "1e308M", "1e20"] do
        assert_raise RuntimeError, ~r/FORGE_DAILY_TOKENS must be a positive number/, fn ->
          runtime(%{"FORGE_DAILY_TOKENS" => bad})
        end
      end
    end

    test "the dollar variable stops the node starting, and names its replacement" do
      assert_raise RuntimeError, ~r/FORGE_DAILY_TOKENS/, fn ->
        runtime(%{"FORGE_DAILY_COST_USD" => "5"})
      end
    end
  end
end
