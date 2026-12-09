defmodule ForgeWorker.Job.Proc.Memory do
  @moduledoc """
  A `ForgeWorker.Job.Proc` that starts no program: it runs, as an Elixir process, the steps of a
  script of `ForgeWorker.Programs`, which is the fake of the process seam, with the contract
  `ForgeWorker.Job.ProcContract` that `Proc.Port` is held to as well (`docs/design/testing.md` §
  Seams).

  The stand-in has what the program would have: the plain environment of the launch and the secrets
  file read as `ForgeWorker.Job.Exec.write_secrets/2` writes it (a value with a quote, a newline, a
  `$` or a backslash arrives as it was), the working directory, and the log, appended to. It
  sends the starter `{handle, {:exit_status, status}}`.

  **It raises `Unsupported`** for what it cannot be faithful to, so that such a test stays end to
  end and says why: a `nix develop` environment, a start marker, a slice whose wrap is anything but
  the identity (`Slice.Systemd`), a script that is not one of `ForgeWorker.Programs`.

  **A harness run** (`output: {:lines, max, stderr}`, `stdin: {:file, prompt} | :pipe`) is held to the
  same shape: stdout as `{handle, {:data, {:eol | :noeol, line}}}` in order, `{handle, :eof}` and
  `{handle, {:exit_status, n}}` (this one sends the end of the output first, which a port may do the
  other way about); stderr in its file; a pipe written to by `write/2` and ended by
  `close_input/1`. The program is then a stand-in that names its Elixir twin in a
  `# forge-stand-in: <id>` line (`ForgeWorker.StandIn`).

  `install/0` puts it in force for the calling test only (`ForgeTest.Config`).
  """

  @behaviour ForgeWorker.Job.Proc

  alias ForgeWorker.{Programs, StandIn}

  defmodule Unsupported do
    defexception [:why]
    def message(%{why: why}), do: "the in-memory process cannot stand in for #{why}"
  end

  @doc "Makes this the process seam in force for the calling test."
  @spec install() :: :ok
  def install, do: ForgeTest.Config.put(:forge_worker, :proc, __MODULE__)

  @impl ForgeWorker.Job.Proc
  def start(launch) do
    check!(launch)

    # Read here, in the caller, so that a file in another format is the starter's error and not a
    # program that died.
    env = Map.new(launch.env) |> Map.merge(secrets(launch[:secrets_file]))
    {launch, env} = unwrap(launch, env)
    text = File.read!(launch.executable)

    program =
      case StandIn.module(text) do
        :none ->
          case Programs.steps(text) do
            {:ok, steps} -> {:steps, steps}
            :error -> raise Unsupported, why: "a script that is not a `ForgeWorker.Programs` one"
          end

        {:ok, module} ->
          case module.unsupported(env, launch.args) do
            nil -> {:stand_in, module}
            why -> raise Unsupported, why: why
          end
      end

    owner = self()

    # Linked, so that a stand-in that crashes (a bug in it, or an `Unsupported` raised from inside)
    # takes the test's own process with it and says why, and does not read as a program that died.
    input = stdin(launch)
    spawn_link(fn -> supervise(owner, launch, program, env, input) end)
  end

  @impl ForgeWorker.Job.Proc
  def write(handle, data) do
    if Process.alive?(handle) do
      send(handle, {:stdin, IO.iodata_to_binary(data)})
      :ok
    else
      {:error, :closed}
    end
  end

  @impl ForgeWorker.Job.Proc
  def close_input(handle) do
    if Process.alive?(handle) do
      send(handle, :stdin_eof)
      :ok
    else
      {:error, :closed}
    end
  end

  @impl ForgeWorker.Job.Proc
  def signal(handle, name) do
    send(handle, {:signal, name})
    :ok
  end

  @doc """
  The signals the process has been sent so far, in order, while it is still running: how a test
  sees *which* signal a caller chose, which the status alone does not say (a program that ignores
  TERM shows what was sent to it by not ending).

  The ask goes through the program's own process, behind every signal the handle forwarded to it
  (one sender's messages arrive in order), so a program that ended on a signal cannot answer: the
  handle ends with it and this raises. How soon the program ends is then not what decides it.
  """
  @spec signals(pid()) :: [String.t()]
  def signals(handle) do
    tag = make_ref()
    monitor = Process.monitor(handle)
    send(handle, {:seen, self(), tag})

    receive do
      {^tag, seen} ->
        Process.demonitor(monitor, [:flush])
        seen

      {:DOWN, ^monitor, :process, ^handle, _} ->
        raise "the process ended before it was asked what it was sent"
    after
      5_000 -> raise "the process did not say what it was sent"
    end
  end

  # Codex is started by a shell that delivers the login (`ForgeWorker.Harness.Codex.shell_prefix/0`):
  # `$HOME/.codex` made under `umask 077`, the login written there as `auth.json` when it was given (removed when it was not),
  # unset, and the program `exec`ed with `CODEX_HOME` set. Done here, in Elixir, as that prefix does it
  # and the same for no other shell: any other `sh -c` is a program with no stand-in.
  defp unwrap(
         %{executable: "/bin/sh", args: ["-c", script, "forge-codex", exe | rest]} = launch,
         env
       ) do
    if script == ForgeWorker.Harness.Codex.shell_prefix() do
      home = Path.join(Map.fetch!(env, "HOME"), ".codex")
      File.mkdir_p!(home)
      File.chmod!(home, 0o700)

      case env do
        %{"FORGE_CODEX_AUTH" => auth} when auth != "" ->
          path = Path.join(home, "auth.json")
          File.write!(path, auth)
          File.chmod!(path, 0o600)

        # The prefix's `else rm -f`: no login given, none left from an earlier process.
        _none ->
          File.rm(Path.join(home, "auth.json"))
      end

      {%{launch | executable: exe, args: rest},
       env |> Map.delete("FORGE_CODEX_AUTH") |> Map.put("CODEX_HOME", home)}
    else
      {launch, env}
    end
  end

  defp unwrap(launch, env), do: {launch, env}

  defp check!(launch) do
    if launch[:nix_env], do: raise(Unsupported, why: "`nix develop`")
    if launch[:marker], do: raise(Unsupported, why: "the start marker")

    case launch[:slice] do
      nil ->
        :ok

      slice ->
        # A slice that cannot even answer for a probe is not the identity either.
        wrapped =
          try do
            slice.wrap("probe", ["arg"], launch[:slice_context])
          rescue
            _ -> :unanswered
          end

        if wrapped != {"probe", ["arg"]},
          do: raise(Unsupported, why: "a slice that wraps the program")
    end
  end

  # The handle: what the starter holds, signals, and hears the status from. The program itself runs
  # in a process of its own, so that a KILL can end it and still be reported.
  defp supervise(owner, launch, program, env, stdin) do
    me = self()
    {child, ref} = spawn_monitor(fn -> run(me, launch, program, env, stdin) end)
    status = await(owner, child, ref)

    # The end of the output is sent before the status: one of the two orders a port may give them (a
    # pipe closes as the process ends or after it), and the runner waits for both.
    if match?({:lines, _, _}, launch[:output]), do: send(owner, {me, :eof})
    send(owner, {me, {:exit_status, status}})
  end

  defp await(owner, child, ref, seen \\ []) do
    me = self()

    receive do
      {:DOWN, ^ref, :process, ^child, {:status, status}} ->
        status

      {:DOWN, ^ref, :process, ^child, :killed} ->
        137

      {:DOWN, ^ref, :process, ^child, crashed} ->
        exit(crashed)

      # What the program wrote, passed on in the order it wrote it: both are sent by the program, so
      # they reach this process in that order, and before the `:DOWN` that says it has ended.
      {:out, message} ->
        send(owner, {me, message})
        await(owner, child, ref, seen)

      {:stdin, _data} = message ->
        send(child, message)
        await(owner, child, ref, seen)

      :stdin_eof ->
        send(child, :stdin_eof)
        await(owner, child, ref, seen)

      {:seen, from, tag} ->
        ask(child, ref, from, tag, seen)
        await(owner, child, ref, seen)

      {:signal, "KILL"} ->
        Process.exit(child, :kill)
        await(owner, child, ref, ["KILL" | seen])

      {:signal, name} ->
        send(child, {:signal, name})
        await(owner, child, ref, [name | seen])
    end
  end

  # Asks the program's process, which answers from where it waits. If it ended instead, its `:DOWN`
  # is passed on to `await/3` and nobody is answered: the asker sees the handle end.
  defp ask(child, ref, from, tag, seen) do
    probe = make_ref()
    send(child, {:ping, self(), probe})

    receive do
      {^probe, :pong} ->
        send(from, {tag, Enum.reverse(seen)})

      {:DOWN, ^ref, :process, ^child, _} = down ->
        send(self(), down)
    end
  end

  # The program, in a process of its own with the verbs of `ForgeWorker.StandIn`. However it ends, the
  # unterminated end of its output is delivered first, as a pipe delivers it when it closes.
  defp run(sup, launch, program, env, {input, eof}) do
    StandIn.start(%{
      stdin: input,
      stdin_eof: eof,
      sup: sup,
      env: env,
      args: launch.args,
      cwd: launch.cwd,
      output: output(launch),
      stderr: stderr(launch)
    })

    try do
      case program do
        {:steps, steps} -> Enum.each(steps, &step(&1, launch, env))
        {:stand_in, module} -> module.run()
      end

      exit({:status, 0})
    after
      StandIn.flush()
    end
  end

  # What the program has to read: the prompt file's text, ended (`< prompt`); nothing yet, a pipe the
  # runner writes to and closes (a harness run's default); or, for a command, nothing, ended
  # (`</dev/null`, its `:stdin` not read). Read here, in the caller, as the file is the starter's.
  # Any other `:stdin` of a harness run is a `CaseClauseError`, as `Proc.Port` has none for it.
  defp stdin(%{output: {:lines, _max, _stderr}} = launch) do
    case Map.get(launch, :stdin, :pipe) do
      {:file, path} -> {File.read!(path), true}
      :pipe -> {"", false}
    end
  end

  defp stdin(_command), do: {"", true}

  defp output(%{output: {:lines, max, _stderr}}), do: {:lines, max}
  defp output(launch), do: {:log, launch.log}

  # Where stderr goes: a file of its own for a harness run, the log a command's both streams share.
  defp stderr(%{output: {:lines, _max, path}}), do: path
  defp stderr(launch), do: launch.log

  defp step({:echo, text}, _launch, env), do: StandIn.emit(Programs.expand(text, env))
  defp step({:echo_n, text}, _launch, env), do: StandIn.out(Programs.expand(text, env))
  defp step({:stderr, text}, _launch, env), do: StandIn.err(Programs.expand(text, env) <> "\n")

  defp step(:echo_args, launch, _env),
    do: StandIn.out(Enum.map_join(launch.args, "", &(&1 <> "\n")))

  defp step(:cat_stdin, _launch, _env), do: StandIn.out(StandIn.read_all())

  defp step({:write, path, text}, launch, env), do: put(launch, env, path, text)

  defp step({:write_env, path, name}, launch, env),
    do: put(launch, env, path, Map.get(env, name, ""))

  defp step({:exit, status}, _launch, _env), do: StandIn.exit_with(status)

  defp step(:wait, _launch, _env), do: StandIn.hold()

  defp step(:wait_ignoring_term, _launch, _env) do
    StandIn.ignore_term()
    StandIn.hold()
  end

  defp put(launch, env, path, text) do
    path = path |> Programs.expand(env) |> Path.expand(launch.cwd)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  # The inverse of `Exec.write_secrets/2`: `NAME='value'` lines, a quote inside a value written as
  # `'\\''`. Anything else is refused: a stand-in that read a looser format would hide a change to it.
  defp secrets(nil), do: %{}

  defp secrets(path) do
    path |> File.read!() |> parse_secrets(%{})
  end

  defp parse_secrets("", acc), do: acc

  defp parse_secrets(text, acc) do
    case Regex.run(~r/\A([A-Za-z_][A-Za-z0-9_]*)='((?:[^']|'\\'')*)'\n/s, text) do
      [whole, name, quoted] ->
        rest = binary_part(text, byte_size(whole), byte_size(text) - byte_size(whole))
        parse_secrets(rest, Map.put(acc, name, String.replace(quoted, "'\\''", "'")))

      nil ->
        raise Unsupported, why: "a secrets file in a format `Exec.write_secrets/2` does not write"
    end
  end
end
