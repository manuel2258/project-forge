defmodule ForgeWorker.Followed do
  @moduledoc """
  The supervisors the worker starts work under on a test's behalf, which the guard traces
  (`ForgeTest.start/1`'s `follow:`): a job is a child of one of them, not of its test, and its git
  and its harness would be invisible to the guard otherwise (`docs/design/testing.md` § The guard).
  `ForgeWorker.FollowedTest` fails for a dynamic supervisor of the application that is not here.
  """

  def supervisors,
    do: [ForgeWorker.Job.Supervisor, ForgeWorker.TaskSupervisor, ForgeWorker.Explore.Tasks]
end
