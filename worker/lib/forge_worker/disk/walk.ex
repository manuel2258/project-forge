defmodule ForgeWorker.Disk.Walk do
  @moduledoc """
  The size of a tree measured by walking it, where there is no `du` to run (a Windows machine:
  `docs/design/worker-windows.md` § Copies, sizes and the explorer).

  **Every entry is `lstat`ed and a link is never followed**: a job owns its directory and could
  plant a link to somewhere large or private, and a walk that followed it would measure, and on a
  loop never finish, what is not the job's (`CLAUDE.md` § Rules: the guard and the operation use
  the same model — here there is no guard, the walk simply does not follow). A link counts as
  nothing, a directory as the sum of what it holds, a file as its size in bytes.

  **That is the files' own bytes**, not the blocks `du -B1` counts, so a figure from here is a
  little smaller than the same tree's on Linux; it is what the owner reads on the Machines row and
  what the keep records, and the design note says so. Anything that cannot be read counts as
  nothing: a size is a figure to draw, not a reason to fail a job.
  """

  @doc """
  The bytes under `path`, 0 when it is not there. `skip` is paths (as `Path.join/2` makes them)
  that are left out wherever the walk meets them, which is how a kept copy's remainder is told from
  the folders that were sized on their own.
  """
  @spec size(Path.t(), [Path.t()]) :: non_neg_integer()
  def size(path, skip \\ []), do: walk(path, MapSet.new(skip))

  defp walk(path, skip) do
    if MapSet.member?(skip, path), do: 0, else: measure(File.lstat(path), path, skip)
  end

  defp measure({:ok, %File.Stat{type: :regular, size: size}}, _path, _skip), do: size

  defp measure({:ok, %File.Stat{type: :directory}}, path, skip) do
    case :file.list_dir_all(path) do
      {:ok, names} -> names |> Enum.map(&walk(Path.join(path, raw(&1)), skip)) |> Enum.sum()
      {:error, _reason} -> 0
    end
  end

  defp measure(_link_other_or_missing, _path, _skip), do: 0

  defp raw(name) when is_binary(name), do: name

  # A name `:file.list_dir_all/1` hands back as a list is in the file system's own encoding: Unicode
  # where the VM names files in UTF-8 (Windows always, Linux in a UTF-8 locale), bytes where it does
  # not. Either way the binary is what `File` calls take back.
  defp raw(name) when is_list(name) do
    if :file.native_name_encoding() == :utf8,
      do: :unicode.characters_to_binary(name),
      else: :erlang.list_to_binary(name)
  end
end
