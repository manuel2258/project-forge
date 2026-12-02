defmodule ForgeWorker.Volume.CopyContractTest do
  @moduledoc """
  `ForgeWorker.VolumeContract`, the block every implementation passes, over `Volume.Copy`.

  **Why end to end.** `Volume.Copy` is `cp -a` and `rm -rf` on a real directory: the contract is
  about what those leave on a disk. It is not held to the strict block (`cp -a` copies a plain
  directory).
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeWorker.VolumeContract, impl: ForgeWorker.Volume.Copy, strict: false
end
