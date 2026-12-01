defmodule Forge.AsyncStateTest do
  @moduledoc """
  No test module of `platform` writes the state every other test can see, or runs outside the async
  pool (`docs/design/testing.md` § The source scan; ticket 68 began it with the application
  environment, after `Forge.OidcTest` flaked two runs in five on a fake issuer's provider list left
  set by an async module).

  `ForgeTest.SourceCheck` reads the test files at compile time and this asserts what it found; core's
  `ForgeTest.SourceCheckTest` shows each pattern failing. A module on `test/legacy_modules.txt` is
  not scanned: it is still to be moved, and the list only gets shorter.

  **What it does not see:** a write made in a support module an async test calls, which is a
  different file. `ForgeTest.Guard` sees that one, where it happens.
  """

  use Forge.Case, tier: :unit

  @offences ForgeTest.SourceCheck.scan(Path.expand("..", __DIR__))

  test "no test module offends against the standard" do
    assert @offences == [], "the tests offend:\n" <> Enum.join(@offences, "\n")
  end
end
