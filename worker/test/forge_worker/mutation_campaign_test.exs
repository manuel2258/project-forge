defmodule ForgeWorker.MutationCampaignTest do
  @moduledoc """
  **Why end to end.** The driver of the worker's mutation campaign (`test/mutations/worker.exs`):
  each entry is a `mix test` child with one line of the worker mutated in its VM, and what it shows is
  that the tests of that line fail without it. It has no test in a run that does not ask for the
  campaign (`FORGE_MUTATION=worker`, or `test/mutation.flag`), because it is slow and the gate must
  never run it (`docs/design/testing.md` § Mutation runner).
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeTest.Mutation.Campaign, area: "worker"
end
