defmodule Forge.Git.MemoryContractTest do
  @moduledoc """
  `Forge.Git.BackendContract` over `Forge.Git.Memory`, in the unit tier: no process and no disk.
  `Forge.Git.CliContractTest` runs the same suite over git itself.
  """

  use Forge.Case, tier: :unit
  use Forge.Git.BackendContract
end
