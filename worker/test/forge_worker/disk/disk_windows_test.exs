defmodule ForgeWorker.Disk.WindowsTest do
  @moduledoc """
  `Disk` on a Windows host measures by walking (`ForgeWorker.Disk.Walk`) where Linux asks `du`
  (`docs/design/worker-windows.md` § Copies, sizes and the explorer): the same totals, and the same record of a copy's
  folders, for a tree with a non-ASCII name in it.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeWorker.Disk

  setup do
    root = Path.join(ForgeTest.Case.tmp_dir(), "copy")
    File.mkdir_p!(Path.join(root, "Ärger"))
    File.write!(Path.join(root, "a.txt"), String.duplicate("a", 100))
    File.write!(Path.join(root, "Ärger/Übersicht.vb"), String.duplicate("b", 1_000))
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    {:ok, root: root}
  end

  test "a path's size is its files' bytes, with nothing to run", %{root: root} do
    assert Disk.size(root) == 1_100
    assert Disk.size(Path.join(root, "Ärger")) == 1_000
  end

  test "a copy's folders are sized by the walk and the rest is what they leave", %{root: root} do
    assert {:ok, 1_100, folders} = Disk.sizes(root, [{"Ärger", :dir}, {"a.txt", :file}])

    assert folders == %{
             "folders" => [%{"path" => "Ärger", "bytes" => 1_000}],
             "more" => %{"count" => 0, "bytes" => 0},
             "loose" => %{"count" => 1, "bytes" => 100},
             "rest" => 0
           }
  end
end
