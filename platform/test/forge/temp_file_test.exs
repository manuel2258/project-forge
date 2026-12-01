defmodule Forge.TempFileTest do
  @moduledoc """
  What `Forge.TempFile` promises in place of `Plug.Upload`'s: a new empty file under the test's own
  root, removed when the process that asked for it dies unless it was removed first. The request
  paths each delete their file themselves, so their tests pass with the reaper doing nothing; the
  tests here are the ones that fail without it.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.TempFile

  # A unit test reads no settings but its own: the root is this test's directory.
  setup do
    ForgeTest.Config.put(:forge, :tmp_root, ForgeTest.Case.tmp_dir())
    :ok
  end

  # A process that is not linked to the test, so that the test decides when it dies. Started with
  # `Agent.start/1`, which records the test among its `$ancestors`: it reads the test's own root.
  defp holder(prefix) do
    {:ok, holder} = Agent.start(fn -> TempFile.random_file(prefix) end)
    {holder, Agent.get(holder, fn {:ok, path} -> path end)}
  end

  # The monitor's `:DOWN` reached the reaper when the process died; a call it answers is after it.
  defp stop_and_settle(holder) do
    ref = Process.monitor(holder)
    Agent.stop(holder)
    assert_receive {:DOWN, ^ref, :process, ^holder, _reason}
    _ = :sys.get_state(Forge.TempFile.Reaper)
    :ok
  end

  test "a file is under the test's own root, and new and empty" do
    {holder, path} = holder("forge-test")

    assert String.starts_with?(path, TempFile.dir() <> "/forge-test-")
    assert String.starts_with?(TempFile.dir(), ForgeTest.Case.tmp_dir())
    assert File.read!(path) == ""
    stop_and_settle(holder)
  end

  test "a file is removed when the process that asked for it dies" do
    {holder, path} = holder("forge-test")
    assert File.exists?(path)

    stop_and_settle(holder)

    refute File.exists?(path)
  end

  test "every file of a process goes with it, and another process's does not" do
    {holder, first} = holder("forge-test")
    {:ok, second} = Agent.get(holder, fn _ -> TempFile.random_file("forge-test") end)
    {other, kept} = holder("forge-test")

    stop_and_settle(holder)

    refute File.exists?(first)
    refute File.exists?(second)
    assert File.exists?(kept)
    stop_and_settle(other)
    refute File.exists?(kept)
  end

  test "a file its owner deleted is forgotten: a new file at that path survives the death" do
    {holder, path} = holder("forge-test")

    assert :ok = TempFile.delete(path)
    refute File.exists?(path)

    File.write!(path, "somebody else's")
    # The reaper has been told to forget it before it hears of the death.
    _ = :sys.get_state(Forge.TempFile.Reaper)
    stop_and_settle(holder)

    assert File.read!(path) == "somebody else's"
  end
end
