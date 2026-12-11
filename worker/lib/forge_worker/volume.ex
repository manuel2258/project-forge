defmodule ForgeWorker.Volume do
  @moduledoc """
  Where a job's worktree and build directory come from. `docs/design/worker-tier.md` §
  Volumes and the seed settles the shape: a seed held once per project on the machine, and one
  copy-on-write snapshot of it per job, deleted when the job ends.

  Three implementations, and none is a mock:

    * `ForgeWorker.Volume.Btrfs` snapshots a subvolume, which is what the worker image runs and
      what makes a snapshot cost nothing until it is written to.
    * `ForgeWorker.Volume.Tree` copies the tree in Elixir — the file's time and mode kept and a
      link copied as a link, never followed — which is what a machine without `cp` (Windows) runs.
      The contract suite holds it to what `cp -a` keeps.
    * `ForgeWorker.Volume.Copy` copies the tree with `cp -a`. It is correct — a job gets its own
      worktree and its own build directory — just without the sharing, and it is what a machine
      with no btrfs can run, which is every development machine and every container.

  `measure/` makes the same substitution for the same reason
  (`docs/design/measurement-harness.md`), and stamping which one ran is part of the record
  there and here.
  """

  @doc "A fresh, empty volume at `path`. Its parent is created if it is not there."
  @callback create(Path.t()) :: :ok | {:error, term()}

  @doc "A copy-on-write copy of `source` at `dest`."
  @callback snapshot(Path.t(), Path.t()) :: :ok | {:error, term()}

  @doc "Removes a volume. A path that is not there is already gone."
  @callback delete(Path.t()) :: :ok | {:error, term()}

  @doc """
  The implementation in force. `Copy` unless something says otherwise; `Tree` on Windows, which
  has no `cp -a` to run.
  """
  @spec impl() :: module()
  def impl do
    ForgeWorker.Config.get_env(
      :volume,
      if(ForgeWorker.Host.windows?(), do: ForgeWorker.Volume.Tree, else: ForgeWorker.Volume.Copy)
    )
  end

  @doc "A fresh, empty volume at `path`, whatever is there now."
  @spec recreate(module(), Path.t()) :: :ok | {:error, term()}
  def recreate(impl, path) do
    with :ok <- impl.delete(path), do: impl.create(path)
  end
end

defmodule ForgeWorker.Volume.Copy do
  @moduledoc """
  Volumes as plain directories: `cp -a` for a snapshot, `rm -rf` to delete. Correct but not
  cheap — every job pays for a full copy of the seed, and nothing is shared — which is why the
  image runs `ForgeWorker.Volume.Btrfs` and this is what a machine without btrfs falls back to.
  """

  @behaviour ForgeWorker.Volume

  @impl ForgeWorker.Volume
  def create(path) do
    File.mkdir_p(path)
  end

  @impl ForgeWorker.Volume
  def snapshot(source, dest) do
    File.mkdir_p!(Path.dirname(dest))

    case System.cmd("cp", ["-a", "--", source, dest], stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, code} -> {:error, {:copy, code, out}}
    end
  end

  @impl ForgeWorker.Volume
  def delete(path) do
    case File.rm_rf(path) do
      {:ok, _paths} -> :ok
      {:error, reason, _path} -> {:error, reason}
    end
  end
end

defmodule ForgeWorker.Volume.Tree do
  @moduledoc """
  Volumes as plain directories copied in Elixir: what a Windows machine runs, which has no `cp -a`
  (`docs/design/worker-windows.md` § Copies, sizes and the explorer). Correct and not cheap, as `Volume.Copy` is.

  **What it keeps is what `cp -a` keeps that matters here**: each file's and directory's mode and
  modification time (a build tool decides what is out of date by the time, so a copy that stamped
  every file with the moment it was made would rebuild everything), and **a link copied as a link,
  never followed** — a link in a copy that pointed out of the tree would otherwise be read and
  duplicated as whatever it names, and one that points at its own folder would never end. The names
  are bytes as the file system gives them: no step here goes through a shell or an encoding.

  A file system that refuses a link (Windows without the right to make one) refuses the snapshot,
  with the path, rather than leaving a copy that is not the tree. Neither the owner nor the group
  are copied: the worker is the one user, and on Windows there are none to copy.

  `ForgeWorker.VolumeContract` runs against it (`ForgeWorker.Volume.TreeContractTest`, end to end
  as `Volume.Copy`'s is: it is about what a copy leaves on a disk), and `ForgeWorker.Volume.TreeTest`
  holds the time, the mode, the links and the bytes.
  """

  @behaviour ForgeWorker.Volume

  @impl ForgeWorker.Volume
  def create(path), do: File.mkdir_p(path)

  @impl ForgeWorker.Volume
  def snapshot(source, dest) do
    with :ok <- File.mkdir_p(Path.dirname(dest)) do
      copy(source, dest)
    end
  end

  @impl ForgeWorker.Volume
  def delete(path) do
    case File.rm_rf(path) do
      {:ok, _paths} -> :ok
      {:error, reason, _path} -> {:error, reason}
    end
  end

  defp copy(source, dest) do
    case File.lstat(source, time: :posix) do
      {:ok, stat} -> copy(stat, source, dest)
      {:error, reason} -> {:error, {:copy, source, reason}}
    end
  end

  defp copy(%File.Stat{type: :directory} = stat, source, dest) do
    with :ok <- tagged(File.mkdir(dest), dest),
         {:ok, names} <- tagged_ls(source),
         :ok <- copy_each(names, source, dest) do
      # Set once the directory is full: a mode that forbids writing would stop its own contents, and
      # the time moves with every entry written into it.
      finish(stat, dest)
    end
  end

  defp copy(%File.Stat{type: :symlink}, source, dest) do
    with {:ok, target} <- tagged(File.read_link(source), source) do
      tagged(File.ln_s(target, dest), dest)
    end
  end

  defp copy(%File.Stat{type: :regular} = stat, source, dest) do
    with :ok <- tagged(File.cp(source, dest), dest), do: finish(stat, dest)
  end

  # A device, a socket, a pipe: not part of a tree a build keeps, and not what `cp -a` of a
  # checkout meets.
  defp copy(%File.Stat{}, _source, _dest), do: :ok

  defp copy_each(names, source, dest) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case copy(Path.join(source, name), Path.join(dest, name)) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp finish(%File.Stat{mode: mode, mtime: mtime}, dest) do
    with :ok <- tagged(File.chmod(dest, Bitwise.band(mode, 0o7777)), dest) do
      tagged(File.touch(dest, mtime), dest)
    end
  end

  defp tagged(:ok, _path), do: :ok
  defp tagged({:ok, value}, _path), do: {:ok, value}
  defp tagged({:error, reason}, path), do: {:error, {:copy, path, reason}}

  defp raw(name) when is_binary(name), do: name

  # A name `:file.list_dir_all/1` hands back as a list is in the file system's own encoding: Unicode
  # where the VM names files in UTF-8 (Windows always, Linux in a UTF-8 locale), bytes where it does
  # not. Either way the binary is what `File` calls take back.
  defp raw(name) when is_list(name) do
    if :file.native_name_encoding() == :utf8,
      do: :unicode.characters_to_binary(name),
      else: :erlang.list_to_binary(name)
  end

  defp tagged_ls(path) do
    # `:file.list_dir_all/1` and not `File.ls/1`, which leaves out a name that is not valid text:
    # a copy that dropped such a file would be a different tree.
    case :file.list_dir_all(path) do
      {:ok, names} -> {:ok, names |> Enum.map(&raw/1) |> Enum.sort()}
      {:error, reason} -> {:error, {:copy, path, reason}}
    end
  end
end

defmodule ForgeWorker.Volume.Btrfs do
  @moduledoc """
  Volumes as btrfs subvolumes. A snapshot of the seed costs its metadata and nothing else until
  the job writes, which is the whole reason the worker image has a btrfs root
  (`docs/design/worker-tier.md` § The worker image).

  Deleting falls back to `rm -rf`: a path that is a plain directory rather than a subvolume —
  left by a worker that ran `Copy` before, or by a half-finished fetch — still has to go.
  """

  @behaviour ForgeWorker.Volume

  require Logger

  @impl ForgeWorker.Volume
  def create(path) do
    File.mkdir_p!(Path.dirname(path))
    btrfs(["subvolume", "create", path])
  end

  @impl ForgeWorker.Volume
  def snapshot(source, dest) do
    File.mkdir_p!(Path.dirname(dest))
    btrfs(["subvolume", "snapshot", source, dest])
  end

  @impl ForgeWorker.Volume
  def delete(path) do
    if File.exists?(path) do
      case btrfs(["subvolume", "delete", path]) do
        :ok -> :ok
        {:error, _reason} -> ForgeWorker.Volume.Copy.delete(path)
      end
    else
      :ok
    end
  end

  defp btrfs(args) do
    case System.cmd("btrfs", args, stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, code} -> {:error, {:btrfs, hd(args), code, out}}
    end
  end
end
