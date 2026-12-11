defmodule ForgeWorker.Job.Proc do
  @moduledoc """
  The process a job starts and supervises: one script, with its environment, its secrets, its
  working directory and where its output goes (`docs/design/testing.md` § Seams).

  A behaviour, so that a test whose subject is what the worker does with a process's status — a
  command that ended, was stopped, outlived its timeout — need not start one:

    * `ForgeWorker.Job.Proc.Port` starts the real thing, as `ForgeWorker.Job.Command` always did:
      the wrappers (the start marker, the secrets loader, `nix develop`, the slice), a shell that
      redirects and `exec`s `env -i`, and a port.
    * `ForgeWorker.Job.Proc.Windows` starts a Windows machine's programs through `forge-job.exe`,
      which puts each in a Job Object (`docs/design/worker-windows.md`). It is not run by the
      contract suite, which needs a Windows machine; its `port_spec/2` is held by unit tests and
      the whole of it by the self test (`ForgeWorker.SelfTest`).
    * `ForgeWorker.Job.Proc.Memory` (test support) runs an Elixir stand-in for a script of
      `ForgeWorker.Programs`, and starts nothing.

  Both send the starting process what a port does: `{handle, {:exit_status, status}}` when it ends,
  and are signalled by `signal/2`. **One contract suite** (`ForgeWorker.Job.ProcContract`) is run
  against both.

  The launch is a map: `:executable` and `:args` (the script and its argument vector), `:env` (the
  plain variables, the whole of its environment), `:cwd`, `:log` (the one file both streams are
  appended to), `:marker` (a path, when the start is to be timed), `:secrets_file`, `:nix_env` (the
  devshell, or nil), and `:slice` and `:slice_context` (nil for none).

  A harness run (`ForgeWorker.Job.Runner`) starts through it too, and asks for what a command does
  not: `:output` is `:log` (the default: both streams appended to `:log`, and stdin empty — a
  command's `:stdin` is not read) or `{:lines, max, stderr_path}`, which sends the starter each
  stdout line as `{handle, {:data, {:eol | :noeol, line}}}` — a line longer than `max` in chunks, the
  last `:eol` — and `{handle, :eof}` when the output has ended, and keeps stderr in `stderr_path`.
  Its `:stdin` is `:pipe` (the default: a conversation, written to with `write/2` and ended by
  `close_input/1`) or `{:file, path}` (the prompt, redirected in); there is no `:null` for it.
  **`:eof` and the status come in either order**: a port says the status as the process ends and
  the end of the output as the pipe closes, which a short script can have the other way about, and
  the runner concludes when it has both.
  """

  @type launch :: %{
          required(:executable) => String.t(),
          required(:args) => [String.t()],
          required(:env) => [{String.t(), String.t()}],
          required(:cwd) => String.t(),
          required(:log) => String.t(),
          optional(:marker) => String.t() | nil,
          optional(:secrets_file) => String.t() | nil,
          optional(:nix_env) => String.t() | nil,
          optional(:slice) => module() | nil,
          optional(:slice_context) => term(),
          optional(:stdin) => :pipe | {:file, String.t()},
          optional(:output) => :log | {:lines, pos_integer(), String.t()}
        }

  @doc "Starts the process; the caller is sent `{handle, {:exit_status, status}}` when it ends."
  @callback start(launch()) :: port() | pid()

  @doc "Sends the signal `name` (TERM or KILL) to the process and everything it started."
  @callback signal(port() | pid(), String.t()) :: term()

  @doc "Writes to the process's stdin, which a launch with `stdin: :pipe` has. `{:error, :closed}` once the handle is closed: a port its owner has closed, an in-memory program that has ended. **A real port whose program has ended and which nobody has closed takes the write without an error and then exits with `:epipe`**, which kills an owner that does not trap exits (seen in review, with the runner's own options; the contract does not hold it, and the proposal `runner-dies-writing-to-an-ended-harness` is the fix)."
  @callback write(port() | pid(), iodata()) :: :ok | {:error, :closed}

  @doc "Ends the process's stdin, as the pipe closing does, leaving its stdout open for what it has still to say."
  @callback close_input(port() | pid()) :: :ok | {:error, :closed}

  @doc "Whether `term` is what `start/1` returns: a port, or the pid of an in-memory process."
  defguard is_handle(term) when is_port(term) or is_pid(term)

  @doc """
  The implementation in force: the real one for this machine — `Proc.Windows` on Windows,
  `Proc.Port` anywhere else — unless a test says otherwise.
  """
  @spec impl() :: module()
  def impl do
    ForgeWorker.Config.seam(
      :proc,
      if(ForgeWorker.Host.windows?(),
        do: ForgeWorker.Job.Proc.Windows,
        else: ForgeWorker.Job.Proc.Port
      )
    )
  end
end

defmodule ForgeWorker.Job.Proc.Port do
  @moduledoc """
  The real process (`ForgeWorker.Job.Proc`): what `ForgeWorker.Job.Command` did itself before the
  seam, moved and not rewritten.

  The shell redirects and then `exec`s `env -i` with only the assignments passed as arguments —
  none of them a secret, which the script's process loads itself, as the runner's does
  (`ForgeWorker.Job.Exec`); `exec` keeps it the process group leader a signal reaches everything
  through. The log is one file for both streams, because a build's error is only legible beside
  what it printed first.
  """

  @behaviour ForgeWorker.Job.Proc

  alias ForgeWorker.Job.Exec

  # Cannot collide with a message: every line the runner writes to a streaming harness is JSON,
  # so a line that is not JSON is not a message.
  @close_sentinel "__FORGE_CLOSE__"

  @impl ForgeWorker.Job.Proc
  def start(launch) do
    {executable, args} = wrap(launch)

    case launch[:output] do
      {:lines, max, stderr} -> lines(launch, executable, args, max, stderr)
      _log -> log(launch, executable, args)
    end
  end

  # Marker innermost, then the secrets loader, `nix develop`, the slice's wrap.
  defp wrap(launch) do
    {executable, args} = {launch.executable, launch.args}

    {executable, args} =
      case launch[:marker] do
        nil -> {executable, args}
        marker -> Exec.mark_start(executable, args, marker)
      end

    {executable, args} = Exec.load_secrets(executable, args, launch[:secrets_file])
    {executable, args} = Exec.nix(executable, args, launch[:nix_env], launch[:nix_env] != nil)

    case launch[:slice] do
      nil -> {executable, args}
      slice -> slice.wrap(executable, args, launch[:slice_context])
    end
  end

  defp log(launch, executable, args) do
    Port.open({:spawn_executable, "/bin/sh"}, [
      :binary,
      :exit_status,
      {:args,
       [
         "-c",
         ~s(log="$1"; shift; exec /usr/bin/env -i "$@" </dev/null >>"$log" 2>&1),
         "forge-command",
         launch.log
       ] ++ assignments(launch) ++ [executable | args]},
      {:cd, launch.cwd}
      | ForgeWorker.Config.port_env()
    ])
  end

  defp lines(launch, executable, args, max, stderr) do
    stdin = Map.get(launch, :stdin, :pipe)
    prompt = with {:file, path} <- stdin, do: path

    Port.open({:spawn_executable, "/bin/sh"}, [
      :binary,
      :exit_status,
      :eof,
      {:line, max},
      {:args,
       [
         "-c",
         wrapper(stdin),
         "forge-job",
         if(is_binary(prompt), do: prompt, else: ""),
         stderr
       ] ++ assignments(launch) ++ [executable | args]},
      {:cd, launch.cwd}
      | ForgeWorker.Config.port_env()
    ])
  end

  defp assignments(launch), do: Enum.map(launch.env, fn {k, v} -> "#{k}=#{v}" end)

  @impl ForgeWorker.Job.Proc
  def signal(port, name), do: Exec.signal(port, name)

  # Writing to a port that is closed raises rather than returning an error, and a
  # conversation whose machine was lost can reach here — so the failure
  # is turned into a value the caller can report instead of one that takes the runner with it.
  @impl ForgeWorker.Job.Proc
  def write(port, iodata) do
    Port.command(port, iodata)
    :ok
  rescue
    ArgumentError -> {:error, :closed}
  end

  @impl ForgeWorker.Job.Proc
  def close_input(port), do: write(port, [@close_sentinel, "\n"])

  # The shell reads the prompt into stdin, sends stderr to its file, and `exec`s `env -i`
  # with only the assignments we pass as arguments: none of them a secret, which the process
  # loads itself (`ForgeWorker.Job.Exec.load_secrets/3`). `exec` keeps the wrapper the process group leader we signal.
  #
  # **In streaming mode the prompt redirect is omitted, and that is the whole point.** `<"$prompt"`
  # replaces the port's stdin pipe with a regular file already at EOF, so a harness started that
  # way can never be written to — the pipe Erlang holds is discarded before the process starts.
  # A conversation keeps the pipe and gets its first message through `Port.command/2` like every
  # message after it, which also means there is one path for the first turn and the rest.
  defp wrapper({:file, _path}) do
    ~s(prompt="$1"; stderr="$2"; shift 2; exec /usr/bin/env -i "$@" <"$prompt" 2>"$stderr")
  end

  # Ending a conversation is stdin reaching EOF — the harness exits cleanly on it and a turn in
  # flight is allowed to finish, which signalling would cut short. BEAM cannot do that itself:
  # `:erlang` offers `port_close/1` and no half-close, so closing stdin would close stdout with
  # it and lose the last turn's output. The relay supplies the EOF instead — it forwards every
  # line and exits on the sentinel, which the child sees as the pipe closing.
  #
  # **The relay is the shell's own `read` loop, and that is not a style choice.** It was
  # `awk '{print; fflush()}'`, which is correct only where `awk` is gawk: `fflush` unbuffers
  # awk's *output*, and mawk — Debian's and Ubuntu's default — buffers its *input*, holding the
  # first message until 4 KiB arrive or the pipe closes. A conversation then answers nothing and
  # the machine looks hung. `read` is required to consume no more than one line from a pipe, so
  # a shell loop cannot have that bug on any POSIX shell; it also spares the slice a process.
  #
  # **And when the harness side exits, the relay goes with it.** It did not: the shell waits for
  # every member of a pipeline, and the relay was blocked in `read` on the port's stdin for a line
  # that was never coming — so a harness that exited before it started (`systemd-run` giving up on
  # PID 1, say) was a run that never reported an exit, until the start timeout stopped it thirty
  # minutes later (`docs/design/claude-code-events.md` § A harness that never starts). Now the
  # harness side, once its process has exited, signals the port's process group with `USR1`: the
  # relay has the default action and dies; the wrapper ignores it and carries on, and exits with
  # the harness's status, which is the pipeline's; the harness side ignores it by then.
  #
  # **The relay says it is listening before it can be signalled.** The wrapper trapped `USR1` at
  # first and left the relay, a forked subshell, to drop the trap — and a signal that arrived
  # between the fork and the reset was caught there and lost, leaving the relay in `read`: 2 runs
  # in 3,000 under dash, 3 under bash, with a harness that exits at once. So the wrapper ignores
  # it; the relay restores the default and then writes an empty line; and the harness side reads
  # that line before anything else, so it cannot signal a relay that is not ready, and restores the
  # default for the harness it runs, which gets the signal dispositions it always had. Not `PIPE`,
  # which would read better: the BEAM ignores it, an ignored signal stays ignored across `exec`,
  # and a shell may not trap one it started ignoring — so nothing here could die of it, which is
  # also why the relay never died writing into the pipe the harness had left. The pipeline's own
  # stderr is `/dev/null`, because dash reports a member killed by a signal there, and it is the
  # worker's journal; the harness's goes to its file as before. Dropping that redirect is an
  # equivalent mutant as far as any test can see: what it removes is a line the BEAM's own stderr
  # would have carried, which nothing here reads. POSIX `sh`, and the wrapper is still
  # the process-group leader `Exec.signal/2` signals — there is simply no `exec` on the harness side
  # any more, because something has to happen after it. Whatever else is still in the group goes
  # too: on the image nothing is, the job being in its unit, and on a development machine it is
  # what the harness left behind, which a unit would have ended.
  defp wrapper(:pipe) do
    relay =
      ~s({ trap - USR1; echo; while IFS= read -r line; do ) <>
        ~s([ "$line" = "#{@close_sentinel}" ] && exit 0; ) <>
        ~s(printf '%s\\n' "$line"; done; })

    harness =
      ~s({ read -r _; trap - USR1; ) <>
        ~s(/usr/bin/env -i "$@" 2>"$stderr"; status=$?; ) <>
        ~s(trap '' USR1; kill -s USR1 0; exit "$status"; })

    ~s(stderr="$2"; shift 2; trap '' USR1; { ) <> relay <> " | " <> harness <> ~s(; } 2>/dev/null)
  end
end
