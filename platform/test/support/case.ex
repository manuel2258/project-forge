defmodule Forge.Case do
  @moduledoc """
  The test case of a platform test that needs no database: `use Forge.Case, tier: :unit`.

  It is `ForgeTest.Case` and the test's own directories and git (`Forge.TestDirs`); it exists so that a platform module names the
  platform's case, and so that the platform can add what every unit test wants (a fixture, an
  import) without touching the shared kit. A test that needs the database uses `Forge.DataCase`.
  """

  defmacro __using__(opts) do
    ForgeTest.Tier.using(
      opts,
      __CALLER__,
      ForgeTest.Tier.tiers(),
      quote do
        setup do
          Forge.TestDirs.own()
          :ok
        end
      end
    )
  end
end
