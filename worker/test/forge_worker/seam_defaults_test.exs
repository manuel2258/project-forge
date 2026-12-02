defmodule ForgeWorker.SeamDefaultsTest do
  @moduledoc """
  What each seam is when nothing says otherwise: the real implementation, never a fake
  (`docs/design/testing.md` § Seams; a worker release compiles `Config.seam/2` to its default and
  reads nothing). A unit test with nothing set reads the code's defaults, which is what this asks.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Config

  test "with nothing set, a seam is its real implementation" do
    assert ForgeWorker.Checkout.impl() == ForgeWorker.Checkout.Git
    assert ForgeWorker.Job.Proc.impl() == ForgeWorker.Job.Proc.Port
    assert ForgeWorker.Volume.impl() == ForgeWorker.Volume.Copy
  end

  test "a test's own choice is read for the test and the tasks it starts" do
    assert Config.seam(:something, A) == A
    ForgeTest.Config.put(:forge_worker, :something, B)
    assert Config.seam(:something, A) == B

    other = Task.async(fn -> Config.seam(:something, A) end)
    assert Task.await(other) == B, "a task the test started is the test's"
  end
end
