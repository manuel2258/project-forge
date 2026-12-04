defmodule Forge.Look.SetupsConfigTest do
  use ForgeTest.Case, tier: :integration

  alias Forge.Look.Setups

  # The other branch — the node's environment, for `bin/look`, whose process no test owns — writes
  # what every test reads, so no test runs it; running `bin/look` with a setup that configures
  # something (`image_builds`) is its check.
  test "a setup built inside a test configures that test, and not the node every test shares" do
    Setups.put_config(:forge, :look_setups_put_config_probe, answer: 42)

    assert ForgeTest.Config.get_env(:forge, :look_setups_put_config_probe) == [answer: 42]
    assert Application.get_env(:forge, :look_setups_put_config_probe) == nil
  end
end
