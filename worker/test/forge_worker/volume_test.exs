defmodule ForgeWorker.VolumeTest do
  @moduledoc """
  The volume layer, as far as a machine without btrfs can check it: `Volume.Copy`, which is
  correct without the sharing, and the argv `Volume.Btrfs` builds. That a snapshot costs nothing
  until it is written to is btrfs's claim, not this suite's — M2 measured it
  (`docs/measurements.md`) and the worker image is where it is in force.

  `Volume.Copy`'s copy of a real tree, which is the machine's own `cp`, is
  `ForgeWorker.VolumeE2ETest`.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeWorker.Volume

  @tag :tmp_dir
  test "deleting something that is not there is not a failure", %{tmp_dir: tmp_dir} do
    assert :ok = Volume.Copy.delete(Path.join(tmp_dir, "never-existed"))
  end

  @tag :tmp_dir
  test "recreate leaves an empty volume whatever was there", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "half-fetched")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "partial.tar"), "half a seed")

    assert :ok = Volume.recreate(Volume.Copy, path)
    assert File.ls!(path) == []
  end

  test "the default is the one a machine without btrfs can run" do
    assert Volume.impl() == Volume.Copy
  end
end
