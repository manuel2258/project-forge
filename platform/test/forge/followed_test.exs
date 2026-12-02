defmodule Forge.FollowedTest do
  @moduledoc """
  Every dynamic supervisor the platform's application starts is one the guard follows
  (`Forge.Followed`): a task such as `Forge.Git.Tokens.touch/1` started under one that is not on the
  list would run where no test's tier is checked (`docs/design/testing.md` § The guard).
  """

  use Forge.Case, tier: :unit

  test "every named dynamic supervisor of the application is followed" do
    assert ForgeTest.Guard.unfollowed(Forge.Supervisor, ["Forge"], Forge.Followed.supervisors()) ==
             []
  end

  test "the walk finds the supervisors the application starts" do
    assert ForgeTest.Guard.unfollowed(Forge.Supervisor, ["Forge"], []) ==
             Enum.sort(Forge.Followed.supervisors())
  end
end
