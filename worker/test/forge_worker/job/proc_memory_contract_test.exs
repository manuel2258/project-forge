defmodule ForgeWorker.Job.ProcMemoryContractTest do
  @moduledoc """
  `ForgeWorker.Job.ProcContract` over `ForgeWorker.Job.Proc.Memory`, in the unit tier: an Elixir
  process for each program. `ProcPortContractTest` runs the same suite over a real shell.
  """

  use ForgeTest.Case, tier: :unit
  use ForgeWorker.Job.ProcContract, impl: ForgeWorker.Job.Proc.Memory
end
