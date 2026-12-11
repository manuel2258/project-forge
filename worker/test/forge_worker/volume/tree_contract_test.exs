defmodule ForgeWorker.Volume.TreeContractTest do
  @moduledoc """
  `ForgeWorker.VolumeContract`, the block every implementation passes, over `Volume.Tree`, which
  is what a Windows machine copies with.

  **Why end to end.** `Volume.Tree` copies a real directory with `File` calls: the contract is
  about the modes and links it leaves on a disk, which no stand-in has. It is not held to the strict
  block, as `Volume.Copy` is not (a plain directory is copied like any other).
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeWorker.VolumeContract, impl: ForgeWorker.Volume.Tree, strict: false
end
