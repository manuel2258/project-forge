defmodule ForgeWorker.Host do
  @moduledoc """
  What operating system this worker runs on, and what only a Windows machine needs to know about
  itself (`docs/design/worker-windows.md`).

  **The one question everything Windows-specific asks.** `os/0` is `:windows` on a Windows machine
  and `:linux` on every other, and the worker's seams choose from it (`ForgeWorker.Config` for the
  defaults, `ForgeWorker.Job.Proc.impl/0`, `ForgeWorker.Volume.impl/0`). A release reads
  `:os.type/0` and nothing else; a test sets `:host_os` for its own processes through the overlay
  (`ForgeTest.Config`), which is how the rules of the Windows worker are held on Linux.

  **A Linux worker never takes a Windows branch**, whichever machine runs it: every Windows rule
  in this application is guarded by this function or is a pure function the Linux path does not
  call.
  """

  alias ForgeWorker.Config

  @doc "`:windows` on a Windows machine, `:linux` anywhere else."
  @spec os() :: :linux | :windows
  def os, do: Config.get_env(:host_os, os_from_type(:os.type()))

  @doc "Whether this machine is a Windows one."
  @spec windows?() :: boolean()
  def windows?, do: os() == :windows

  @doc """
  Raises when a program would be started with an empty argument.

  **Windows drops it.** Erlang's `open_port` and `System.cmd` leave an `""` out of the command
  line of a program they start there, and quoting it by hand stores a literal `\"\"`, so `git config
  credential.helper ""` reached git as `git config credential.helper` and was refused. Linux keeps
  it, which is why nothing failed on the CI the worker is tested on. The places that build the
  arguments of a program from anything that could be empty — `ForgeWorker.Checkout.Git`'s one
  runner and `ForgeWorker.Job.Proc.Windows.port_spec/2` — pass them here, on every host, so that a
  change that adds one fails the suite and not a first real PC (the other programs the worker
  starts on Windows take fixed flags, pids and paths). The two ways round it are an argument that is one non-empty piece
  (`-c key=`) and a file written instead (`ForgeWorker.Checkout.Git`'s empty settings).
  """
  @spec no_empty_args!(String.t(), [String.t()]) :: :ok
  def no_empty_args!(executable, args) do
    if Enum.any?(args, &(&1 == "")) do
      raise ArgumentError,
            "an empty argument to #{executable} is dropped on Windows: #{inspect(args)} " <>
              "(docs/design/worker-windows.md § What Windows does to an argument)"
    end

    :ok
  end

  @doc "`os/0` as the join says it."
  @spec os_name() :: String.t()
  def os_name, do: Atom.to_string(os())

  @doc """
  The operating system `:os.type/0` names: `:windows` for `{:win32, _}`, `:linux` for everything
  else, which is what the platform's own "silence is Linux" rule says of a machine that reports
  nothing.
  """
  @spec os_from_type({atom(), atom()}) :: :linux | :windows
  def os_from_type({:win32, _name}), do: :windows
  def os_from_type(_type), do: :linux

  @doc """
  The release's root: the folder holding `BUILD`, `forge-job.exe`, `erts-*`, `lib` and `releases`
  (`:code.root_dir/0` in a release).
  """
  @spec release_root() :: String.t()
  def release_root, do: Config.get_env(:release_root, to_string(:code.root_dir()))

  @doc """
  The Windows helper the worker starts programs, limits cores and reads figures with
  (`worker/native/forge_job.c`): `FORGE_JOB_EXE`, else `forge-job.exe` in the release's root.
  """
  @spec job_exe() :: String.t()
  def job_exe do
    case Config.system_env("FORGE_JOB_EXE") do
      path when path in [nil, ""] -> Path.join(release_root(), "forge-job.exe")
      path -> path
    end
  end

  @doc """
  A path in the form a Windows program is given: backslashes, a drive letter spelt as it is. On
  Linux the path unchanged.

  Erlang and Git for Windows' tools take `C:/forge/work`; `cmd.exe`, PowerShell and the helper are
  safer with backslashes (`C:\\forge\\work`), so every path that becomes an argument or a variable goes
  through here. It is `String.replace/3` and not `:filename.nativename/1`, which on a Linux VM
  changes nothing and so could not be held by a test that sets the host to Windows.
  """
  @spec native_path(String.t()) :: String.t()
  def native_path(path) do
    if windows?(), do: String.replace(path, "/", "\\"), else: path
  end
end
