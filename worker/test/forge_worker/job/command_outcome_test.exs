defmodule ForgeWorker.Job.CommandOutcomeTest do
  @moduledoc """
  How a command job ends and what it says of it (`docs/design/commands.md`): the status the script
  gave, how it ended (`:own`, `:memory`, `:timeout`, `:cancelled`, `:never`), the log it kept, the
  files it staged, what the machine's health was told. **The process is not the subject**, so it is
  the seam's in-memory one (`ForgeWorker.Job.Proc.Memory`, a program of `ForgeWorker.Programs`):
  what is, a shell's quoting, a signal reaching a process group, a clean environment under `env -i`,
  stays in `ForgeWorker.Job.CommandTest`, and the one contract both processes are held to is
  `ForgeWorker.Job.ProcContract`.

  A timeout is the test's to send (`:timeout`), the grace the test's to keep out of reach.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures, only: [tmp_dir: 1, uuid: 0]

  alias ForgeCore.Job.{Result, Spec}
  alias ForgeWorker.Job.Command
  alias ForgeWorker.Programs
  alias ForgeWorker.RefusingSlice

  setup do
    ForgeWorker.Job.Proc.Memory.install()
    %{root: tmp_dir("command-root"), worktree: tmp_dir("command-worktree")}
  end

  defp spec(steps, overrides \\ %{}) do
    %Spec{
      job_id: uuid(),
      kind: :command,
      branch: "ticket/7",
      commit: String.duplicate("a", 40),
      env: nil,
      command: %{
        "name" => "build",
        "args" => Map.get(overrides, :args, []),
        "script" => Programs.script(steps),
        "at" => String.duplicate("b", 40),
        "timeout_ms" => Map.get(overrides, :timeout_ms, 3_600_000)
      }
    }
  end

  defp start(context, spec, opts \\ []) do
    {:ok, pid} =
      Command.start_link(
        [spec: spec, root: context.root, worktree: context.worktree, grace_ms: 3_600_000] ++ opts
      )

    pid
  end

  defp run_ending(context, spec, opts \\ []) do
    pid = start(context, spec, opts)
    {:ok, result, ending} = Command.await_ending(pid, 10_000)
    {result, ending, Path.join(context.root, spec.job_id)}
  end

  defp log(job_dir), do: File.read!(Command.log_path(job_dir))

  # The script is running in the stand-in and has not ended: the command has spawned it. A call to
  # the command is answered after the `continue` that spawned it, so the state is the one after.
  defp running(pid) do
    %{port: handle} = :sys.get_state(pid)
    assert is_pid(handle)
    handle
  end

  defp ceiling(readings_agent, memory_max) do
    ending = %{
      exit: %{code: "killed", status: "KILL", result: "signal"},
      memory: %{peak: memory_max, oom_kills: 1}
    }

    [
      slice: ForgeWorker.ScriptedSlice,
      slice_opts: %{memory_max: memory_max, readings: readings_agent, ending: ending}
    ]
  end

  # `systemd-run` reports a script killed by a signal as 255, which says nothing; the unit's last
  # reading says it was SIGKILL and counted an OOM kill, and the reason says so in words. It ran to a
  # status, so it stays `converged` (`docs/design/commands.md` § What the row holds).
  test "a script killed at its ceiling says so, and still ran to a status", context do
    {:ok, readings} = Agent.start_link(fn -> [nil] end)
    opts = ceiling(readings, 1_073_741_824)

    {result, :memory, _dir} = run_ending(context, spec([{:exit, 255}]), opts)

    assert %Result{outcome: :converged, exit_status: 255} = result
    assert result.reason == "the script was killed at its 1 GiB memory ceiling"

    # And a status of its own is only a status: with no kill counted, or with a kill of some other
    # process in its tree while the script itself exited.
    ending = opts[:slice_opts].ending

    for ending <- [
          %{ending | memory: %{peak: 1, oom_kills: 0}},
          %{ending | exit: %{code: "exited", status: "255", result: "exit-code"}}
        ] do
      opts = put_in(opts, [:slice_opts, :ending], ending)
      {result, :own, _dir} = run_ending(context, spec([{:exit, 255}]), opts)
      assert result.reason == nil, inspect(ending)
    end
  end

  # `ForgeWorker.Link` keeps a build by how the script ended, and not by the words of `reason`:
  # an exit status of 255 is a script's own answer or a kill at the ceiling, and only the slice's
  # reading can tell them apart.
  describe "how the script ended" do
    test "on its own, whatever its status", context do
      assert {%Result{exit_status: 3}, :own, _dir} = run_ending(context, spec([{:exit, 3}]))
    end

    test "by its timeout, which the test sends", context do
      pid = start(context, spec([:wait]))
      running(pid)
      send(pid, :timeout)

      assert {:ok, %Result{killed: :wall_clock, outcome: :error, exit_status: nil} = result,
              :timeout} = Command.await_ending(pid, 5_000)

      assert result.reason == "outlived its timeout"
    end

    test "by a cancel", context do
      pid = start(context, spec([:wait]))
      running(pid)
      Command.cancel(pid)

      assert {:ok, %Result{outcome: :cancelled, exit_status: nil, killed: :operator}, :cancelled} =
               Command.await_ending(pid, 5_000)
    end

    test "a script that ignores TERM is killed once the grace is up, which the test sends",
         context do
      pid = start(context, spec([:wait_ignoring_term]))
      handle = running(pid)
      send(pid, :timeout)

      # TERM was sent, and only TERM: the command is still waiting for the script.
      assert %{result: nil, killed: :wall_clock} = :sys.get_state(pid)
      assert ForgeWorker.Job.Proc.Memory.signals(handle) == ["TERM"]

      send(pid, :force_kill)

      assert {:ok, %Result{outcome: :error, exit_status: nil, reason: "outlived its timeout"},
              :timeout} = Command.await_ending(pid, 5_000)
    end

    test "never, when it could not be confined", context do
      assert {%Result{exit_status: nil}, :never, _dir} =
               run_ending(context, spec([{:echo, "ran"}]), slice: RefusingSlice)
    end

    test "a caller that asks after the end hears it too", context do
      pid = start(context, spec([{:exit, 0}]))

      # The script has ended when the command holds its result; asked before, the call would
      # simply wait, so this is the order a late caller sees.
      assert %{result: %Result{}} = until_concluded(pid)
      assert {:ok, %Result{exit_status: 0}, :own} = Command.await_ending(pid, 5_000)
    end
  end

  # No sleep: the command is asked for its state, which it answers between the messages it is
  # handling, until the script's status has been heard.
  defp until_concluded(pid, attempts \\ 100_000) do
    case :sys.get_state(pid) do
      %{result: nil} when attempts > 0 -> until_concluded(pid, attempts - 1)
      state -> state
    end
  end

  test "a head line is written before the script's output, which is appended to it", context do
    {_result, _ending, job_dir} =
      run_ending(context, spec([{:echo, "from the script"}]), head: "forge: the head")

    assert log(job_dir) == "forge: the head\nfrom the script\n"
  end

  # A command whose `systemd-run` could not reach PID 1 never ran: the machine's health hears of it
  # before the result, which the link then withholds.
  test "a command whose slice supervisor did not answer makes the machine unhealthy", context do
    # Unnamed, and found through its pid: a registered name is global state.
    {:ok, name} = ForgeWorker.Health.start_link(name: nil, link: self(), probe_ms: nil)
    {:ok, readings} = Agent.start_link(fn -> [nil] end)
    reason = "systemd-run could not reach PID 1: Failed to connect to bus: Connection timed out"

    opts = [
      slice: ForgeWorker.ScriptedSlice,
      slice_opts: %{readings: readings, ending: %{unreachable: reason}},
      health: name
    ]

    {_result, _ending, _job_dir} = run_ending(context, spec([{:exit, 1}]), opts)

    assert_received {:unhealthy, ^reason}
    assert ForgeWorker.Health.unhealthy(name) == reason
  end

  # A build that sizes its own parallelism by what it may use needs to be told it.
  test "tells the script its memory ceiling", context do
    steps = [{:echo, "ceiling [$FORGE_MEMORY_MAX]"}]

    {_result, _ending, job_dir} =
      run_ending(context, spec(steps), slice_opts: %{memory_max: 1_073_741_824})

    assert log(job_dir) == "ceiling [1073741824]\n"

    {_result, _ending, job_dir} = run_ending(context, spec(steps))
    assert log(job_dir) == "ceiling []\n"
  end

  test "runs the spec's script, with its arguments, and answers with the status", context do
    steps = [:echo_args, {:exit, 3}]
    args = ["--filter", "foo bar", "$HOME;id"]

    {result, _ending, job_dir} = run_ending(context, spec(steps, %{args: args}))

    assert %Result{status: :finished, outcome: :converged, exit_status: 3, killed: nil} = result
    assert is_integer(result.duration_ms)
    assert log(job_dir) == "--filter\nfoo bar\n$HOME;id\n"
  end

  # "Read at the pinned base commit": the checkout is the invocation's commit, and an agent that
  # edited the script there has not changed what the command does.
  test "runs the script it was given, never the one on the branch", context do
    File.mkdir_p!(Path.join([context.worktree, ".forge", "commands"]))

    File.write!(
      Path.join([context.worktree, ".forge", "commands", "build.sh"]),
      Programs.script([{:echo, "branch"}])
    )

    {_result, _ending, job_dir} = run_ending(context, spec([{:echo, "pinned"}]))
    assert log(job_dir) == "pinned\n"
  end

  test "a command that cannot be confined is not run", context do
    {result, _ending, job_dir} =
      run_ending(context, spec([{:echo, "ran"}]), slice: RefusingSlice)

    assert %Result{outcome: :error, exit_status: nil, reason: "could not be confined"} = result
    refute File.exists?(Command.log_path(job_dir))
  end

  # `produces: [build.log, pkg/*]`: the script writes into `$FORGE_OUT/pkg/`.
  test "stages the groups of files its script wrote, whatever its status", context do
    spec = spec([{:write, "$FORGE_OUT/pkg/app.bin", "built"}, {:exit, 1}])
    spec = %{spec | command: Map.put(spec.command, "outputs", ["pkg/*"])}

    {result, _ending, job_dir} = run_ending(context, spec)

    assert %Result{exit_status: 1, blobs: %{"pkg/app.bin" => %{"path" => path}}} = result
    assert File.read!(path) == "built"
    assert Path.dirname(path) == ForgeWorker.Job.Dir.blobs_dir(job_dir)
  end

  test "stages nothing for a command that outlived its timeout", context do
    spec = spec([{:write, "$FORGE_OUT/pkg/x", ""}, :wait])
    spec = %{spec | command: Map.put(spec.command, "outputs", ["pkg/*"])}

    pid = start(context, spec)
    running(pid)
    send(pid, :timeout)

    assert {:ok, %Result{outcome: :error, blobs: blobs}, :timeout} =
             Command.await_ending(pid, 5_000)

    assert blobs == %{}
  end

  test "refuses a job id that is not a UUID", context do
    Process.flag(:trap_exit, true)

    assert {:error, {%ArgumentError{}, _stack}} =
             Command.start_link(
               spec: %{spec([]) | job_id: "../x"},
               root: context.root,
               worktree: context.worktree
             )
  end

  # Criterion 14 and 38 of ticket 101: a script is started by its extension, and an extension that is
  # none of the five ends the command with a reason that names it, before anything is started
  # (`ForgeWorker.Job.Script`). The host is set for this test's processes through the overlay.
  test "on Windows a script with an extension that cannot be started ends before a process does",
       context do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    base = spec([{:exit, 0}])
    spec = put_in(base.command["run"], ".forge/commands/run.py")

    {result, :never, dir} = run_ending(context, spec)

    assert %Result{outcome: :error} = result

    assert result.reason ==
             "cannot start `run.py` on Windows: the extension `.py` is not one of .sh, .ps1, .cmd, .bat, .exe"

    # Written under the one name that never carries the repository's extension, and never started.
    refute File.exists?(Path.join(dir, "command.py"))
  end
end
