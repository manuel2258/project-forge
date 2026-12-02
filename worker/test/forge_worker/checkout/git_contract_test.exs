defmodule ForgeWorker.Checkout.GitContractTest do
  @moduledoc """
  `ForgeWorker.CheckoutContract` over `ForgeWorker.Checkout.Git`.

  **Why end to end.** Real git and git-lfs: the contract is about what a clone, a fetch, a reset, a
  `--force-with-lease` push and `status --ignored` do to a real tree and a real remote.
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeWorker.CheckoutContract
end
