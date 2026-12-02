defmodule ForgeWorker.Job.ProcPortContractTest do
  @moduledoc """
  `ForgeWorker.Job.ProcContract` over `ForgeWorker.Job.Proc.Port`.

  **Why end to end.** A real `sh`, a real port and real signals: the contract is about what a program
  that is started really sees and does.
  """

  use ForgeTest.Case, tier: :e2e
  use ForgeWorker.Job.ProcContract, impl: ForgeWorker.Job.Proc.Port, real: true
end
