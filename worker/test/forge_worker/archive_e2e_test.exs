defmodule ForgeWorker.ArchiveE2ETest.LeavingSlice do
  @moduledoc "`Slice.Direct`, saying when it is asked to hand a job's files back."

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def leave(_owner, paths) do
    # Once, to whoever watches the first of them: a call is for one job's directories.
    ForgeWorker.RecordingMount.tell(hd(paths), {:left, paths})
  end

  @impl ForgeWorker.Slice
  defdelegate prepare(opts), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate wrap(executable, args, context), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate cleanup(context), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate enter(job_id), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate own(owner, paths), to: ForgeWorker.Slice.Direct
  @impl ForgeWorker.Slice
  defdelegate run_as(owner, executable, args), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.ArchiveE2ETest do
  @moduledoc """
  The archive as a job directory has it (`docs/design/archive.md` § The worker's side): made once
  the directory is prepared, gone with the job, and gone before the files are handed back.

  **Why end to end.** `Archive.start/3` makes the door's socket directory in the machine's
  temporary directory and serves a real unix socket in it, and the sweep sizes each directory with
  the machine's own `du`: the guard refuses both below e2e.
  """

  # Not async, as before: `:platform_url` below is application-wide. The mount is not: it is told
  # the root of this test's own directory (`ForgeWorker.RecordingMount`).

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.{Archive, RecordingBind, RecordingMount, Slice}

  @grant %{url: "http://platform.test", token: "secret-token"}

  setup do
    root = tmp_dir("archive")
    job_dir = Path.join(root, "job")
    File.mkdir_p!(job_dir)
    RecordingMount.watch(root)
    %{root: root, job_dir: job_dir}
  end

  test "starting serves a socket in a private directory of its own and mounts it", context do
    assert Archive.start(context.job_dir, @grant, "j") == :ok

    folder = Archive.dir(context.job_dir)
    assert_received {:mounted, socket, ^folder}
    assert File.exists?(socket)
    assert File.dir?(folder)
    assert File.stat!(Path.dirname(socket)).mode |> Bitwise.band(0o777) == 0o700

    assert String.starts_with?(
             Path.dirname(socket),
             Path.join(System.tmp_dir!(), "forge-archive-")
           )

    # Short enough for any root: a unix socket's path is at most 107 bytes.
    assert byte_size(socket) < 80
  end

  test "releasing unmounts, stops the server and takes the socket away; again is nothing",
       context do
    :ok = Archive.start(context.job_dir, @grant, "j")
    assert_received {:mounted, socket, _}
    flush()
    assert Archive.release(context.job_dir) == :ok

    folder = Archive.dir(context.job_dir)
    assert_received {:unmounted, ^folder}
    refute File.exists?(socket)
    refute File.exists?(Path.dirname(socket))

    assert Archive.release(context.job_dir) == :ok
    assert Archive.release(Path.join(context.job_dir, "never-started")) == :ok
  end

  # The runner makes the attached files' bind and then starts the archive: starting the archive
  # released both, so the harness began on an empty directory (ticket 75).
  test "starting leaves the attached files' folder where it is, which releasing does not",
       context do
    RecordingBind.watch(context.root)
    folder = ForgeWorker.Attachments.dir(context.job_dir)
    :ok = ForgeWorker.Attachments.start(context.job_dir)
    assert RecordingBind.bound?(folder)
    flush()

    assert Archive.start(context.job_dir, @grant, "j") == :ok
    refute_received {:unbound, _}
    assert RecordingBind.bound?(folder)

    # A mount that fails takes down its own server and nothing beside it.
    RecordingMount.watch(context.root, mount: {:error, :boom})
    assert {:error, :boom} = Archive.start(context.job_dir, @grant, "j")
    refute_received {:unbound, _}
    assert RecordingBind.bound?(folder)

    assert Archive.release(context.job_dir) == :ok
    assert_received {:unbound, ^folder}
    refute RecordingBind.bound?(folder)
  end

  test "a resume starts over: what was mounted is released first, and the socket is new",
       context do
    :ok = Archive.start(context.job_dir, @grant, "j")
    assert_received {:mounted, first, _}
    flush()
    :ok = Archive.start(context.job_dir, @grant, "j")

    folder = Archive.dir(context.job_dir)
    assert_received {:unmounted, ^folder}
    assert_received {:mounted, second, ^folder}
    assert second != first
    assert File.exists?(second)
    refute File.exists?(first)
  end

  test "a mount that fails is an error and leaves no server", context do
    RecordingMount.watch(context.root, mount: {:error, :boom})

    assert Archive.start(context.job_dir, @grant, "j") == {:error, :boom}
    assert_received {:mounted, socket, _}
    refute File.exists?(socket)
    refute File.exists?(Path.dirname(socket))
  end

  # This runs when any job ends. Another job's archive on the machine is live, and unmounting it
  # leaves that job with an empty mountpoint under a prompt that promises the folder.
  @tag :tmp_dir
  test "releases the archive of a directory it removes, and of no other", %{tmp_dir: tmp_dir} do
    RecordingMount.watch(tmp_dir)

    old = Path.join(tmp_dir, "11111111-1111-1111-1111-111111111111")
    recent = Path.join(tmp_dir, "22222222-2222-2222-2222-222222222222")
    File.mkdir_p!(Path.join(old, "home"))
    File.mkdir_p!(Path.join(recent, "home"))
    File.touch!(old, System.os_time(:second) - 8 * 24 * 60 * 60)

    assert ForgeWorker.Job.Dir.sweep(tmp_dir, 7 * 24 * 60 * 60 * 1000) == 1

    released = Path.join(old, "archive")
    live = Path.join(recent, "archive")
    assert_received {:unmounted, ^released}
    refute_received {:unmounted, ^live}
  end

  test "handing a job's files back releases the archive first", context do
    :ok = Archive.start(context.job_dir, @grant, "j")
    flush()

    Slice.leave({Slice.Direct, %{kind: :direct, job_id: "j"}}, [context.job_dir])

    folder = Archive.dir(context.job_dir)
    assert_received {:unmounted, ^folder}
  end

  # The order is the whole reason for the change: the `chown -R` that takes a job's files back must
  # not meet a live mount, which it would walk — a download of every file, and an error on each.
  test "handing the files back releases the archive before the slice is asked to", context do
    :ok = Archive.start(context.job_dir, @grant, "j")
    flush()

    Slice.leave({ForgeWorker.ArchiveE2ETest.LeavingSlice, %{}}, [context.job_dir])

    folder = Archive.dir(context.job_dir)
    job_dir = context.job_dir
    assert [{:unmounted, ^folder}, {:left, [^job_dir]}] = messages()
  end

  defp messages do
    receive do
      message -> [message | messages()]
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end
end
