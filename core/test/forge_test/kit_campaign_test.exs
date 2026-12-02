defmodule ForgeTest.KitCampaignTest do
  @moduledoc """
  **Why end to end.** The driver of the kit's mutation campaign (`test/mutations/kit.exs`): each
  entry is a `mix test` child with the kit's source mutated in its VM, and what it shows is that the
  tests of the kit fail when a guard is taken out. It has no test in a run that does not ask for the
  campaign (`FORGE_MUTATION=kit`, or `test/mutation.flag`), because it is slow and the gate must
  never run it (`docs/design/testing.md` § Mutation runner).
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeTest.Mutation.Campaign, area: "kit"
end
