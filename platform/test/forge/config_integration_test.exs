defmodule Forge.ConfigIntegrationTest do
  @moduledoc """
  The other half of `Forge.ConfigTest`: an integration test with nothing set reads the application's
  environment, which is where the suite's own settings are (`config/test.exs`).
  """

  use ForgeTest.Case, tier: :integration

  test "an integration test with nothing set gets the application's environment" do
    assert Forge.Config.get_env(Forge.Merge.Watch, :the_default) == [inline: true]
  end
end
