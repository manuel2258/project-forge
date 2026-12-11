defmodule ForgeWorker.NamesSitesTest do
  @moduledoc """
  The other places where a name from outside becomes a path (`ForgeWorker.Job.DirNamesTest` holds the
  job directory's; `AttachmentsTest` the attachments'): the copy explorer's `resolve/2` and a chat's
  history folder (`docs/design/worker-windows.md` § Names are checked with Windows' rules, criterion
  41). A name that is fine on Linux and a device on Windows is refused by each on a Windows host, and
  accepted on a Linux one, which is the control.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures, only: [tmp_dir: 1]

  alias ForgeWorker.Explore
  alias ForgeWorker.Job.Conversation

  defp windows, do: ForgeTest.Config.put(:forge_worker, :host_os, :windows)

  describe "the explorer's resolve/2" do
    test "a last component named like a device is refused on Windows, found on Linux" do
      tree = tmp_dir("explore-names")
      File.write!(Path.join(tree, "nul.md"), "x")

      assert {:ok, path, %File.Stat{type: :regular}} = Explore.resolve(tree, "nul.md")
      assert path == Path.join(tree, "nul.md")

      windows()
      assert Explore.resolve(tree, "nul.md") == {:error, :path_refused}
    end

    test "a folder on the way named like a device is refused on Windows, found on Linux" do
      tree = tmp_dir("explore-names-dir")
      File.mkdir_p!(Path.join(tree, "con"))
      File.write!(Path.join([tree, "con", "a.txt"]), "x")

      assert {:ok, _path, %File.Stat{type: :regular}} = Explore.resolve(tree, "con/a.txt")

      windows()
      assert Explore.resolve(tree, "con/a.txt") == {:error, :path_refused}
    end
  end

  describe "a chat's history folder" do
    test "a job's folder named like a device is refused on Windows, and made on Linux" do
      base = tmp_dir("history-names")

      assert {:ok, dir} = Conversation.contained(base, "planning/nul")
      assert dir == Path.join(Path.expand(base), "planning/nul")

      windows()
      assert Conversation.contained(base, "planning/nul") == :error
    end

    test "a name that leaves the folder is refused on either" do
      base = tmp_dir("history-names-out")

      assert Conversation.contained(base, "../escaped") == :error

      windows()
      assert Conversation.contained(base, "../escaped") == :error
    end
  end
end
