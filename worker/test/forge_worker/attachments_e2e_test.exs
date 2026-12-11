defmodule ForgeWorker.AttachmentsE2ETest.LeavingSlice do
  @moduledoc "`Slice.Direct`, saying when it is asked to hand a job's files back."

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def leave(_owner, paths) do
    # Once, to whoever watches the first of them: a call is for one job's directories.
    ForgeWorker.RecordingBind.tell(hd(paths), {:left, paths})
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

defmodule ForgeWorker.AttachmentsE2ETest do
  @moduledoc """
  The attached files' folder as a job directory has it (`docs/design/attachments.md` § The folder):
  gone with the job, gone before the files are handed back, and gone from a directory the sweep
  removes — and no other job's.

  **Why end to end.** The sweep sizes each directory with the machine's own `du` before it removes
  it, which the guard refuses below e2e.
  """

  # The mount is told the root of this test's own directory (`ForgeWorker.RecordingBind`).

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.{Attachments, RecordingBind, Slice}

  setup do
    root = tmp_dir("attachments")
    job_dir = Path.join(root, "job")
    File.mkdir_p!(job_dir)
    RecordingBind.watch(root)
    %{root: root, job_dir: job_dir}
  end

  # This runs when any job ends. Another job's folder on the machine is live, and unmounting it
  # leaves that job with an empty mountpoint under a prompt that promises the files.
  @tag :tmp_dir
  test "releases the folder of a directory it removes, and of no other", %{tmp_dir: tmp_dir} do
    RecordingBind.watch(tmp_dir)

    old = Path.join(tmp_dir, "11111111-1111-1111-1111-111111111111")
    recent = Path.join(tmp_dir, "22222222-2222-2222-2222-222222222222")
    File.mkdir_p!(Path.join(old, "home"))
    File.mkdir_p!(Path.join(recent, "home"))
    File.touch!(old, System.os_time(:second) - 8 * 24 * 60 * 60)

    assert ForgeWorker.Job.Dir.sweep(tmp_dir, 7 * 24 * 60 * 60 * 1000) == 1

    released = Path.join(old, "attachments")
    live = Path.join(recent, "attachments")
    assert_received {:unbound, ^released}
    refute_received {:unbound, ^live}
  end

  test "handing a job's files back releases the folder first", context do
    :ok = Attachments.start(context.job_dir)
    folder = Attachments.dir(context.job_dir)
    assert RecordingBind.bound?(folder)
    flush()

    Slice.leave({Slice.Direct, %{kind: :direct, job_id: "j"}}, [context.job_dir])

    assert_received {:unbound, ^folder}
    refute RecordingBind.bound?(folder)
  end

  # The order is the whole reason: the `chown -R` that takes a job's files back must not meet a live
  # mount, which it would walk and fail on.
  test "handing the files back releases the folder before the slice is asked to", context do
    :ok = Attachments.start(context.job_dir)
    flush()

    Slice.leave({ForgeWorker.AttachmentsE2ETest.LeavingSlice, %{}}, [context.job_dir])

    folder = Attachments.dir(context.job_dir)
    job_dir = context.job_dir
    assert [{:unbound, ^folder}, {:left, [^job_dir]}] = messages()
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
