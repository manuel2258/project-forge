defmodule ForgeWorker.FollowedTest do
  @moduledoc """
  Every dynamic supervisor the worker's application starts is one the guard follows
  (`ForgeWorker.Followed`): a job started under one that is not on the list would run its git and
  its harness where no test's tier is checked (`docs/design/testing.md` § The guard).
  """

  use ForgeTest.Case, tier: :unit

  test "every named dynamic supervisor of the application is followed" do
    assert ForgeTest.Guard.unfollowed(
             ForgeWorker.Supervisor,
             ["ForgeWorker"],
             ForgeWorker.Followed.supervisors()
           ) == []
  end

  test "the walk finds the supervisors the application starts" do
    assert ForgeTest.Guard.unfollowed(ForgeWorker.Supervisor, ["ForgeWorker"], []) ==
             Enum.sort(ForgeWorker.Followed.supervisors())
  end
end
