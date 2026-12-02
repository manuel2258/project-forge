defmodule ForgeWorker.Job.CommandCopyRealTest do
  @moduledoc """
  What `ForgeWorker.Job.CommandCopy` does with a real lock and a real `du`, which
  `ForgeWorker.Job.CommandCopyTest` cannot show with a volume and sizes made for it: a keep waits for
  the ticket's lock another process holds, and the figures of a kept copy's folders are `du`'s own
  and add up to its total.

  **Why end to end.** A lock held by a process of its own (`:global.trans/2`, which a keep waits on
  for as long as it is held, nothing in this BEAM saying when) and the real `du`.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.CommandCopy
  alias ForgeWorker.Volume.Memory

  @ticket "5f0a6d1e-0000-4000-8000-000000000001"
  @first "5f0a6d1e-0000-4000-8000-0000000000e1"

  setup do
    Memory.install()
    root = tmp_dir("copy-root")
    worktree = Path.join(tmp_dir("copy-worktree"), "tree")
    :ok = Memory.create(worktree)
    File.write!(Path.join(worktree, "built"), "first")
    %{root: root, worktree: worktree, key: %{ticket: @ticket, epoch: 0}}
  end

  defp facts(job_id), do: %{"job_id" => job_id, "command" => "test", "commit" => "abc"}

  defp volume(name) do
    path = Path.join(tmp_dir(name), "tree")
    :ok = Memory.create(path)
    path
  end

  describe "keep/4" do
    test "two commands of one ticket keep one after the other, and the last is the copy",
         %{root: root, key: key} do
      # The first holds the lock while the second asks for it: the order is the first's keep, then
      # the second's, not an interleaving that could leave a marker naming another copy's tree.
      test = self()
      second_tree = volume("second-tree")
      File.write!(Path.join(second_tree, "built"), "second")

      holder =
        spawn_link(fn ->
          :global.trans({{CommandCopy, key.ticket}, self()}, fn ->
            send(test, :holding)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :holding

      keeper =
        Task.async(fn -> CommandCopy.keep(root, key, second_tree, facts("late")) end)

      refute Task.yield(keeper, 200)
      refute File.exists?(CommandCopy.marker_path(root, key))

      send(holder, :release)
      assert {:ok, _size, _folders} = Task.await(keeper)
      assert {:ok, %{"job_id" => "late"}} = CommandCopy.take(root, key, Path.join(root, "w"))
    end
  end

  describe "sizes" do
    test "a keep sizes the copy's ignored folders in the same walk",
         %{root: root, worktree: worktree, key: key} do
      File.mkdir_p!(Path.join(worktree, "target"))
      File.write!(Path.join(worktree, "target/obj"), :binary.copy("x", 20_000))

      assert {:ok, total, %{"folders" => [%{"path" => "target", "bytes" => bytes}]} = folders} =
               CommandCopy.keep(root, key, worktree, facts(@first), [{"target", :dir}])

      assert bytes >= 20_000
      assert total == bytes + folders["rest"]
    end
  end
end
