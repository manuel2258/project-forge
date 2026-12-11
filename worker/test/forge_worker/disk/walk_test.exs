defmodule ForgeWorker.Disk.WalkTest do
  @moduledoc """
  The size of a tree measured by walking it, which is how a Windows machine sizes anything
  (`docs/design/worker-windows.md` § Copies, sizes and the explorer): the files' own bytes, a link counted as nothing and
  never followed, what cannot be read counted as nothing, and what a caller says to skip left out.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeWorker.Disk.Walk

  setup do
    root = Path.join(ForgeTest.Case.tmp_dir(), "tree")
    File.mkdir_p!(Path.join(root, "Ärger/deep"))
    File.write!(Path.join(root, "a.txt"), String.duplicate("a", 100))
    File.write!(Path.join(root, "Ärger/Übersicht.vb"), String.duplicate("b", 1_000))
    File.write!(Path.join(root, "Ärger/deep/c.bin"), String.duplicate("c", 10_000))
    {:ok, root: root}
  end

  test "is the sum of the files' bytes, directories and non-ASCII names included", %{root: root} do
    assert Walk.size(root) == 11_100
    assert Walk.size(Path.join(root, "Ärger")) == 11_000
    assert Walk.size(Path.join(root, "a.txt")) == 100
  end

  test "is zero for a path that is not there", %{root: root} do
    assert Walk.size(Path.join(root, "never-existed")) == 0
  end

  test "a link counts as nothing and is never followed, a loop included", %{root: root} do
    outside = Path.join(ForgeTest.Case.tmp_dir(), "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "big.bin"), String.duplicate("x", 50_000))
    File.ln_s!(outside, Path.join(root, "out-link"))
    File.ln_s!(".", Path.join(root, "loop"))
    File.ln_s!(Path.join(root, "a.txt"), Path.join(root, "file-link"))

    assert Walk.size(root) == 11_100
  end

  test "what is in skip is left out wherever the walk meets it", %{root: root} do
    assert Walk.size(root, [Path.join(root, "Ärger/deep")]) == 1_100
    assert Walk.size(root, [Path.join(root, "Ärger"), Path.join(root, "a.txt")]) == 0
  end
end
