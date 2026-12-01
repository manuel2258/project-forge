defmodule Forge.ImageBuilds.RunnerTest do
  @moduledoc """
  When the image-build runner wakes next (`docs/design/provisioning.md` § Putting the release's
  image into an account): the choice between the ten-second tick, the slow pass for a builder that
  may be left, and sleeping is a pure function, tested here alone; the tick that uses it is
  `image_builds_left_test.exs`.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.ImageBuilds.Runner

  test "ticks fast while a build runs, whatever else is pending" do
    assert Runner.next_wake(1, false) == Runner.tick_ms()
    assert Runner.next_wake(3, true) == Runner.tick_ms()
  end

  test "comes back slowly while only a builder may be left" do
    assert Runner.next_wake(0, true) == Runner.tidy_ms()
    assert Runner.tidy_ms() > Runner.tick_ms()
  end

  test "sleeps when there is nothing running and nothing left" do
    assert Runner.next_wake(0, false) == nil
  end

  test "the builders left are asked for at the start and a full interval after the last time" do
    assert Runner.tidy_due?(nil, 0)
    refute Runner.tidy_due?(1_000, 1_000 + Runner.tidy_ms() - 1)
    assert Runner.tidy_due?(1_000, 1_000 + Runner.tidy_ms())
  end
end
