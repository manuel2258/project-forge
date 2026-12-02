defmodule Forge.MutationCampaignTest do
  @moduledoc """
  **Why end to end.** The driver of the platform's mutation campaign (`test/mutations/platform.exs`):
  each entry is a `mix test` child with one line of the platform's source or test support mutated in
  its VM, and what it shows is that the tests of that line fail without it. It has no test in a run
  that does not ask for the campaign (`FORGE_MUTATION=platform`, or `test/mutation.flag`), because it
  is slow and the gate must never run it (`docs/design/testing.md` § Mutation runner).
  """

  use Forge.Case, tier: :e2e
  use ForgeTest.Mutation.Campaign, area: "platform"
end
