defmodule ForgeWorker.Volume.MemoryContractTest do
  @moduledoc """
  `ForgeWorker.VolumeContract` over `ForgeWorker.Volume.Memory`, in the unit tier: no process but
  its register, and files in the test's own directory. `CopyContractTest` and `BtrfsContractTest`
  run the same suite over the real implementations.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Volume.Memory

  setup do
    Memory.install()
    :ok
  end

  use ForgeWorker.VolumeContract, impl: ForgeWorker.Volume.Memory, strict: true
end
