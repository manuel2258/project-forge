defmodule Forge.ConfigTest do
  @moduledoc """
  What `Forge.Config.get_env/2` gives a test (`docs/design/testing.md` § No global state): in a unit
  test the default and never the application's environment, unless the test set the scope for its
  own processes. `Forge.Merge.Watch` is a scope `config/test.exs` sets, which is what makes the first
  test fail when the unit tier reads the environment.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Config

  test "a unit test with nothing set gets the default, not the application's environment" do
    # That the application's environment does say `[inline: true]` is `Forge.ConfigIntegrationTest`'s:
    # a unit test may not read it, which is the point.
    assert Config.get_env(Forge.Merge.Watch, :the_default) == :the_default
  end

  test "a scope the test sets is read by the test and by a process it started" do
    ForgeTest.Config.put(:forge, Forge.Merge.Watch, inline: false)

    assert Config.get_env(Forge.Merge.Watch, :the_default) == [inline: false]

    assert Task.await(Task.async(fn -> Config.get_env(Forge.Merge.Watch, :the_default) end)) ==
             [inline: false]
  end
end
