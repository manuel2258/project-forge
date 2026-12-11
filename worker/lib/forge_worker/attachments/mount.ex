defmodule ForgeWorker.Attachments.Mount do
  @moduledoc """
  How the attached files' folder is shown to a job on this machine (`docs/design/attachments.md`
  § The folder). A behaviour, as `ForgeWorker.Slice` is, and chosen the same way:
  `FORGE_ATTACHMENTS=bind` on the image, nothing elsewhere.

  - `Bind` is a read-only bind mount of a directory of the worker's own.
  - `Copy` is a machine that cannot bind: a plain copy, made again by `refresh/2`.
  """

  @doc """
  Shows `source`, a directory of the worker's own, at `dir` **read-only** (`docs/design/attachments.md`
  § The folder): the files people attached. A bind mount where the machine can make one; a plain
  copy where it cannot, which `refresh/2` brings up to date after the worker has changed `source`.
  """
  @callback bind_ro(source :: Path.t(), dir :: Path.t()) :: :ok | {:error, term()}

  @doc """
  Makes `dir` show what `source` holds now. A bind mount does while it is mounted, and has nothing
  to do; a copy is made again.
  """
  @callback refresh(source :: Path.t(), dir :: Path.t()) :: :ok | {:error, term()}

  @doc """
  Whether `dir` shows what `source` holds — the question to ask before a message says a file is
  there. **Asked of the mount table, not of `dir`**, which the job owns: for a bind, that `dir` is
  a mountpoint now (a mount that was released leaves an empty directory that looks like any other);
  for a copy, that it holds the names `source` does.
  """
  @callback shows?(source :: Path.t(), dir :: Path.t()) :: boolean()

  @doc "Removes the mount at `dir`; a `dir` that is not mounted is not an error."
  @callback unmount(dir :: Path.t()) :: :ok | {:error, term()}

  @doc """
  Where the program `name` is, looked for on the `PATH` the worker was given
  (`ForgeWorker.Config.system_env/1`: a test gives it a `PATH` of its own without writing the VM's).
  A name that is not found is returned as it is, for `System.cmd/3` to fail on as it always did.
  """
  @spec executable(String.t()) :: String.t()
  def executable(name) do
    with path when is_binary(path) <- ForgeWorker.Config.system_env("PATH"),
         found when is_list(found) <-
           :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      List.to_string(found)
    else
      _ -> name
    end
  end

  @doc """
  The module the attached files' folder is made by (`:attachments_mount`, set from
  `FORGE_ATTACHMENTS=bind` on the image): `Copy` unless the machine says otherwise.
  """
  @spec impl() :: module()
  def impl, do: ForgeWorker.Config.get_env(:attachments_mount, ForgeWorker.Attachments.Mount.Copy)

  @doc "Every mountpoint in `/proc/self/mountinfo` text, whatever it is a mount of."
  @spec mountpoints(String.t()) :: [Path.t()]
  def mountpoints(mountinfo) do
    mountinfo
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      with [before, _after_dash] <- String.split(line, " - ", parts: 2),
           [_id, _parent, _dev, _root, mountpoint | _] <- String.split(before, " ") do
        [unescape(mountpoint)]
      else
        _other -> []
      end
    end)
  end

  @doc "The mounts of a 9p filesystem in `/proc/self/mountinfo` text, as the paths they are at."
  @spec nine_p(String.t()) :: [Path.t()]
  def nine_p(mountinfo) do
    mountinfo
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      # `id parent major:minor root mountpoint options [optional fields] - fstype source options`
      with [before, after_dash] <- String.split(line, " - ", parts: 2),
           [fstype | _] <- String.split(after_dash, " "),
           "9p" <- fstype,
           [_id, _parent, _dev, _root, mountpoint | _] <- String.split(before, " ") do
        [unescape(mountpoint)]
      else
        _other -> []
      end
    end)
  end

  # mountinfo writes a space, tab, newline or backslash in a path as a three-digit octal escape.
  defp unescape(path) do
    Regex.replace(~r/\\([0-7]{3})/, path, fn _all, octal ->
      <<String.to_integer(octal, 8)>>
    end)
  end

  @doc """
  Whether `dir` is a mountpoint now, by the machine's own `/proc/self/mountinfo`; false where that
  cannot be read.
  """
  @spec mounted?(Path.t()) :: boolean()
  def mounted?(dir) do
    case read_mountinfo() do
      nil -> false
      text -> dir in mountpoints(text)
    end
  end

  @doc """
  Detaches the mount at `dir` (lazy, so that a process still inside the folder does not make a
  job's end wait: the mount leaves the tree at once and goes when the last of them leaves). A
  `dir` that is not mounted is not an error.
  """
  @spec detach(Path.t()) :: :ok | {:error, term()}
  def detach(dir) do
    if mounted?(dir) do
      case System.cmd(executable("umount"), ["-l", dir], stderr_to_stdout: true) do
        {_out, 0} -> :ok
        {out, code} -> {:error, {:umount, code, String.trim(out)}}
      end
    else
      :ok
    end
  end

  @doc """
  Unmounts every 9p mount under `root`, from `/proc/self/mountinfo` text (read from the machine
  when none is given), and counts the ones that went.

  **For one release, and then this goes.** Until the release before this one a job's folder of the
  project's archive was a 9p mount under the jobs root. A machine updated in place can still hold
  one that a worker killed by the update left behind, and `ForgeWorker.Job.Dir.sweep/2`'s `rm_rf`
  of that job directory would walk it: a request for every file, and an error on each. The worker's
  start calls this before anything sweeps. Nothing mounts 9p any more.
  """
  @spec unmount_nine_p(Path.t(), String.t() | nil) :: non_neg_integer()
  def unmount_nine_p(root, mountinfo \\ nil) do
    case mountinfo || read_mountinfo() do
      nil ->
        0

      text ->
        prefix = Path.expand(root) <> "/"

        text
        |> nine_p()
        |> Enum.filter(&String.starts_with?(&1, prefix))
        |> Enum.count(fn mountpoint ->
          match?(
            {_out, 0},
            System.cmd(executable("umount"), ["-l", mountpoint], stderr_to_stdout: true)
          )
        end)
    end
  end

  @doc "The machine's `/proc/self/mountinfo`, or nil where it cannot be read."
  @spec read_mountinfo() :: String.t() | nil
  def read_mountinfo do
    case File.read("/proc/self/mountinfo") do
      {:ok, text} -> text
      {:error, _reason} -> nil
    end
  end

  defmodule Bind do
    @moduledoc false
    @behaviour ForgeWorker.Attachments.Mount

    alias ForgeWorker.Attachments.Mount

    # A bind mount, and then the same one read-only: the first `mount` ignores `ro`, so the options
    # are applied by a remount of it. `nosuid`, `nodev` and `noexec` are the mount's own refusal to
    # run from it.
    @impl true
    def bind_ro(source, dir) do
      with :ok <- run("mount", ["--bind", source, dir]),
           :ok <- run("mount", ["-o", "remount,bind,ro,nosuid,nodev,noexec", dir]) do
        :ok
      else
        {:error, reason} ->
          unmount(dir)
          {:error, reason}
      end
    end

    @impl true
    def refresh(_source, _dir), do: :ok

    @impl true
    def shows?(_source, dir), do: Mount.mounted?(dir)

    @impl true
    def unmount(dir), do: Mount.detach(dir)

    defp run(command, args) do
      case System.cmd(Mount.executable(command), args, stderr_to_stdout: true) do
        {_out, 0} -> :ok
        {out, code} -> {:error, {:mount, code, String.trim(out)}}
      end
    end
  end

  defmodule Copy do
    @moduledoc false
    @behaviour ForgeWorker.Attachments.Mount

    @impl true
    def unmount(_dir), do: :ok

    # The fallback for a machine that cannot bind: a copy, made again by `refresh/2`. Nothing stops
    # the job writing to it, which is why it is the fallback and not the image's setting.
    @impl true
    def bind_ro(source, dir) do
      File.mkdir_p!(dir)
      copy(source, dir)
    end

    @impl true
    def refresh(source, dir) do
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      copy(source, dir)
    end

    defp copy(source, dir) do
      case File.cp_r(source, dir) do
        {:ok, _files} -> :ok
        {:error, reason, _file} -> {:error, {:copy, reason}}
      end
    end

    @impl true
    def shows?(source, dir) do
      with {:ok, wanted} <- File.ls(source),
           {:ok, shown} <- File.ls(dir) do
        # The sort is an equivalent mutant at the sizes a test can name: `File.ls/1` lists both
        # directories in one order on one filesystem. It is for a copy made on another.
        Enum.sort(wanted) == Enum.sort(shown)
      else
        _error -> false
      end
    end
  end
end
