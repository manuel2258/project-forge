defmodule ForgeWorker.Job.RunnerE2ETest.RecordingSlice do
  @moduledoc "A slice that only reports what it was asked to make, and runs the command as it is."

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def prepare(opts) do
    send(opts.reply_to, {:slice_prepared, opts})
    {:ok, opts}
  end

  @impl ForgeWorker.Slice
  def wrap(executable, args, _context), do: {executable, args}

  @impl ForgeWorker.Slice
  def cleanup(_context), do: :ok

  @impl ForgeWorker.Slice
  defdelegate enter(job_id), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate own(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate run_as(owner, executable, args), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate leave(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.Job.RunnerE2ETest.WrapReportingSlice do
  @moduledoc "Reports the command it was asked to confine, and runs it unchanged."

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def prepare(opts), do: {:ok, opts}

  @impl ForgeWorker.Slice
  def wrap(executable, args, context) do
    send(context.reply_to, {:wrapped, executable, args})
    {executable, args}
  end

  @impl ForgeWorker.Slice
  def cleanup(_context), do: :ok

  @impl ForgeWorker.Slice
  defdelegate enter(job_id), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate own(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate run_as(owner, executable, args), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate leave(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.Job.RunnerE2ETest do
  @moduledoc """
  What the runner does about the process it starts that no stand-in can show: the command it hands
  the slice to confine (`nix develop` on the project's flake, the loader that reads the secrets
  file), which is `ForgeWorker.Job.Proc.Port`'s and not the runner's own. The rest of the runner is
  in `ForgeWorker.Job.RunnerTest`, on the in-memory process.

  **Why end to end.** The command `Proc.Port` builds for a real process: the in-memory process
  starts nothing, so it has no wrapper to look at.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeCore.Job.Result
  alias ForgeWorker.Job.Runner
  alias ForgeWorker.Job.RunnerE2ETest.{RecordingSlice, WrapReportingSlice}

  setup do
    %{root: tmp_dir("root"), worktree: tmp_dir("worktree")}
  end

  defp run(context, scenario, extra \\ []) do
    test_pid = self()

    opts =
      [
        spec: Keyword.get(extra, :spec, spec()),
        root: context.root,
        worktree: context.worktree,
        sink: fn event -> send(test_pid, {:event, event}) end,
        harness_opts:
          Keyword.get(extra, :harness_opts,
            executable: fake_executable(),
            credential: {:api_key, "secret-key"}
          ),
        # Merged, not appended: a second `:extra_env` key is one `Keyword.get/2` never reads, and a
        # test that passed a secret through it once passed without the secret ever arriving.
        extra_env: [{"FAKE_SCENARIO", scenario} | Keyword.get(extra, :extra_env, [])]
      ] ++ Keyword.drop(extra, [:spec, :harness_opts, :extra_env])

    {:ok, pid} = Runner.start_link(opts)
    pid
  end

  # `docs/decisions.md`: the environment is entered through `nix develop` on the project's own
  # flake, and the spec names which one. Nothing asserted the command that produces, so a
  # machine with `nix_env` on could have been running the harness outside the environment its
  # build needs and the job would only have failed later, in the build.
  # Both await the run before ending: the harness writes under `root`, which `on_exit` removes,
  # and a removal racing those writes fails the test for nothing it asserts.
  test "with nix_env the harness runs inside the project's environment", context do
    pid =
      run(context, "success",
        nix_env: true,
        slice: WrapReportingSlice,
        slice_opts: %{reply_to: self()}
      )

    # The secrets' loader is innermost, inside the environment: `nix develop` never holds them.
    assert_receive {:wrapped, "nix", ["develop", ".#implement", "--command" | rest]}
    assert ["/bin/sh", "-c", _loader, "forge-secrets", _file, executable | _flags] = rest
    assert executable == fake_executable()
    {:ok, _result} = Runner.await(pid, 30_000)
  end

  test "without it the harness is run as it is", context do
    pid = run(context, "success", slice: WrapReportingSlice, slice_opts: %{reply_to: self()})

    assert_receive {:wrapped, "/bin/sh", ["-c", _loader, "forge-secrets", _file, executable | _]}
    assert executable == fake_executable()
    {:ok, _result} = Runner.await(pid, 30_000)

    # A harness given no secret at all is started as it is.
    pid =
      run(context, "success",
        slice: WrapReportingSlice,
        slice_opts: %{reply_to: self()},
        harness_opts: [executable: fake_executable()]
      )

    assert_receive {:wrapped, executable, _args}
    assert executable == fake_executable()
    {:ok, _result} = Runner.await(pid, 30_000)
  end

  # The job directory a result's run used. Its stderr is kept beside it, in the worker's own.
  defp job_dir(%Result{stderr_path: path}),
    do: path |> Path.dirname() |> String.replace_suffix(".worker", "")

  defp events do
    receive_all([])
  end

  defp receive_all(acc) do
    receive do
      {:event, event} -> receive_all([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # `docs/design/attachments.md` § The folder: the files people attached are shown before the
  # harness starts and gone when the job ends, and a job that is promised the folder and cannot have
  # it does not start.
  describe "the attached files' folder" do
    setup context do
      # Told of this test's own folders only: the mount is the suite's one, routed by root, and
      # nothing is written to the application environment for another test's runner to read.
      ForgeWorker.RecordingBind.watch(context.root)
    end

    test "is bound before the harness starts and released when the job ends", context do
      spec = spec()
      folder = Path.join([context.root, spec.job_id, "attachments"])

      pid = run(context, "success", spec: spec, attachments: [])
      assert {:ok, %Result{} = result} = Runner.await(pid, 30_000)

      # Released as the job starts (what an earlier run left), bound, and released as it ends.
      assert [{:unbound, ^folder}, {:bound, _source, ^folder}, {:unbound, ^folder}] = binds()
      assert result.outcome == :converged
    end

    # What happened, in order, as this test's mailbox has it: the mount tells only of the folders
    # under this test's own root (`ForgeWorker.RecordingBind`), so every message here is its own.
    defp binds do
      receive do
        {:bound, _, _folder} = message -> [message | binds()]
        {:unbound, _folder} = message -> [message | binds()]
      after
        0 -> []
      end
    end

    # `Slice.Systemd.prepare/1` hands the job directory to the job's user with a recursive `chown`,
    # which on a directory that already held the bind would walk it and fail on every file.
    test "is bound after the slice is made and before it is released, never before", context do
      pid =
        run(context, "success",
          slice: RecordingSlice,
          slice_opts: %{reply_to: self()},
          attachments: []
        )

      assert {:ok, _result} = Runner.await(pid, 30_000)
      assert lifecycle() == [:slice, :unbound, :bound, :unbound]
    end

    defp lifecycle do
      receive do
        {:slice_prepared, _} -> [:slice | lifecycle()]
        {:bound, _, _} -> [:bound | lifecycle()]
        {:unbound, _} -> [:unbound | lifecycle()]
      after
        0 -> []
      end
    end

    # Everything the runner does to the mount comes to this mailbox, in order, before the harness's
    # first event: the folder is a mountpoint when the harness starts.
    test "is bound when the harness's first event comes", context do
      spec = spec()
      folder = Path.join([context.root, spec.job_id, "attachments"])

      pid = run(context, "success", spec: spec, attachments: [])
      assert {:ok, _result} = Runner.await(pid, 30_000)

      assert bound_at_harness_start(folder) == :bound
      # And it is released when the job ends.
      refute ForgeWorker.RecordingBind.bound?(folder)
    end

    # What the folder was when the harness's first event came, from the mailbox's order.
    defp bound_at_harness_start(folder, state \\ :never) do
      receive do
        {:bound, _source, ^folder} -> bound_at_harness_start(folder, :bound)
        {:unbound, ^folder} -> bound_at_harness_start(folder, :unbound)
        {:event, %{type: "job.harness.started"}} -> state
        _other -> bound_at_harness_start(folder, state)
      after
        0 -> flunk("the harness never started")
      end
    end

    test "is not made for a job with no attachments", context do
      pid = run(context, "success")
      assert {:ok, _result} = Runner.await(pid, 30_000)

      refute_received {:bound, _, _}
      refute File.exists?(Path.join([context.root, spec().job_id, "attachments"]))
    end

    test "that cannot be bound ends the job with nothing started", context do
      ForgeWorker.RecordingBind.watch(context.root, bind: {:error, :boom})
      pid = run(context, "success", attachments: [])

      assert {:ok, result} = Runner.await(pid, 30_000)
      assert result.outcome == :error
      assert result.exit_status == nil
      assert events() == []
    end
  end
end
