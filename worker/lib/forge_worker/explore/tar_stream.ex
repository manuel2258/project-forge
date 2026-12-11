defmodule ForgeWorker.Explore.TarStream do
  @moduledoc """
  A folder, a link or a whole copy as a tar stream, written in Elixir (`docs/design/worker-windows.md`
  § Copies, sizes and the explorer). It is what the explorer's download uses where there is no GNU `tar` and no FIFO: a
  Windows machine.

  **Backpressure and nothing stored, as the FIFO gave them.** `:erl_tar` writes through a function
  it is handed, and that function runs in a **writer process of its own**: it gathers what
  `:erl_tar` writes into pieces of about a megabyte, **sends one to whoever is reading the stream
  and waits for it to be taken** before it lets `:erl_tar` go on. So a browser that takes the bytes
  slowly slows the packing, nothing piles up in this process, and no byte of the archive is written
  to a file.

  **The writer is made by the first read, not by `stream/2`**: the process that reads the stream
  need not be the one that built it (an HTTP client may read it from a pool process of its own), and
  the pieces must be sent to the one that waits for them. When the reading ends, early or not, the
  writer is stopped.

  **A link is a link**: `:erl_tar.add/4` without `:dereference` stores a link as a link and a
  directory's entries by name, the way `tar` without `-h` does, and is never made to follow one.

  **An archive that fails halfway is not a download that ended**: the writer says what went wrong
  and the stream raises, which closes the request mid-body and so tells the platform, and through it
  the browser, that the archive is not whole — as the `tar` that exits with 2 does on Linux.
  """

  @piece 1024 * 1024

  @doc """
  The stream of the archive of `abs` (a path on this machine), its entries named from `member`:
  `"."` for a whole copy, or the folder's own name.
  """
  @spec stream(Path.t(), String.t()) :: Enumerable.t()
  def stream(abs, member) do
    Stream.resource(
      fn -> start(abs, member) end,
      &next/1,
      &stop/1
    )
  end

  defp start(abs, member) do
    reader = self()
    ref = make_ref()
    writer = spawn_link(fn -> write(reader, ref, abs, member) end)
    {writer, ref}
  end

  defp next({writer, ref} = state) do
    receive do
      {^ref, {:piece, data}} ->
        send(writer, {ref, :taken})
        {[data], state}

      {^ref, :done} ->
        {:halt, state}

      {^ref, {:error, reason}} ->
        raise "the archive could not be written: #{inspect(reason)}"
    end
  end

  defp stop({writer, _ref}) do
    Process.unlink(writer)
    Process.exit(writer, :kill)
    :ok
  end

  # -- the writer -------------------------------------------------------------------------------

  defp write(reader, ref, abs, member) do
    Process.put(:forge_tar_buffer, {[], 0})

    fun = fn
      :write, {_user, data} -> buffer(reader, ref, data)
      :position, {_user, _position} -> {:ok, 0}
      :close, _user -> flush(reader, ref)
    end

    result =
      try do
        with {:ok, tar} <- :erl_tar.init(nil, :write, fun),
             :ok <- :erl_tar.add(tar, native(abs), native(member), []),
             :ok <- :erl_tar.close(tar) do
          flush(reader, ref)
          :done
        else
          {:error, reason} -> {:error, reason}
        end
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    send(reader, {ref, result})
  end

  # `:erl_tar.add/4` takes its names as lists (a binary there is a file's *content*). A name is a list
  # of what the file system's own name encoding reads back: code points where the VM names files in
  # UTF-8 (Windows always, Linux in a UTF-8 locale), the bytes where it does not, which is what the
  # file really holds and what the archive's header is to carry.
  defp native(name) do
    case :file.native_name_encoding() do
      :utf8 -> String.to_charlist(name)
      _latin1 -> :binary.bin_to_list(name)
    end
  end

  defp buffer(reader, ref, data) do
    {pieces, size} = Process.get(:forge_tar_buffer)
    size = size + IO.iodata_length(data)

    if size >= @piece do
      send_piece(reader, ref, [pieces, data])
      Process.put(:forge_tar_buffer, {[], 0})
    else
      Process.put(:forge_tar_buffer, {[pieces, data], size})
    end

    :ok
  end

  defp flush(reader, ref) do
    case Process.get(:forge_tar_buffer) do
      {_pieces, 0} ->
        :ok

      {pieces, _size} ->
        send_piece(reader, ref, pieces)
        Process.put(:forge_tar_buffer, {[], 0})
        :ok
    end
  end

  # Sent, and then waited for: this is the whole of the backpressure.
  defp send_piece(reader, ref, iodata) do
    send(reader, {ref, {:piece, IO.iodata_to_binary(iodata)}})

    receive do
      {^ref, :taken} -> :ok
    end
  end
end
