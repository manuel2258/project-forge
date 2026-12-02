defmodule ForgeWorker.SpawnEnvTest do
  @moduledoc """
  What the worker says its own environment held, for the children it starts
  (`ForgeWorker.Config.spawn_env/0`): a test sets `:spawn_env` for its own processes and never the
  VM's environment, and the places a child is started put it beneath what they pass themselves.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Config

  test "nothing is inherited that nothing was said to hold" do
    assert Config.spawn_env() == []
    assert Config.port_env() == []
    assert Config.with_spawn_env([{"A", "1"}]) == [{"A", "1"}]
  end

  test "a port is given the variables as charlists" do
    ForgeTest.Config.put(:forge_worker, :spawn_env, [{"FORGE_X", "held"}])

    assert Config.port_env() == [{:env, [{~c"FORGE_X", ~c"held"}]}]
  end

  test "what a call sets or removes wins over what the worker held" do
    ForgeTest.Config.put(:forge_worker, :spawn_env, [
      {"A", "worker"},
      {"B", "worker"},
      {"C", "worker"}
    ])

    assert Config.with_spawn_env([{"A", "call"}, {"B", nil}]) ==
             [{"A", "call"}, {"B", nil}, {"C", "worker"}]
  end
end
