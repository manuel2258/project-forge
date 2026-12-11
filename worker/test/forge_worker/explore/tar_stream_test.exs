defmodule ForgeWorker.Explore.TarStreamTest do
  @moduledoc """
  A folder as a tar stream written in Elixir, which is what the copy explorer's download uses on
  Windows (`docs/design/worker-windows.md` § Copies, sizes and the explorer): the archive is whole and holds the names
  and bytes it was given, an umlaut included; a link is stored as a link; the pieces are sent one at
  a time to whoever reads; and an archive that cannot be written raises rather than ending as if it
  were complete.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeWorker.Explore.TarStream

  setup do
    root = Path.join(ForgeTest.Case.tmp_dir(), "copy")
    File.mkdir_p!(Path.join(root, "Ärger"))
    File.write!(Path.join(root, "Ärger/Übersicht.vb"), "Sub Main()\r\nEnd Sub\r\n")
    File.mkdir_p!(Path.join(root, "leer"))
    File.write!(Path.join(root, "a.txt"), "a\n")
    File.ln_s!("a.txt", Path.join(root, "a-link"))
    {:ok, root: root}
  end

  defp archive(root, member),
    do: root |> TarStream.stream(member) |> Enum.into([]) |> IO.iodata_to_binary()

  # The archive read by hand, 512-byte block by block (`man 5 tar`, ustar and pax): a name, a type,
  # the bytes. A name that is not ASCII is carried by a pax header (type `x`, lines of `<n> path=<name>`)
  # that names the entry after it. `:erl_tar` would read it too, through a `ram_file` driver process,
  # which a test of this tier may not start.
  defp entries(archive, pax \\ %{})

  defp entries(<<header::binary-size(512), rest::binary>>, pax) do
    if header == <<0::size(4096)>>, do: [], else: entry(header, rest, pax)
  end

  defp entry(header, rest, pax) do
    size = header |> field(124, 12) |> String.trim() |> String.to_integer(8)
    padded = div(size + 511, 512) * 512
    data = binary_part(rest, 0, size)
    more = binary_part(rest, padded, byte_size(rest) - padded)

    case binary_part(header, 156, 1) do
      "x" ->
        entries(more, pax_names(data))

      flag ->
        name = Map.get(pax, "path", field(header, 0, 100))
        [{String.trim_trailing(name, "/"), kind(flag), data} | entries(more, %{})]
    end
  end

  defp kind(flag) when flag in ["0", <<0>>], do: :regular
  defp kind("5"), do: :directory
  defp kind("2"), do: :symlink

  defp pax_names(data) do
    for line <- String.split(data, "\n", trim: true),
        [_length, pair] = String.split(line, " ", parts: 2),
        [key, value] = String.split(pair, "=", parts: 2),
        into: %{},
        do: {key, value}
  end

  defp field(header, from, length) do
    [text | _rest] = header |> binary_part(from, length) |> :binary.split(<<0>>)
    text
  end

  defp names(binary), do: Map.new(entries(binary), fn {name, type, _data} -> {name, type} end)

  test "a whole copy is an archive of its names, a link as a link", %{root: root} do
    entries = names(archive(root, "."))

    assert entries["./a.txt"] == :regular
    assert entries["./a-link"] == :symlink
    assert entries["./Ärger/Übersicht.vb"] == :regular
    # `:erl_tar` gives a folder an entry of its own only when it is empty (a folder with files is
    # implied by their names), so an empty folder survives the download.
    assert entries["./leer"] == :directory
  end

  test "the bytes come out as they went in", %{root: root} do
    contents =
      for {name, :regular, data} <- entries(archive(root, ".")), into: %{}, do: {name, data}

    assert contents["./Ärger/Übersicht.vb"] == "Sub Main()\r\nEnd Sub\r\n"
    assert contents["./a.txt"] == "a\n"
  end

  test "a folder is named from its own name", %{root: root} do
    entries = names(archive(Path.join(root, "Ärger"), "Ärger"))

    assert entries["Ärger/Übersicht.vb"] == :regular
    refute Map.has_key?(entries, "a.txt")
  end

  test "an archive that cannot be written raises, which is not a download that ended", %{
    root: root
  } do
    assert_raise RuntimeError, ~r/the archive could not be written/, fn ->
      root |> Path.join("never-existed") |> TarStream.stream("never-existed") |> Enum.to_list()
    end
  end
end
