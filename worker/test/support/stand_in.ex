defmodule ForgeWorker.StandIn do
  @moduledoc """
  What an Elixir stand-in for a program (`ForgeWorker.FakeClaude`, `ForgeWorker.FakeCodex`) is given,
  and the verbs it has: its arguments, environment and working directory, a line to stdout or text
  to stderr, a line from stdin, waiting to be signalled, and ending with a status. It runs in the
  process `ForgeWorker.Job.Proc.Memory` makes for the program, and **is the program as far as
  `ForgeWorker.Job.Runner` can tell**: the same messages arrive, in the same order, as a port
  would send them (`docs/design/testing.md` § Seams).

  A script that stands in for the real harness in the end-to-end tier names its Elixir twin in a
  `# forge-stand-in: <id>` line (`fake_claude.sh`: `claude`, `fake_codex.sh`: `codex`), and
  `Proc.Memory` runs the twin instead of the script. **Two models of one harness must not drift**:
  `ForgeWorker.HarnessStandInParityTest` runs every scenario both implement through the runner twice,
  on the real port with the script and on `Proc.Memory` with the twin, and compares what the runner
  made of each.

  A stand-in module implements `run/0`, which uses the verbs below, and may implement
  `unsupported/2`, which names what in this launch it cannot be faithful to (a `git` command, a
  process group, `/proc`): `Proc.Memory` then raises `Unsupported` at start, so that the test stays
  end to end and says why.
  """

  @doc "Runs the program; its end is its return, with status 0, or `exit_with/1`."
  @callback run() :: :ok

  @doc "What in this launch the stand-in cannot be faithful to, or nil."
  @callback unsupported(env :: %{String.t() => String.t()}, args :: [String.t()]) ::
              String.t() | nil

  @optional_callbacks unsupported: 2

  @marker ~r/^# forge-stand-in: (\S+)$/m

  @doc "The stand-in module a script's text names, or `:none` for a text that names none."
  @spec module(String.t()) :: {:ok, module()} | :none
  def module(text) do
    case Regex.run(@marker, text) do
      [_, "claude"] -> {:ok, ForgeWorker.FakeClaude}
      [_, "codex"] -> {:ok, ForgeWorker.FakeCodex}
      _ -> :none
    end
  end

  # -- what the process is given ------------------------------------------------------------

  @doc "The variable `name` as the program sees it, or `default`."
  @spec env(String.t(), String.t() | nil) :: String.t() | nil
  def env(name, default \\ nil), do: Map.get(state().env, name, default)

  @doc "The whole environment, as a map."
  @spec env_map() :: %{String.t() => String.t()}
  def env_map, do: state().env

  @doc "The arguments the program was started with."
  @spec args() :: [String.t()]
  def args, do: state().args

  @doc "The working directory."
  @spec cwd() :: String.t()
  def cwd, do: state().cwd

  @doc "Whether the program was started with `arg` among its arguments."
  @spec arg?(String.t()) :: boolean()
  def arg?(arg), do: arg in state().args

  # -- output -------------------------------------------------------------------------------

  @doc "A line on stdout."
  @spec emit(String.t()) :: :ok
  def emit(line), do: out(line <> "\n")

  @doc "Text on stdout, with no newline of its own."
  @spec out(iodata()) :: :ok
  def out(text), do: put_out(state(), IO.iodata_to_binary(text))

  @doc "Text on stderr."
  @spec err(iodata()) :: :ok
  def err(text) do
    %{stderr: path} = state()
    File.write!(path, text, [:append])
  end

  # Stdout as the starter hears it. As lines (a harness run) a complete line is `{:eol, line}`, a
  # line longer than the port's limit is `{:noeol, chunk}`s and then the rest as `{:eol, _}`, as a
  # port with `{:line, max}` sends; the unterminated end is held until the program ends. As a log
  # (a command), appended to the file both streams share.
  defp put_out(%{output: {:log, path}}, text), do: File.write!(path, text, [:append])

  defp put_out(%{output: {:lines, max}} = st, text) do
    {lines, rest} = split_lines(st.pending <> text)
    Enum.each(lines, &send_line(st, &1, max))
    update(%{st | pending: rest})
  end

  defp split_lines(text) do
    parts = String.split(text, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp send_line(st, line, max) when byte_size(line) > max do
    <<chunk::binary-size(max), rest::binary>> = line
    send(st.sup, {:out, {:data, {:noeol, chunk}}})
    send_line(st, rest, max)
  end

  defp send_line(st, line, _max), do: send(st.sup, {:out, {:data, {:eol, line}}})

  @doc false
  # The unterminated end of stdout, delivered when the pipe closes.
  @spec flush() :: :ok
  def flush do
    case state() do
      %{output: {:lines, _}, pending: ""} ->
        :ok

      %{output: {:lines, _}, pending: pending} = st ->
        send(st.sup, {:out, {:data, {:noeol, pending}}})
        update(%{st | pending: ""})

      _log ->
        :ok
    end
  end

  # -- input --------------------------------------------------------------------------------

  @doc """
  The next line of stdin without its newline, `:eof` when stdin has ended, `:timeout` when `timeout`
  milliseconds pass first. An unterminated last line is not a line, as `read` has it.
  """
  @spec read_line(timeout()) :: {:ok, String.t()} | :eof | :timeout
  def read_line(timeout \\ :infinity) do
    deadline = if timeout == :infinity, do: :infinity, else: now() + timeout
    next_line(deadline)
  end

  defp next_line(deadline) do
    st = state()

    case :binary.split(st.stdin, "\n") do
      [line, rest] ->
        update(%{st | stdin: rest})
        {:ok, line}

      [_unterminated] when st.stdin_eof ->
        :eof

      [_unterminated] ->
        case pump(deadline) do
          :timeout -> :timeout
          :ok -> next_line(deadline)
        end
    end
  end

  @doc "All of stdin, until it ends."
  @spec read_all() :: String.t()
  def read_all do
    st = state()

    if st.stdin_eof do
      update(%{st | stdin: ""})
      st.stdin
    else
      pump(:infinity)
      read_all()
    end
  end

  # -- time, signals, the end ---------------------------------------------------------------

  @doc "Waits for a signal: TERM ends the program with 143 unless it ignores it. Does not return."
  @spec hold() :: no_return()
  def hold do
    pump(:infinity)
    hold()
  end

  @doc "Waits `ms` milliseconds, answering signals as `hold/0` does."
  @spec sleep(non_neg_integer()) :: :ok
  def sleep(ms), do: sleep_until(now() + ms)

  defp sleep_until(deadline) do
    case pump(deadline) do
      :timeout -> :ok
      :ok -> sleep_until(deadline)
    end
  end

  @doc "From now on TERM does nothing; only KILL ends the program."
  @spec ignore_term() :: :ok
  def ignore_term, do: update(%{state() | ignore_term: true})

  @doc "Ends the program with `status`."
  @spec exit_with(non_neg_integer()) :: no_return()
  def exit_with(status), do: exit({:status, status})

  @doc false
  @spec unsupported!(String.t()) :: no_return()
  def unsupported!(why), do: raise(ForgeWorker.Job.Proc.Memory.Unsupported, why: why)

  # Takes one message the program is sent, or gives up at `deadline` (a monotonic millisecond).
  defp pump(deadline) do
    settle()
    wait = if deadline == :infinity, do: :infinity, else: max(deadline - now(), 0)

    receive do
      message ->
        handle(message)
        :ok
    after
      wait -> :timeout
    end
  end

  # A ping is answered when the program has nothing left to do but wait (`settle/0`), so that what
  # the program did with every message sent before it has been done by then.
  defp handle({:ping, from, probe}),
    do: update(%{state() | askers: [{from, probe} | state().askers]})

  defp handle({:signal, "TERM"}) do
    unless state().ignore_term, do: exit({:status, 143})
  end

  defp handle({:signal, _other}), do: :ok
  defp handle({:stdin, data}), do: update(%{state() | stdin: state().stdin <> data})
  defp handle(:stdin_eof), do: update(%{state() | stdin_eof: true})
  defp handle(_other), do: :ok

  # Answers the pings the program has been sent once there is no message left in its queue: it has
  # handled all that came before them and is about to wait for the next.
  defp settle do
    case state() do
      %{askers: []} -> :ok
      %{askers: askers} = st -> answer(askers, st)
    end
  end

  defp answer(askers, st) do
    if Process.info(self(), :message_queue_len) == {:message_queue_len, 0} do
      Enum.each(askers, fn {from, probe} -> send(from, {probe, :pong}) end)
      update(%{st | askers: []})
    end

    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)

  # -- the process's own state --------------------------------------------------------------

  @doc false
  @spec start(map()) :: :ok
  def start(st) do
    Process.put(
      __MODULE__,
      Map.merge(%{pending: "", stdin: "", stdin_eof: false, ignore_term: false, askers: []}, st)
    )

    :ok
  end

  defp state, do: Process.get(__MODULE__)
  defp update(st), do: Process.put(__MODULE__, st) && :ok
end
