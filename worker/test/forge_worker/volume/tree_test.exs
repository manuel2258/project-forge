defmodule ForgeWorker.Volume.TreeTest do
  @moduledoc """
  What `Volume.Tree` keeps that `ForgeWorker.VolumeContract` does not ask of every implementation:
  the modification time (a build tool decides what is out of date by it), the mode, a link copied
  as a link and never followed, and names and bytes exactly as they were (an umlaut in a name, CRLF
  line endings, Windows-1252 bytes in a file).

  **Why end to end.** It is the file system's own answer about times, modes and links that is
  being held, and a stand-in would only repeat what the code believes.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Volume.Tree

  @crlf "first line\r\nsecond line\r\n"
  # "Müller" in Windows-1252: the ü is the single byte 0xFC, which is not valid UTF-8.
  @cp1252 <<"M", 0xFC, "ller">>

  setup do
    source = Path.join(ForgeTest.Case.tmp_dir(), "source")
    File.mkdir_p!(Path.join(source, "Ärger"))
    File.write!(Path.join(source, "Ärger/Übersicht.vb"), @crlf)
    File.write!(Path.join(source, "legacy.txt"), @cp1252)
    File.write!(Path.join(source, "run.sh"), "#!/bin/sh\n")
    File.chmod!(Path.join(source, "run.sh"), 0o750)
    {:ok, source: source, dest: Path.join(ForgeTest.Case.tmp_dir(), "dest")}
  end

  test "names and bytes come through unchanged", %{source: source, dest: dest} do
    assert :ok = Tree.snapshot(source, dest)

    assert File.read!(Path.join(dest, "Ärger/Übersicht.vb")) == @crlf
    assert File.read!(Path.join(dest, "legacy.txt")) == @cp1252
    assert {:ok, names} = :file.list_dir_all(Path.join(dest, "Ärger"))
    assert Enum.map(names, &:unicode.characters_to_binary/1) == ["Übersicht.vb"]
  end

  test "the modification time and the mode are kept", %{source: source, dest: dest} do
    old = 1_577_934_245
    File.touch!(Path.join(source, "legacy.txt"), old)

    assert :ok = Tree.snapshot(source, dest)

    assert File.stat!(Path.join(dest, "legacy.txt"), time: :posix).mtime == old
    assert Bitwise.band(File.stat!(Path.join(dest, "run.sh")).mode, 0o777) == 0o750
  end

  test "a link is copied as a link and never followed", %{source: source, dest: dest} do
    outside = Path.join(ForgeTest.Case.tmp_dir(), "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "not in the tree")
    File.ln_s!(outside, Path.join(source, "out-link"))
    File.ln_s!(".", Path.join(source, "loop"))

    assert :ok = Tree.snapshot(source, dest)

    assert {:ok, ^outside} = File.read_link(Path.join(dest, "out-link"))
    assert {:ok, "."} = File.read_link(Path.join(dest, "loop"))
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(Path.join(dest, "out-link"))
  end

  test "a source that is not there is an error naming it", %{dest: dest} do
    missing = Path.join(ForgeTest.Case.tmp_dir(), "never-existed")
    assert {:error, {:copy, ^missing, :enoent}} = Tree.snapshot(missing, dest)
  end
end
