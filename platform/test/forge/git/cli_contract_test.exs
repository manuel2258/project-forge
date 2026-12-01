defmodule Forge.Git.CliContractTest do
  @moduledoc """
  `Forge.Git.BackendContract` over `Forge.Git.Cli`, git on the machine.

  **Why end to end.** This is the other half of the contract: the in-memory implementation
  (`Forge.Git.MemoryContractTest`, the unit tier) answers what it answers *because* this suite shows
  git answering the same. Without it the fake could drift from git and nothing would fail. Only a
  real `git` can say what git says.
  """

  use Forge.Case, tier: :e2e
  use Forge.Git.BackendContract
end
