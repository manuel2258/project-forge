defmodule ForgeWorker.Volume.BtrfsContractTest do
  @moduledoc """
  `ForgeWorker.VolumeContract`, both blocks, over `Volume.Btrfs`.

  **Why end to end.** `btrfs` itself, on a real subvolume. **It runs only where a subvolume can be
  made under the temporary directory** (the worker image's root is btrfs; a development machine's
  may not be), decided when the module compiles, and says why when it does not: this is the one
  place a fake's contract does not run in the gate against the real thing it describes
  (`docs/design/testing.md` § Seams).
  """

  use ForgeTest.Case, tier: :e2e

  # Whether a subvolume can be made, and removed, here. A probe that left one behind is not a pass.
  probe = Path.join(System.tmp_dir!(), "forge-btrfs-probe-#{System.pid()}")

  @btrfs? (case System.find_executable("btrfs") &&
                  System.cmd("btrfs", ["subvolume", "create", probe], stderr_to_stdout: true) do
             {_out, 0} ->
               System.cmd("btrfs", ["subvolume", "delete", probe], stderr_to_stdout: true)
               File.rm_rf(probe)
               true

             _no_btrfs_or_refused ->
               false
           end)

  if @btrfs? do
    use ForgeWorker.VolumeContract, impl: ForgeWorker.Volume.Btrfs, strict: true
  else
    @tag skip: "no btrfs subvolume can be made under #{System.tmp_dir!()} on this machine"
    test "the contract of a volume, over btrfs" do
      flunk("skipped")
    end
  end
end
