defmodule ForgeTest do
  @moduledoc """
  The shared kit for the three projects' tests (`docs/design/testing.md`).

  It lives in `core/test/shared` and is compiled by `core`, `worker` and `platform` in `:test`
  only, so no release has it. Every module in it is named `ForgeTest.*`, and the coverage figure
  ignores them: they are test support, exercised by definition.
  """

  @doc """
  Starts ExUnit with the kit: the owner registry, the guard and the formatter that holds every
  module to its tier. Every project's `test_helper.exs` calls it instead of `ExUnit.start/1`.
  """
  def start(opts \\ []) do
    {:ok, _} = ForgeTest.Guard.start()
    ExUnit.start(Keyword.merge([formatters: [ExUnit.CLIFormatter, ForgeTest.Formatter]], opts))
  end
end
