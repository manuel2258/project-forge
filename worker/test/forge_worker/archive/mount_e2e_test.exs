defmodule ForgeWorker.Archive.MountE2ETest do
  @moduledoc """
  What the kernel is asked to mount, and how a mount left behind is found
  (`docs/design/archive.md` § The worker's side).

  **Why end to end.** The kernel's `mount` is a script of the test's own, found on the process's
  real `PATH` and run as a subprocess: that is what is asked of it, and what it answers. Two tests
  read the machine's own `/proc/self/mountinfo` (what is a mountpoint is the kernel's to say).
  """

  # `PATH` is the process's, shared: the kernel's `mount` is a script of the test's own.

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Archive.Mount

  # What a message asks before it names a file as there (`ForgeWorker.Attachments.shows?/1`).
  test "a bind shows its source only while the folder is a mountpoint" do
    assert Mount.NineP.shows?("/anywhere", "/")
    refute Mount.NineP.shows?("/anywhere", "/nonexistent/attachments")
  end

  test "unmounting what is not mounted is not an error" do
    assert Mount.NineP.unmount("/nonexistent/archive") == :ok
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

    defp fake_mount(%{bin: bin, record: record}, status) do
      script = Path.join(bin, "mount")

      File.write!(
        script,
        "#!/bin/sh\nprintf '%s\\n' \"$@\" > #{record}\necho refused >&2\nexit #{status}\n"
      )

      File.chmod!(script, 0o755)
    end

    test "is asked for a read-only 9p mount of the socket, with the options that refuse more",
         context do
      fake_mount(context, 0)

      assert Mount.NineP.mount("/w/archive.sock", "/j/archive") == :ok

      assert File.read!(context.record) |> String.split("\n", trim: true) ==
               [
                 "-t",
                 "9p",
                 "-o",
                 Enum.join(Mount.options(), ","),
                 "/w/archive.sock",
                 "/j/archive"
               ]
    end

    test "that the kernel refuses is an error with what it said", context do
      fake_mount(context, 32)

      assert Mount.NineP.mount("/w/archive.sock", "/j/archive") ==
               {:error, {:mount, 32, "refused"}}
    end
  end
end
