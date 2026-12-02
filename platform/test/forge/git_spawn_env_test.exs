defmodule Forge.GitSpawnEnvTest do
  @moduledoc """
  What a child the platform starts inherits (`Forge.Git.spawn_cmd/3`): the node's environment, which
  a test says for its own processes with `:spawn_env` and never by writing the VM's. It is what lets
  the tests of the git endpoint prove a variable the platform holds does not reach a hook, without
  setting it for every other test.

  **Why end to end.** A real child process, and the environment it really starts with.
  """

  use Forge.Case, tier: :e2e

  @script ~S|printf '%s:%s' "$FORGE_SPAWN_A" "$FORGE_SPAWN_B"|
  @node [{"FORGE_SPAWN_A", "node"}, {"FORGE_SPAWN_B", "node"}]

  defp env_of_child(opts) do
    {out, 0} = Forge.Git.spawn_cmd("sh", ["-c", @script], opts)
    out
  end

  test "a child inherits what the test says the node's environment holds" do
    ForgeTest.Config.put(:forge, :spawn_env, @node)
    assert env_of_child([]) == "node:node"
  end

  test "what the call sets wins over what the node held, and a removal removes it" do
    ForgeTest.Config.put(:forge, :spawn_env, @node)

    assert env_of_child(env: [{"FORGE_SPAWN_B", "call"}]) == "node:call"
    assert env_of_child(env: [{"FORGE_SPAWN_A", nil}]) == ":node"
  end

  test "nothing is inherited that nothing was said to hold" do
    assert env_of_child([]) == ":"
  end
end
