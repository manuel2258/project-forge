defmodule ForgeWorker.Archive.MountTest do
  @moduledoc """
  What the kernel is asked to mount, and how a mount left behind is found
  (`docs/design/archive.md` § The worker's side).

  What needs the kernel's `mount` found on the real `PATH`, or the machine's own
  `/proc/self/mountinfo`, is `ForgeWorker.Archive.MountE2ETest`.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Archive.Mount

  test "the kernel's options refuse writes, setuid, devices and execution" do
    options = Mount.options()

    for option <- ~w(ro nosuid nodev noexec trans=unix version=9p2000.L cache=none),
        do: assert(option in options)
  end

  test "mounted finds 9p mounts and no others, and reads an escaped path" do
    text = """
    36 35 98:0 / /mnt1 rw,noatime shared:1 - ext3 /dev/root rw
    41 29 0:44 / /var/lib/forge/jobs/a/archive ro,nosuid,nodev,noexec - 9p /tmp/archive.sock ro,access=any
    42 29 0:45 / /var/lib/forge/jobs/b\\040c/archive ro - 9p /tmp/x ro
    garbage
    """

    assert Mount.mounted(text) == [
             "/var/lib/forge/jobs/a/archive",
             "/var/lib/forge/jobs/b c/archive"
           ]
  end

  test "a machine with no mount says so in one file" do
    dir = Path.join(ForgeTest.Case.tmp_dir(), "forge-none-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    refute Mount.None.serves?("/x")
    assert Mount.None.mount(nil, dir) == :ok
    assert File.ls!(dir) == ["README.md"]
    assert File.read!(Path.join(dir, "README.md")) =~ "not mounted"
    assert Mount.None.unmount(dir) == :ok
    assert Mount.NineP.serves?("/x")
  end

  test "a copy shows its source when it holds the same names" do
    base =
      Path.join(ForgeTest.Case.tmp_dir(), "forge-shows-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    dir = Path.join(base, "dir")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "a.txt"), "a")
    on_exit(fn -> File.rm_rf!(base) end)

    refute Mount.None.shows?(source, dir)
    File.mkdir_p!(dir)
    refute Mount.None.shows?(source, dir)
    assert Mount.None.refresh(source, dir) == :ok
    assert Mount.None.shows?(source, dir)
    File.write!(Path.join(source, "b.txt"), "b")
    refute Mount.None.shows?(source, dir)

    # A name the copy still holds that the source no longer does (a withdrawn file) is not shown.
    assert Mount.None.refresh(source, dir) == :ok
    assert Mount.None.shows?(source, dir)
    File.write!(Path.join(dir, "withdrawn.txt"), "gone")
    refute Mount.None.shows?(source, dir)
  end
end
