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
  starts nothing, so it has no wrapper to look at; and the archive's own server, which makes a
  directory and a unix socket in the system's temporary directory, outside the unit tier's.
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

  # `docs/design/archive.md` § The worker's side: the folder is there before the harness starts and
  # gone when the job ends, and a job that is promised one and cannot have it does not start.
  describe "the archive" do
    setup context do
      # Told of this test's own folders only: the mount is the suite's one, routed by root, and
      # nothing is written to the application environment for another test's runner to read.
      ForgeWorker.RecordingMount.watch(context.root)
    end

    @grant %{url: "http://platform.test", token: "secret-token"}

    test "is mounted before the harness starts and released when the job ends", context do
      pid = run(context, "success", archive: @grant)
      assert {:ok, %Result{} = result} = Runner.await(pid, 30_000)

      # Released as the job starts (what an earlier run left), mounted, and released as it ends.
      folder = Path.join(job_dir(result), "archive")

      assert [{:unmounted, ^folder}, {:mounted, _socket, ^folder}, {:unmounted, ^folder}] =
               mounts()

      assert result.outcome == :converged
    end

    # What happened, in order, as this test's mailbox has it: the mount tells only of the folders
    # under this test's own root (`ForgeWorker.RecordingMount`), so every message here is its own.
    defp lifecycle do
      receive do
        {:slice_prepared, _} -> [:slice | lifecycle()]
        {:mounted, _, _folder} -> [:mounted | lifecycle()]
        {:unmounted, _folder} -> [:unmounted | lifecycle()]
      after
        0 -> []
      end
    end

    defp mounts do
      receive do
        {:mounted, _, _folder} = message -> [message | mounts()]
        {:unmounted, _folder} = message -> [message | mounts()]
      after
        0 -> []
      end
    end

    # `Slice.Systemd.prepare/1` hands the job directory to the job's user with a recursive `chown`,
    # which on a directory that already held the mount would walk it and fail on every file.
    test "is mounted after the slice is made and before it is released, never before", context do
      pid =
        run(context, "success",
          slice: RecordingSlice,
          slice_opts: %{reply_to: self()},
          archive: @grant
        )

      assert {:ok, _result} = Runner.await(pid, 30_000)
      assert lifecycle() == [:slice, :unmounted, :mounted, :unmounted]
    end

    # The attached files' folder is bound before the archive starts, and the archive's start used to
    # release it: the harness began on an empty directory (ticket 75). Everything the runner does to
    # the two mounts comes to this mailbox, in order, before the harness's first event.
    test "does not take the attached files' folder down when it starts", context do
      ForgeWorker.RecordingBind.watch(context.root)
      spec = spec()
      folder = Path.join([context.root, spec.job_id, "attachments"])

      pid = run(context, "success", spec: spec, archive: @grant, attachments: [])
      assert {:ok, _result} = Runner.await(pid, 30_000)

      assert bound_at_harness_start(folder) == :bound
      # And it is released when the job ends, with the archive.
      refute ForgeWorker.RecordingBind.bound?(folder)
    end

    # The same reason as the archive's: the slice's recursive `chown` would walk the bind.
    test "the attached files' folder is bound after the slice is made, never before", context do
      ForgeWorker.RecordingBind.watch(context.root)

      pid =
        run(context, "success",
          slice: RecordingSlice,
          slice_opts: %{reply_to: self()},
          archive: @grant,
          attachments: []
        )

      assert {:ok, _result} = Runner.await(pid, 30_000)
      assert lifecycle_with_binds() == [:slice, :unbound, :bound, :unbound]
    end

    defp lifecycle_with_binds do
      receive do
        {:slice_prepared, _} -> [:slice | lifecycle_with_binds()]
        {:bound, _, _} -> [:bound | lifecycle_with_binds()]
        {:unbound, _} -> [:unbound | lifecycle_with_binds()]
        {:mounted, _, _} -> lifecycle_with_binds()
        {:unmounted, _} -> lifecycle_with_binds()
      after
        0 -> []
      end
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

    # A Windows machine has no 9P mount, so the folder is not made at all and the job starts: the
    # prompt says the project's past is not available there (`ForgeCore.Prompt.compose/3`). The runner
    # is not started on the host Linux's own process with the host set to Windows (every path would
    # be a Windows one), so the decision is asked of the function that makes it.
    test "is not made on a Windows host, and the job is started without it", context do
      ForgeTest.Config.put(:forge_worker, :host_os, :windows)
      job_dir = Path.join(context.root, spec().job_id)
      File.mkdir_p!(job_dir)
      state = %{job_dir: job_dir, spec: spec()}

      assert Runner.with_archive(state, [archive: @grant], fn -> :started end) == :started

      refute_received {:mounted, _, _}
      refute_received {:unmounted, _}
      refute File.exists?(Path.join(job_dir, "archive"))
    end

    test "is not made for a job with no grant", context do
      pid = run(context, "success")
      assert {:ok, _result} = Runner.await(pid, 30_000)

      refute_received {:mounted, _, _}
      refute File.exists?(Path.join([context.root, spec().job_id, "archive"]))
    end

    test "that cannot be mounted ends the job with nothing started", context do
      ForgeWorker.RecordingMount.watch(context.root, mount: {:error, :boom})
      pid = run(context, "success", archive: @grant)

      assert {:ok, result} = Runner.await(pid, 30_000)
      assert result.outcome == :error
      assert result.exit_status == nil
      assert events() == []
    end
  end
end
