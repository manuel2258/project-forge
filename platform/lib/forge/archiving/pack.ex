defmodule Forge.Archiving.Pack do
  @moduledoc """
  The archive's pack: a tar of files named by their store keys, compressed with Zstandard at level
  19 and a 128 MiB window with long-distance matching, which is what finds a session snapshot inside
  the one before it. `zstd -dc --long=27 pack.tar.zst | tar -x` reads it by hand
  (`docs/design/storage.md` § Retention and archiving).

  OTP's own `:zstd`, fed one megabyte at a time so that no call holds a scheduler for long, and
  nothing here holds a file in memory. Pure files and directories: no database, no store.
  """

  @chunk 1_048_576
  @window_log 27

  @doc """
  Writes `members` (`[{key, path}]`, the key being the member's name) as a compressed pack at
  `pack_path`, building the tar beside it first and removing it after.
  """
  @spec build([{String.t(), Path.t()}], Path.t()) :: :ok | {:error, term()}
  def build(members, pack_path) do
    tar_path = pack_path <> ".tar"

    try do
      with :ok <- tar(members, tar_path), do: compress(tar_path, pack_path)
    after
      File.rm(tar_path)
    end
  end

  defp tar(members, tar_path) do
    with {:ok, tar} <- :erl_tar.open(String.to_charlist(tar_path), [:write]) do
      try do
        Enum.reduce_while(members, :ok, fn {key, path}, :ok ->
          case :erl_tar.add(tar, String.to_charlist(path), String.to_charlist(key), []) do
            :ok -> {:cont, :ok}
            {:error, _reason} = error -> {:halt, error}
          end
        end)
      after
        :erl_tar.close(tar)
      end
    end
  end

  defp compress(source, destination) do
    {:ok, ctx} =
      :zstd.context(:compress, %{
        compressionLevel: 19,
        windowLog: @window_log,
        enableLongDistanceMatching: true
      })

    try do
      stream(source, destination, ctx)
    after
      :zstd.close(ctx)
    end
  end

  @doc "Decompresses a pack to the tar it was, at `tar_path`."
  @spec decompress(Path.t(), Path.t()) :: :ok | {:error, term()}
  def decompress(pack_path, tar_path) do
    {:ok, ctx} = :zstd.context(:decompress, %{windowLogMax: @window_log})

    try do
      stream(pack_path, tar_path, ctx)
    after
      :zstd.close(ctx)
    end
  rescue
    # A file that is not a zstd stream raises from the NIF; it is a pack that cannot be read.
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  # The one loop both directions use: a source file in megabytes through the context into a file.
  defp stream(source, destination, ctx) do
    File.mkdir_p!(Path.dirname(destination))

    File.open!(source, [:read, :binary], fn input ->
      File.open!(destination, [:write, :binary], fn output ->
        pump(input, ctx, output)
        {:done, last} = :zstd.finish(ctx, <<>>)
        IO.binwrite(output, last)
      end)
    end)

    :ok
  end

  defp pump(input, ctx, output) do
    case IO.binread(input, @chunk) do
      :eof ->
        :ok

      data ->
        feed(ctx, data, output)
        pump(input, ctx, output)
    end
  end

  defp feed(ctx, data, output) do
    case :zstd.stream(ctx, data) do
      {:continue, remainder, out} ->
        IO.binwrite(output, out)
        feed(ctx, remainder, output)

      {:continue, out} ->
        IO.binwrite(output, out)
    end
  end

  @doc """
  Extracts a pack into `dir` and answers `{key, path}` for every member, in the pack's order.
  A member whose name is not a valid store key is refused — a pack is only ever one this module
  wrote from keys, so a name that is not one is a pack that is not ours.
  """
  @spec extract(Path.t(), Path.t()) :: {:ok, [{String.t(), Path.t()}]} | {:error, term()}
  def extract(pack_path, dir) do
    tar_path = Path.join(dir, "pack.tar")
    out = Path.join(dir, "files")

    try do
      with :ok <- decompress(pack_path, tar_path),
           {:ok, names} <- table(tar_path),
           :ok <- check_names(names),
           :ok <- unpack_tar(tar_path, out) do
        {:ok, for(name <- names, do: {name, Path.join(out, name)})}
      end
    after
      File.rm(tar_path)
    end
  end

  defp table(tar_path) do
    case :erl_tar.table(String.to_charlist(tar_path)) do
      {:ok, names} -> {:ok, Enum.map(names, &to_string/1)}
      {:error, reason} -> {:error, {:unreadable, reason}}
    end
  end

  defp check_names(names) do
    case Enum.find(names, &(Forge.Storage.Key.validate(&1) != {:ok, &1})) do
      nil -> :ok
      name -> {:error, {:unreadable, {:bad_member, name}}}
    end
  end

  defp unpack_tar(tar_path, out) do
    File.mkdir_p!(out)

    case :erl_tar.extract(String.to_charlist(tar_path), [{:cwd, String.to_charlist(out)}]) do
      :ok -> :ok
      {:error, reason} -> {:error, {:unreadable, reason}}
    end
  end

  @doc "The `sha256:<hex>` of a file, read in pieces: the form `Forge.Storage.hash/1` gives."
  @spec hash_file(Path.t()) :: String.t()
  def hash_file(path) do
    path
    |> File.stream!(@chunk)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
    |> then(&("sha256:" <> &1))
  end
end
