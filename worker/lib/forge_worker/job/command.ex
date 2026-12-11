defmodule ForgeWorker.Job.Command do
  @moduledoc """
  Runs one command job: a fixed script, an argument vector, a commit and a timeout
  (`docs/design/commands.md`). No harness, no credential, no prompt — the script's exit status is
  the result, and its combined output is the log.

  The script is the text the spec carries, read by the platform at the ticket's pinned commit, and
  written here into the job directory: the checkout supplies everything else and never the script,
  so an agent that edited `build.sh` on its branch does not change what `build` does.

  It runs the way an agent does (`ForgeWorker.Job.Runner`): inside the job's slice, with a clean
  environment, the argument vector passed to `exec` and never to a shell, in `nix develop` when
  the spec names an environment. Its stdin is `/dev/null` and its stdout and stderr go to one file.

  Options: `:spec` (required), `:root` (required, the job directory's parent), `:worktree`
  (required), `:slice`, `:slice_opts`, `:nix_env`, `:grace_ms` and `:head`, a line written to the log
  before the script's output, which the script's output is then appended to. Its log and the files of its
  groups staged for upload are in the worker's own directory (`ForgeWorker.Job.Dir.worker_dir/1`),
  which the script cannot reach.

  `:steps` (`ForgeWorker.Job.Steps`) is where it says how long its devshell and its script took:
  in `nix develop`, a one-line shell written innermost writes the time into `@marker` just before the script
  (`Exec.mark_start/3`), and the time between the spawn and that is the devshell and the rest the
  script. A missing or out-of-range marker, which only the job can cause, makes the devshell
  `unmeasured` and the script run from the spawn to the exit.
  """

  # The file the wrapper writes, in the job directory the job's user owns.
  @marker ".forge-script-started"
  # What a marker may hold: a millisecond clock reading is 13 digits.
  @marker_max 64

  use GenServer, restart: :temporary

  alias ForgeCore.Job.{Result, Spec}
  alias ForgeWorker.{Host, Log, Names}
  alias ForgeWorker.Job.{Dir, Exec, Proc, Script, Steps}

  @default_grace_ms :timer.seconds(10)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Blocks until the command ends, and returns its result. The process exits after replying."
  @spec await(pid(), timeout()) :: {:ok, Result.t()}
  def await(pid, timeout \\ :infinity), do: GenServer.call(pid, :await, timeout)

  @doc """
  As `await/2`, and also how the script ended: `:own` (it ran to a status), `:memory` (to a status
  its slice's memory ceiling gave it), `:timeout`, `:cancelled`, or `:never` (it did not run). The
  link decides whether to keep the build by it, and not by the text of `result.reason`
  (`docs/design/worker-tier.md` § The command copy).
  """
  @spec await_ending(pid(), timeout()) :: {:ok, Result.t(), ending()}
  def await_ending(pid, timeout \\ :infinity), do: GenServer.call(pid, :await_ending, timeout)

  @type ending :: :own | :memory | :timeout | :cancelled | :never

  @doc "Stops the command. Its result then says it was cancelled."
  @spec cancel(pid()) :: :ok
  def cancel(pid), do: GenServer.cast(pid, :cancel)

  @doc """
  Where a command job's combined output is written: the worker's own directory, not the job's.
  The shell that opens it is the worker's, and the link uploads it, so a log in the job directory
  was a name the script could replace with a link to any file the worker can read.
  """
  @spec log_path(String.t()) :: String.t()
  def log_path(job_dir), do: Path.join(Dir.worker_dir(job_dir), "command.log")

  @impl true
  def init(opts) do
    %Spec{kind: :command, job_id: job_id, command: command} = spec = Keyword.fetch!(opts, :spec)

    Dir.check_id!(job_id)
    job_dir = Path.join(Keyword.fetch!(opts, :root), job_id)
    File.rm_rf!(job_dir)
    File.rm_rf!(Dir.worker_dir(job_dir))
    Dir.worker_dir!(job_dir)
    File.mkdir_p!(Path.join(job_dir, "home"))
    File.mkdir_p!(Path.join(job_dir, "out"))
    host = Host.os()
    # **An equivalent mutant**: the name is `command` and an extension the worker chose
    # (`Script.file_name/2`), never what the platform sent, so Windows' rules can never refuse it and a
    # join that skipped them could not be told apart. It goes through `Names` all the same, so that
    # every place that makes a path from a name does (`docs/design/worker-windows.md` § Names are checked with Windows' rules).
    script = Names.join!(job_dir, Script.file_name(host, command["run"]), :segment)
    File.write!(script, Script.bytes(command))
    File.chmod!(script, 0o755)

    # What starts the script, decided here and before any spawn: on Windows a script whose extension
    # is none of the five ends the command with a reason that names it, and nothing is started
    # (`ForgeWorker.Job.Script`).
    {launch, refusal} =
      case Script.launcher(script, command["run"], command["args"] || []) do
        {:ok, launch} -> {launch, nil}
        {:error, reason} -> {nil, reason}
      end

    state = %{
      spec: spec,
      job_dir: job_dir,
      worktree: Keyword.fetch!(opts, :worktree),
      grace_ms: Keyword.get(opts, :grace_ms, @default_grace_ms),
      health: Keyword.get_lazy(opts, :health, &ForgeWorker.Health.server/0),
      started: System.monotonic_time(:millisecond),
      steps: Keyword.get(opts, :steps),
      launch: launch,
      refusal: refusal,
      spawned: nil,
      marked?: false,
      port: nil,
      slice: nil,
      slice_context: nil,
      killed: nil,
      waiters: [],
      result: nil,
      ending: nil
    }

    # The line the worker says before the script does; the script's output is appended to it.
    if head = Keyword.get(opts, :head), do: File.write!(log_path(job_dir), head <> "\n")

    {:ok, state, {:continue, {:spawn, opts, script}}}
  end

  @impl true
  def handle_continue({:spawn, _opts, _script}, %{refusal: reason} = state)
      when is_binary(reason) do
    Log.line("command.refused", :warning, reason, job_id: state.spec.job_id)
    {:noreply, conclude(state, nil)}
  end

  def handle_continue({:spawn, opts, _script}, %{spec: spec} = state) do
    # The command's project secrets, opened here at spawn and only here, into the file the script's
    # process loads before it runs (`ForgeWorker.Job.Exec`, `docs/design/secrets.md` § Delivery).
    secrets =
      for {name, {:secret, value}} <- ForgeWorker.Job.Secrets.env(Keyword.get(opts, :secrets)),
          do: {name, value}

    {secrets_file, secret_env} = Exec.deliver_secrets(state.job_dir, secrets)
    nix? = Exec.nix?(spec.env, Keyword.get(opts, :nix_env, false))
    marked? = nix? and state.steps != nil
    marker = if marked?, do: marker_path(state.job_dir)

    env =
      Exec.inherited_env() ++
        Exec.home_env(state.job_dir) ++
        [
          {"FORGE_JOB", state.job_dir},
          # Where the script writes its groups of files, one directory each
          # (`docs/design/workflow-grammar-v1.md` § Commands).
          {"FORGE_OUT", Path.join(state.job_dir, "out")},
          # The checkout, which is also the working directory the script starts in. Named
          # because the script is not in it: `$0` is the pinned copy in the job directory, so
          # a path climbed from `dirname "$0"` leaves the repository.
          {"FORGE_CHECKOUT", state.worktree}
        ] ++ Exec.memory_env(Keyword.get(opts, :slice_opts))

    slice = Keyword.get(opts, :slice) || ForgeWorker.Slice.impl()

    slice_opts =
      opts
      |> Keyword.get(:slice_opts, %{})
      |> Map.merge(%{
        job_id: spec.job_id,
        worktree: state.worktree,
        job_dir: state.job_dir,
        env: env,
        secrets_file: secrets_file
      })

    case slice.prepare(slice_opts) do
      {:ok, context} ->
        state = %{state | slice: slice, slice_context: context}
        Process.send_after(self(), :timeout, spec.command["timeout_ms"])
        spawned = System.os_time(:millisecond)

        {executable, args} = state.launch

        launch = %{
          executable: executable,
          args: args,
          env: env,
          secret_env: secret_env,
          cwd: state.worktree,
          log: log_path(state.job_dir),
          marker: marker,
          secrets_file: secrets_file,
          nix_env: if(nix?, do: spec.env),
          slice: slice,
          slice_context: context
        }

        {:noreply, %{state | port: Proc.impl().start(launch), spawned: spawned, marked?: marked?}}

      {:error, reason} ->
        # A command that cannot be confined is not run unconfined: it ends with no status.
        Log.line("slice.failed", :error, "could not make a slice: #{inspect(reason)}",
          job_id: spec.job_id
        )

        {:noreply, conclude(state, nil)}
    end
  end

  # A script that ran to a status leaves what it wrote, whatever the status: a failing test run's
  # screenshots are what the failure is. One stopped, or whose slice could not be made, is not
  # read.
  defp stage(result, %{spec: spec} = state, :converged),
    do: ForgeWorker.Job.Blobs.stage(result, state.job_dir, Spec.group_outputs(spec))

  defp stage(result, _state, _outcome), do: result

  @impl true
  def handle_call(:await, from, %{result: nil} = state),
    do: {:noreply, %{state | waiters: [{from, :result} | state.waiters]}}

  def handle_call(:await_ending, from, %{result: nil} = state),
    do: {:noreply, %{state | waiters: [{from, :ending} | state.waiters]}}

  def handle_call(:await, _from, %{result: result} = state),
    do: {:stop, :normal, {:ok, result}, state}

  def handle_call(:await_ending, _from, %{result: result, ending: ending} = state),
    do: {:stop, :normal, {:ok, result, ending}, state}

  @impl true
  def handle_cast(:cancel, state), do: {:noreply, kill(state, :operator)}

  @impl true
  def handle_info({port, {:exit_status, status}}, %{port: port, result: nil} = state) do
    {:noreply, conclude(state, status)}
  end

  def handle_info(:timeout, %{result: nil} = state), do: {:noreply, kill(state, :wall_clock)}

  def handle_info(:force_kill, %{port: port, result: nil} = state) when port != nil do
    Proc.impl().signal(port, "KILL")
    {:noreply, state}
  end

  def handle_info(:release, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  defp kill(%{killed: nil, port: port} = state, reason) when port != nil do
    Proc.impl().signal(port, "TERM")
    Process.send_after(self(), :force_kill, state.grace_ms)
    %{state | killed: reason}
  end

  defp kill(state, _reason), do: state

  # What the slice can say of the script's process, once it has run: nothing when it never did.
  # The second clause is an equivalent mutant as things stand: the only conclusion with no status
  # is a slice that could not be made, which the first clause has already answered. It is kept for
  # the day a status can be missing with a slice in hand, when asking the slice would be wrong.
  defp ending(%{slice: nil}, _status), do: nil
  defp ending(_state, nil), do: nil

  defp ending(state, _status) do
    ending = state.slice.ended(state.slice_context, log_path(state.job_dir))

    # A command whose `systemd-run` could not reach PID 1 never ran: the machine's failure, said
    # before the result so that the link withholds it (`docs/design/worker-tier.md` § How a machine
    # finds out).
    if reason = ending.unreachable, do: ForgeWorker.Health.unreachable(reason, state.health)
    ending
  end

  # **A script killed at its ceiling ran to a status** — `systemd-run` reports the signal as 255 —
  # and stays `converged`, but its reason says what the 255 was (`docs/design/commands.md` § What
  # the row holds), by the rule a run's reason uses (`Memory.killed/2`).
  defp killed_for_memory(ending, state) do
    case ForgeWorker.Job.Memory.killed(ending, get_in(state, [:slice_context, :memory_max])) do
      nil -> nil
      killed -> "the script was " <> killed
    end
  end

  # Says where the time went: from the spawn to the marker is the devshell, from the marker to the
  # exit the script. A script that never ran has neither.
  defp time_steps(%{steps: nil}, _status, _ended), do: :ok

  defp time_steps(%{spawned: nil, steps: steps}, _status, _ended) do
    Steps.skip(steps, "devshell", "not_run")
    Steps.skip(steps, "script", "not_run")
  end

  defp time_steps(%{steps: steps, spawned: spawned} = state, _status, ended) do
    case marked_at(state, spawned, ended) do
      nil ->
        Steps.skip(steps, "devshell", if(state.marked?, do: "unmeasured", else: "no_env"))
        Steps.record(steps, "script", spawned, ended - spawned)

      marked ->
        Steps.record(steps, "devshell", spawned, marked - spawned)
        Steps.record(steps, "script", marked, ended - marked)
    end
  end

  # The marker's time, when the wrapper wrote one that lies between the spawn and the exit: a
  # script that wrote its own file, or an empty one, is unmeasured and not believed.
  defp marked_at(%{marked?: false}, _spawned, _ended), do: nil

  defp marked_at(state, spawned, ended) do
    with {:ok, text} <- read_marker(marker_path(state.job_dir)),
         {marked, ""} <- Integer.parse(String.trim(text)),
         true <- marked >= spawned and marked <= ended do
      marked
    else
      _unmeasured -> nil
    end
  end

  # **The job's user owns the marker, and the worker reads it as root**: a link to `/dev/zero` would
  # be read for ever and a FIFO would block for ever, with the slice's processes already killed. So
  # it is read as `Job.Dir` reads what a job owns: only a regular file, only a few bytes of it, and
  # `lstat` first, which does not follow a link. Nothing can swap it between the `lstat` and the
  # `open`: the job's processes are gone by now when it ran in a slice (`conclude/2` cleans the slice up first).
  defp read_marker(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @marker_max <-
           File.lstat(path),
         {:ok, fd} <- :file.open(path, [:read, :raw, :binary]) do
      read_and_close(fd)
    else
      _not_a_small_regular_file -> :error
    end
  end

  # Reading at most `@marker_max` bytes is an equivalent mutant of the size check in `read_marker/1`
  # (a file that passed it is no longer than that), kept so that the read stays bounded on its own
  # if the check above it is ever changed.
  defp read_and_close(fd) do
    case :file.read(fd, @marker_max) do
      {:ok, text} -> {:ok, text}
      _eof_or_error -> :error
    end
  after
    :file.close(fd)
  end

  defp marker_path(job_dir), do: Path.join(job_dir, @marker)

  defp ended(status, nil), do: {:converged, status, nil, :own}
  defp ended(status, reason), do: {:converged, status, reason, :memory}

  # `docs/design/commands.md` § An invocation is a job: `converged` whenever the script ran to a
  # status, whatever the status; `cancelled` when stopped; `error`, with no status, when it
  # outlived its timeout or its slice could not be made — a script that will not start still
  # exits, 127 from `env`, and that is a status like any other. A killed command's status is the
  # signal's, and reporting it would read as the script's own answer.
  defp conclude(state, status) do
    ended = System.os_time(:millisecond)
    Exec.remove_secrets(state.job_dir)
    if state.slice, do: state.slice.cleanup(state.slice_context)
    ending = ending(state, status)
    time_steps(state, status, ended)

    {outcome, exit_status, reason, how} =
      case {state.killed, status} do
        {:operator, _status} -> {:cancelled, nil, "cancelled", :cancelled}
        {:wall_clock, _status} -> {:error, nil, "outlived its timeout", :timeout}
        {nil, nil} -> {:error, nil, state.refusal || "could not be confined", :never}
        {nil, status} -> ended(status, killed_for_memory(ending, state))
      end

    result =
      %Result{
        status: :finished,
        outcome: outcome,
        exit_status: exit_status,
        killed: state.killed,
        reason: reason,
        duration_ms: System.monotonic_time(:millisecond) - state.started
      }
      |> stage(state, outcome)

    Enum.each(state.waiters, fn
      {from, :result} -> GenServer.reply(from, {:ok, result})
      {from, :ending} -> GenServer.reply(from, {:ok, result, how})
    end)

    # A caller that has not asked yet is about to — the link awaits straight after starting — so
    # the result is held briefly for it, as `Runner` holds one.
    if state.waiters == [], do: Process.send_after(self(), :release, :timer.seconds(5))
    if state.waiters != [], do: send(self(), :release)

    %{state | result: result, ending: how, waiters: []}
  end
end
