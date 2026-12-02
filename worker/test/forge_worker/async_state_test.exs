defmodule ForgeWorker.AsyncStateTest do
  @moduledoc """
  No test module of `worker` writes the state every other test can see, or runs outside the async
  pool (`docs/design/testing.md` § The source scan). `ForgeTest.SourceCheck` reads the test files at
  compile time and this asserts what it found; core's `ForgeTest.SourceCheckTest` shows each
  pattern failing.
  """

  use ForgeTest.Case, tier: :unit

  @offences ForgeTest.SourceCheck.scan(Path.expand("..", __DIR__), markers: :refuse)

  test "no test module offends against the standard" do
    assert @offences == [], "the tests offend:\n" <> Enum.join(@offences, "\n")
  end
end
