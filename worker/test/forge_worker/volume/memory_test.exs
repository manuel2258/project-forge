defmodule ForgeWorker.Volume.MemoryTest do
  @moduledoc """
  What `ForgeWorker.Volume.Memory` does that is its own, not the contract's: the one place it is
  stricter than the real implementations, and what a test says it refuses.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Volume
  alias ForgeWorker.Volume.Memory

  setup do
    Memory.install()
    %{dir: ForgeTest.Case.tmp_dir()}
  end

  test "it is the volume in force for the test that installed it, and for no other", %{dir: dir} do
    assert Volume.impl() == Memory
    assert :ok = Memory.create(Path.join(dir, "v"))
    assert Memory.volume?(Path.join(dir, "v"))
    refute Memory.volume?(dir)
  end

  test "a plain directory is not deleted, though btrfs's fallback would: the code is told", %{
    dir: dir
  } do
    plain = Path.join(dir, "plain")
    File.mkdir_p!(plain)

    assert_raise Memory.Unsupported, fn -> Memory.delete(plain) end
    assert File.dir?(plain)
    assert_raise Memory.Unsupported, fn -> Volume.recreate(Memory, plain) end
  end

  test "a snapshot onto a path that exists is refused", %{dir: dir} do
    seed = Path.join(dir, "seed")
    taken = Path.join(dir, "taken")
    :ok = Memory.create(seed)
    File.mkdir_p!(taken)

    assert {:error, {:exists, ^taken}} = Memory.snapshot(seed, taken)
  end

  test "what the test says to refuse is refused, a snapshot by a fragment and a delete by a path",
       %{dir: dir} do
    seed = Path.join(dir, "seed")
    :ok = Memory.create(seed)

    ForgeTest.Config.put(:forge_worker, :refuse_snapshot, "no-snapshots")
    assert {:error, :refused} = Memory.snapshot(seed, Path.join(dir, "no-snapshots/one"))
    refute File.exists?(Path.join(dir, "no-snapshots"))
    assert :ok = Memory.snapshot(seed, Path.join(dir, "jobs/one"))

    ForgeTest.Config.put(:forge_worker, :refuse_delete, Path.join(dir, "jobs/one"))
    assert {:error, :refused} = Memory.delete(Path.join(dir, "jobs/one"))
    assert File.dir?(Path.join(dir, "jobs/one"))
    assert :ok = Memory.delete(seed)
  end

  test "the inode travels with a rename, and a deleted volume's number is forgotten", %{dir: dir} do
    one = Path.join(dir, "one")
    :ok = Memory.create(one)
    File.rename!(one, Path.join(dir, "two"))
    assert Memory.volume?(Path.join(dir, "two"))

    register = ForgeWorker.Config.get_env(:volume_register)
    assert Agent.get(register, &MapSet.size/1) == 1

    assert :ok = Memory.delete(Path.join(dir, "two"))

    # The register is read, and not only a fresh directory's inode: a file system hands out a number
    # again when it likes, so a stale one would be seen only some of the time.
    assert Agent.get(register, &MapSet.size/1) == 0
    File.mkdir_p!(Path.join(dir, "again"))
    refute Memory.volume?(Path.join(dir, "again"))
  end
end
