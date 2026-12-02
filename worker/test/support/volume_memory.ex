defmodule ForgeWorker.Volume.Memory do
  @moduledoc """
  A `ForgeWorker.Volume` that starts no process and keeps a **register** of what it made — the one
  fake of the volume seam, with the contract `ForgeWorker.VolumeContract` that `Volume.Copy` and
  `Volume.Btrfs` are held to as well (`docs/design/testing.md` § Seams).

  **Strict, as btrfs is.** A volume is a directory whose inode the register holds (its own, as
  btrfs's is: it travels with a `File.rename`, which is the last step of a promotion, and a mark
  written *inside* the volume would not, and would stop `git clone` from using it). It refuses what
  btrfs refuses: a `snapshot` of a path that is not a volume (`cp -a`, which `Copy` runs, copies
  whatever it is handed), a `create` over a path that exists. A snapshot is itself a volume.

  **The one place it is stricter than the real thing.** `Btrfs.delete/1` deletes a plain directory
  on purpose (its `rm -rf` fallback: what a `Copy` worker or a half-finished fetch left), and no
  contract case may refuse that or `Btrfs` would fail it. This raises `Unsupported` for one, so that
  a test whose code deletes a plain directory it believes is a volume is told so
  (`ForgeWorker.Volume.MemoryTest`).

  Trees are plain files under the test's own directory, copied in Elixir with their modes and
  links (a contract case holds it to what `cp -a` keeps), so a unit test may use it.

  `install/1` puts it in force for the calling test only (`ForgeTest.Config`: `:volume`, and the
  register under `:volume_register`), because a registered name is global state. A test says what it
  refuses with `:refuse_snapshot` (a fragment of a path) and `:refuse_delete` (one whole path), as
  `RefusingVolume` did.
  """

  @behaviour ForgeWorker.Volume

  defmodule Unsupported do
    defexception [:path]

    def message(%{path: path}),
      do: "#{path} is not a volume this made but a plain directory, and a volume is not that"
  end

  @doc "Starts a register for the calling test and makes this the volume in force for it."
  @spec install(keyword()) :: pid()
  def install(opts \\ []) do
    register =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> MapSet.new() end}, id: :volume_register),
        opts
      )

    ForgeTest.Config.put(:forge_worker, :volume_register, register)
    ForgeTest.Config.put(:forge_worker, :volume, __MODULE__)
    register
  end

  @doc "Whether `path` is a volume this made — the question `snapshot/2` asks of its source."
  @spec volume?(Path.t()) :: boolean()
  def volume?(path) do
    case File.lstat(path) do
      {:ok, %{inode: inode}} -> Agent.get(register(), &MapSet.member?(&1, inode))
      {:error, _enoent} -> false
    end
  end

  defp register, do: ForgeWorker.Config.get_env(:volume_register)

  @impl ForgeWorker.Volume
  def create(path) do
    if File.exists?(path) do
      {:error, {:exists, path}}
    else
      with :ok <- File.mkdir_p(path), do: mark(path)
    end
  end

  @impl ForgeWorker.Volume
  def snapshot(source, dest) do
    cond do
      refused?(:refuse_snapshot, source) or refused?(:refuse_snapshot, dest) ->
        {:error, :refused}

      not volume?(source) ->
        {:error, {:not_a_volume, source}}

      File.exists?(dest) ->
        {:error, {:exists, dest}}

      true ->
        File.mkdir_p!(Path.dirname(dest))
        copy_tree(source, dest)
        mark(dest)
    end
  end

  @impl ForgeWorker.Volume
  def delete(path) do
    cond do
      ForgeTest.Config.get_env(:forge_worker, :refuse_delete) == path ->
        {:error, :refused}

      not exists?(path) ->
        :ok

      not volume?(path) ->
        raise Unsupported, path: path

      true ->
        # Before the directory goes, while its inode can still be read, and because the next
        # `mkdir` on this file system may be handed the same one.
        unmark(path)
        File.rm_rf!(path)
        :ok
    end
  end

  defp refused?(key, path) do
    fragment = ForgeTest.Config.get_env(:forge_worker, key)
    is_binary(fragment) and String.contains?(path, fragment)
  end

  defp exists?(path), do: match?({:ok, _stat}, File.lstat(path))

  defp mark(path), do: Agent.update(register(), &MapSet.put(&1, File.lstat!(path).inode))

  defp unmark(path), do: Agent.update(register(), &MapSet.delete(&1, File.lstat!(path).inode))

  # What `cp -a` keeps of a tree that matters here: the modes, and a link as a link.
  defp copy_tree(source, dest) do
    stat = File.lstat!(source)

    case stat.type do
      :directory ->
        File.mkdir!(dest)

        for name <- File.ls!(source),
            do: copy_tree(Path.join(source, name), Path.join(dest, name))

        File.chmod!(dest, Bitwise.band(stat.mode, 0o7777))

      :symlink ->
        File.ln_s!(File.read_link!(source), dest)

      # `File.cp!/2` keeps a file's mode (the contract's executable file shows it), a directory's
      # is not: it is made with the default and set once it is full.
      :regular ->
        File.cp!(source, dest)
    end
  end
end
