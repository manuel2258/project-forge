defmodule ForgeWorker.Checkout.MemoryContractTest do
  @moduledoc """
  `ForgeWorker.CheckoutContract` over `ForgeWorker.Checkout.Memory`, in the unit tier: a store and
  files in the test's own directory, and no git. `GitContractTest` runs the same suite over git.
  """

  use ForgeTest.Case, tier: :unit

  setup do
    ForgeWorker.Checkout.Memory.install()
    :ok
  end

  use ForgeWorker.CheckoutContract
end
