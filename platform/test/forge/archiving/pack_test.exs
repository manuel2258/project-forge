defmodule Forge.Archiving.PackTest do
  @moduledoc """
  The pack (`docs/design/storage.md` § Retention and archiving): files named by their store keys,
  compressed with Zstandard, read back byte for byte, and refused when it is not ours.
  """

  use Forge.Case, tier: :unit

  alias Forge.Archiving.Pack

  defp write(dir, name, bytes) do
    path = Path.join([dir, "src", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    path
  end

  test "round-trips every member byte for byte, a long key included" do
    dir = ForgeTest.Case.tmp_dir()
    long = "job/" <> String.duplicate("a", 36) <> "/" <> String.duplicate("b", 200) <> "/c.txt"
    text = String.duplicate("a line of a transcript\n", 5_000)

    members = [
      {"job/j1/transcript-1.jsonl", write(dir, "t.jsonl", text)},
      {long, write(dir, "long.txt", "long")},
      {"job/j1/empty.txt", write(dir, "empty.txt", "")}
    ]

    pack = Path.join(dir, "pack.tar.zst")
    assert :ok = Pack.build(members, pack)

    # A repeated transcript is the whole reason for the window and the level.
    assert File.stat!(pack).size < byte_size(text) / 20

    work = Path.join(dir, "out")
    assert {:ok, extracted} = Pack.extract(pack, work)

    assert Enum.map(extracted, &elem(&1, 0)) |> Enum.sort() ==
             Enum.sort(Enum.map(members, &elem(&1, 0)))

    for {key, path} <- members do
      {^key, out} = List.keyfind(extracted, key, 0)
      assert File.read!(out) == File.read!(path)
      assert Pack.hash_file(out) == Pack.hash_file(path)
    end
  end

  test "hash_file is the form the store records" do
    dir = ForgeTest.Case.tmp_dir()
    path = write(dir, "x.txt", "hello")
    assert Pack.hash_file(path) == Forge.Storage.hash("hello")
  end

  test "the tar left no copy beside the pack" do
    dir = ForgeTest.Case.tmp_dir()
    pack = Path.join(dir, "pack.tar.zst")
    :ok = Pack.build([{"job/j1/a.txt", write(dir, "a.txt", "a")}], pack)
    assert File.ls!(dir) |> Enum.sort() == ["pack.tar.zst", "src"]
  end

  test "a corrupt pack and a file that is not one are refused, not raised" do
    dir = ForgeTest.Case.tmp_dir()
    pack = Path.join(dir, "pack.tar.zst")
    :ok = Pack.build([{"job/j1/a.txt", write(dir, "a.txt", String.duplicate("a", 10_000))}], pack)

    bytes = File.read!(pack)
    File.write!(pack, binary_part(bytes, 0, div(byte_size(bytes), 2)))
    assert {:error, {:unreadable, _}} = Pack.extract(pack, Path.join(dir, "o1"))

    File.write!(pack, "this is not a pack at all")
    assert {:error, {:unreadable, _}} = Pack.extract(pack, Path.join(dir, "o2"))
  end

  test "a member that is not a store key is refused" do
    dir = ForgeTest.Case.tmp_dir()
    pack = Path.join(dir, "pack.tar.zst")
    :ok = Pack.build([{"Not/A/Key", write(dir, "a.txt", "a")}], pack)

    assert {:error, {:unreadable, {:bad_member, "Not/A/Key"}}} =
             Pack.extract(pack, Path.join(dir, "o"))
  end
end
