defmodule Forge.Followed do
  @moduledoc """
  The supervisors the platform starts work under on a test's behalf, which the guard traces
  (`ForgeTest.start/1`'s `follow:`): a task such as `Forge.Git.Tokens.touch/1` is a child of
  `Forge.TaskSupervisor`, not of the test that caused it (`docs/design/testing.md` § The guard).
  `Forge.FollowedTest` fails for a dynamic supervisor of the application that is not here.
  """

  def supervisors, do: [Forge.TaskSupervisor]
end
