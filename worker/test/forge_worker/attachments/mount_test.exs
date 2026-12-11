defmodule ForgeWorker.Attachments.MountTest do
  @moduledoc """
  How the attached files' folder is made on a machine that cannot bind, and how mounts are read
  from `/proc/self/mountinfo` text (`docs/design/attachments.md` § The folder).

  What needs the kernel's `mount` found on the real `PATH`, or the machine's own
  `/proc/self/mountinfo`, is `ForgeWorker.Attachments.MountE2ETest`.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Attachments.Mount

  test "a machine that says nothing copies" do
    ForgeTest.Config.delete(:forge_worker, :attachments_mount)
    assert Mount.impl() == Mount.Copy

    ForgeTest.Config.put(:forge_worker, :attachments_mount, Mount.Bind)
    assert Mount.impl() == Mount.Bind
  end

  test "mountpoints finds every mount, whatever it is of, and reads an escaped path" do
    text = """
    36 35 98:0 / /mnt1 rw,noatime shared:1 - ext3 /dev/root rw
    42 29 0:45 / /var/lib/forge/jobs/b\\040c/attachments ro - ext4 /dev/x ro
    garbage
    """

    assert Mount.mountpoints(text) == ["/mnt1", "/var/lib/forge/jobs/b c/attachments"]
  end

  test "nine_p finds 9p mounts and no others, and reads an escaped path" do
    text = """
    36 35 98:0 / /mnt1 rw,noatime shared:1 - ext3 /dev/root rw
    41 29 0:44 / /var/lib/forge/jobs/a/archive ro,nosuid,nodev,noexec - 9p /tmp/archive.sock ro,access=any
    42 29 0:45 / /var/lib/forge/jobs/b\\040c/archive ro - 9p /tmp/x ro
    garbage
    """

    assert Mount.nine_p(text) == [
             "/var/lib/forge/jobs/a/archive",
             "/var/lib/forge/jobs/b c/archive"
           ]
  end

  test "a copy shows its source when it holds the same names" do
    base =
      Path.join(ForgeTest.Case.tmp_dir(), "forge-shows-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    dir = Path.join(base, "dir")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "a.txt"), "a")
    on_exit(fn -> File.rm_rf!(base) end)

    refute Mount.Copy.shows?(source, dir)
    File.mkdir_p!(dir)
    refute Mount.Copy.shows?(source, dir)
    assert Mount.Copy.refresh(source, dir) == :ok
    assert Mount.Copy.shows?(source, dir)
    File.write!(Path.join(source, "b.txt"), "b")
    refute Mount.Copy.shows?(source, dir)

    # A name the copy still holds that the source no longer does (a withdrawn file) is not shown.
    assert Mount.Copy.refresh(source, dir) == :ok
    assert Mount.Copy.shows?(source, dir)
    File.write!(Path.join(dir, "withdrawn.txt"), "gone")
    refute Mount.Copy.shows?(source, dir)
  end

  test "a copy is made by bind_ro, and unmounting one is nothing" do
    base =
      Path.join(ForgeTest.Case.tmp_dir(), "forge-copy-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    dir = Path.join(base, "dir")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "a.txt"), "a")
    on_exit(fn -> File.rm_rf!(base) end)

    assert Mount.Copy.bind_ro(source, dir) == :ok
    assert File.read!(Path.join(dir, "a.txt")) == "a"
    assert Mount.Copy.unmount(dir) == :ok
  end
end
