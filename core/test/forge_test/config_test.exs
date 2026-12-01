defmodule ForgeTest.ConfigTest do
  @moduledoc """
  What a test sets for its own processes (`ForgeTest.Config`), and what no other process sees.
  The write-through of a legacy module, which writes the application environment, is the child
  suite's (`ForgeTest.ChildSuiteTest`): a unit test may not write it.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.Config

  test "a value a test sets is what the test reads" do
    Config.put(:forge_kit, Scope, dir: "mine")
    assert Config.lookup(:forge_kit, Scope) == {:ok, [dir: "mine"]}
    assert Config.get_env(:forge_kit, Scope) == [dir: "mine"]
  end

  test "a unit test with nothing set is told to use the code's default, not the environment" do
    assert Config.lookup(:forge_kit, Nothing) == :default
  end

  test "a process the test starts reads the test's value" do
    Config.put(:forge_kit, Scope, 1)
    assert Task.await(Task.async(fn -> Config.lookup(:forge_kit, Scope) end)) == {:ok, 1}
  end

  test "a process no test owns reads the application's value, not a test's" do
    Config.put(:forge_kit, Scope, 1)
    me = self()
    stranger = spawn(fn -> send(me, {:read, Config.lookup(:forge_kit, Scope)}) end)

    assert stranger
    assert_receive {:read, :global}
  end

  test "a put from a process no test owns changes nothing: an on_exit restore cannot leak a directory" do
    me = self()

    spawn(fn ->
      Config.put(:forge_kit, Leak, :leaked)
      Config.delete(:forge_kit, Leak)
      send(me, {:env, Application.fetch_env(:forge_kit, Leak)})
    end)

    assert_receive {:env, :error}
  end

  test "another test's value is not seen" do
    other = spawn(fn -> receive(do: (:stop -> :ok)) end)
    ForgeTest.Owner.register(other, tier: :unit, module: __MODULE__, test: :other)
    on_exit(fn -> ForgeTest.Owner.unregister(other) end)
    :ets.insert(:forge_test_owners, {{:config, other, :forge_kit, Scope}, :theirs})

    assert Config.lookup(:forge_kit, Scope) == :default
  end

  test "a unit test's value does not reach the application environment" do
    Config.put(:forge_kit, Scope, 1)
    assert Application.fetch_env(:forge_kit, Scope) == :error
  end

  test "delete forgets the value" do
    Config.put(:forge_kit, Scope, 1)
    Config.delete(:forge_kit, Scope)
    assert Config.lookup(:forge_kit, Scope) == :default
  end
end
