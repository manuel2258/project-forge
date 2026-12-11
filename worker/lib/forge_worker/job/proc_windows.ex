defmodule ForgeWorker.Job.Proc.Windows do
  @moduledoc """
  The process of a job on a Windows machine (`ForgeWorker.Job.Proc`), started through
  `forge-job.exe` (`worker/native/forge_job.c`, `docs/design/worker-windows.md` § The process tree).

  **The helper is the process group.** Linux gets one from `exec`: the wrapper shell leads a group
  that `kill -- -PID` reaches. Windows has none that a signal reaches, so every job's program is
  started by `forge-job.exe run`, which puts it in a Job Object with *kill on close*: ending the
  helper — by `taskkill /F`, by its own exit, or by the worker dying, which it watches through
  `--parent` — ends every program the job started, build servers and the application under test
  included. Programs that Windows starts *outside* the job (COM-activated servers such as Word
  through automation, services) are not in it and are not closed
  (`docs/design/worker-windows.md`).

  **The environment is the user's own, with changes.** A job on Windows runs in the logged-in
  user's real profile (`TEMP`, `APPDATA`, the NuGet cache, the registry), so the port's `:env`
  holds only what differs: the job's variables, the project secrets (here and never in a file or
  an argument), and the worker's own — `FORGE_*` and the release's `RELEASE_*`, `ERL_*`, `BINDIR`,
  `ROOTDIR`, `EMU`, `PROGNAME` — **unset**, so a job cannot read the worker's token from its
  environment block (it can still read `worker.env`, which is the user's file: `worker-windows.md`
  § What a job here can reach).

  `port_spec/2` is the pure half and what the unit tests hold: it turns a launch into the
  executable, the arguments and the options of the port. `start/1` only opens it.

  What a launch asks for beyond `ForgeWorker.Job.Proc`'s: `:secret_env` (`[{name, value}]`, the
  secrets), `:cores` (the limit, from `ForgeWorker.Config.cores/0`, when the owner set one), and
  `false` as a variable's value in `:env`, which unsets it (a credential kind that must not be
  inherited).
  """

  @behaviour ForgeWorker.Job.Proc

  alias ForgeWorker.{Config, Host}
  alias ForgeWorker.Job.Proc

  # The names the release itself sets for the worker's process, which a job's must not inherit.
  @release_names ~w(BINDIR ROOTDIR EMU PROGNAME ERL_AFLAGS ERL_ZFLAGS ERL_FLAGS)
  @release_prefixes ["FORGE_", "RELEASE_", "ERL_"]

  @doc "What a port is opened with: `{executable, args, port_options}`. Pure."
  @spec port_spec(Proc.launch(), [String.t()]) :: {String.t(), [String.t()], list()}
  def port_spec(launch, worker_env_names) do
    args =
      ["run"] ++
        cores_args(launch[:cores]) ++
        io_args(launch) ++
        ["--parent", System.pid(), "--", Host.native_path(launch.executable)] ++ launch.args

    # A program's arguments that came from a person are refused before here (`Script.launcher/5`);
    # one that reaches this point is the worker's own mistake, which is not left to be dropped.
    Host.no_empty_args!(Host.job_exe(), args)

    base = [:binary, :exit_status, :hide, {:args, args}, {:cd, native(launch.cwd)}]

    opts =
      case launch[:output] do
        {:lines, max, _stderr} -> base ++ [:eof, {:line, max}]
        _log -> base
      end

    {Host.job_exe(), args, opts ++ [{:env, env(launch, worker_env_names)}]}
  end

  defp native(path), do: path |> Host.native_path() |> String.to_charlist()

  defp cores_args(nil), do: []
  defp cores_args(n) when is_integer(n) and n > 0, do: ["--cores", Integer.to_string(n)]

  # A command's output is one file for both streams and its stdin is nothing; a harness run keeps
  # stdout as the port's lines, stderr in its file, and is given its prompt as a file or, for a
  # conversation, a pipe the helper relays to it.
  defp io_args(%{output: {:lines, _max, stderr}} = launch) do
    ["--stderr", Host.native_path(stderr)] ++
      case Map.get(launch, :stdin, :pipe) do
        {:file, path} -> ["--stdin", Host.native_path(path)]
        :pipe -> ["--relay"]
      end
  end

  defp io_args(launch), do: ["--stdout", Host.native_path(launch.log)]

  # Unset first, then what the job sets, each name once. Windows names are not case sensitive, so
  # a name that differs only in case is the same one.
  defp env(launch, worker_env_names) do
    unset = for name <- worker_env_names, worker_name?(name), do: {name, false}
    set = launch.env ++ Enum.map(launch[:secret_env] || [], fn {k, v} -> {k, v} end)

    (unset ++ set)
    |> Enum.reduce(%{}, fn {name, value}, acc ->
      Map.put(acc, String.upcase(name), {name, value})
    end)
    |> Map.values()
    |> Enum.map(fn
      {name, false} -> {String.to_charlist(name), false}
      {name, value} -> {String.to_charlist(name), String.to_charlist(value)}
    end)
    |> Enum.sort()
  end

  @doc "Whether `name` is one of the worker's own variables, which a job does not inherit."
  @spec worker_name?(String.t()) :: boolean()
  def worker_name?(name) do
    upper = String.upcase(name)
    upper in @release_names or String.starts_with?(upper, @release_prefixes)
  end

  @impl ForgeWorker.Job.Proc
  def start(launch) do
    launch = Map.put_new(launch, :cores, cores_limit())
    {exe, _args, opts} = port_spec(launch, Map.keys(System.get_env()))

    Port.open({:spawn_executable, String.to_charlist(Host.native_path(exe))}, opts)
  end

  # The owner's limit, only when they set one: without it the helper pins nothing.
  defp cores_limit do
    case Config.core_limit() do
      {:ok, n} -> n
      _unset_or_unusable -> nil
    end
  end

  # Ending the helper closes its Job Object, and the tree with it. `TERM` and `KILL` are the same
  # here: Windows has no signal a console program is given to end itself, and an agent that is
  # cancelled is stopped, which is what a cancel means.
  @impl ForgeWorker.Job.Proc
  def signal(port, _name) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("taskkill", ["/F", "/PID", Integer.to_string(os_pid)], stderr_to_stdout: true)

      nil ->
        :ok
    end
  end

  # The same two operations as the Linux port's: a write to the port's stdin, and the sentinel line
  # that tells the relay (`forge-job.exe run --relay`) to end the child's stdin. The relay's filter
  # (`worker/native/relay_filter.h`) drops that line and closes the child's input; the suite holds the
  # filter on its own in `relay_filter_e2e_test.exs`, and the stand-in script in
  # `windows_helper_e2e_test.exs` only echoes the line, so nothing here has seen the real relay do it.
  @impl ForgeWorker.Job.Proc
  def write(port, iodata), do: Proc.Port.write(port, iodata)

  @impl ForgeWorker.Job.Proc
  def close_input(port), do: Proc.Port.close_input(port)
end
