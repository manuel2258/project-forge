defmodule ForgeWorker.Attachments.MountE2ETest do
  @moduledoc """
  What the kernel is asked to mount for the attached files' folder, and how a mount left behind is
  found (`docs/design/attachments.md` § The folder).

  **Why end to end.** The kernel's `mount` and `umount` are scripts of the test's own, found on the
  process's real `PATH` and run as subprocesses: that is what is asked of them, and what they
  answer. Two tests read the machine's own `/proc/self/mountinfo` (what is a mountpoint is the
  kernel's to say).
  """

  # `PATH` is the process's, shared: the kernel's `mount` is a script of the test's own.

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Attachments.Mount

  # What a message asks before it names a file as there (`ForgeWorker.Attachments.shows?/1`).
  test "a bind shows its source only while the folder is a mountpoint" do
    assert Mount.Bind.shows?("/anywhere", "/")
    refute Mount.Bind.shows?("/anywhere", "/nonexistent/attachments")
  end

  test "unmounting what is not mounted is not an error" do
    assert Mount.Bind.unmount("/nonexistent/attachments") == :ok
    assert Mount.detach("/nonexistent/attachments") == :ok
  end

  describe "the kernel's mount" do
    setup do
      bin =
        Path.join(
          ForgeTest.Case.tmp_dir(),
          "forge-mount-bin-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(bin)
      # The `PATH` the worker was started with, for this test's processes only.
      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "PATH" => bin <> ":" <> System.get_env("PATH")
      })

      on_exit(fn -> File.rm_rf!(bin) end)

      %{bin: bin, record: Path.join(bin, "args")}
    end

    # Appends each call's arguments, one call a line, and says `refused` on stderr.
    defp fake(%{bin: bin, record: record}, program, status) do
      script = Path.join(bin, program)

      File.write!(
        script,
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> #{record}\necho refused >&2\nexit #{status}\n"
      )

      File.chmod!(script, 0o755)
    end

    defp calls(%{record: record}), do: record |> File.read!() |> String.split("\n", trim: true)

    test "is asked for a bind, and then for the same mount read-only, refusing more", context do
      fake(context, "mount", 0)

      assert Mount.Bind.bind_ro("/w/attachments", "/j/attachments") == :ok

      assert calls(context) == [
               "--bind /w/attachments /j/attachments",
               "-o remount,bind,ro,nosuid,nodev,noexec /j/attachments"
             ]
    end

    test "that the kernel refuses is an error with what it said", context do
      fake(context, "mount", 32)

      assert Mount.Bind.bind_ro("/w/attachments", "/j/attachments") ==
               {:error, {:mount, 32, "refused"}}
    end

    # For one release (`Mount.unmount_nine_p/2`): a machine updated in place can hold a 9p mount of
    # the retired archive, which the sweep of a job directory must not meet.
    test "a 9p mount left under the root is unmounted lazily, and nothing else is", context do
      fake(context, "umount", 0)

      info = """
      41 29 0:44 / /jobs/job/archive ro - 9p x ro
      42 29 0:45 / /elsewhere/job/archive ro - 9p x ro
      43 29 0:46 / /jobs/job/other rw - ext4 /dev/x rw
      """

      assert Mount.unmount_nine_p("/jobs", info) == 1
      assert calls(context) == ["-l /jobs/job/archive"]
    end

    test "one that will not go is not counted", context do
      fake(context, "umount", 32)
      assert Mount.unmount_nine_p("/jobs", "41 29 0:44 / /jobs/a/archive ro - 9p x ro\n") == 0
    end
  end
end
