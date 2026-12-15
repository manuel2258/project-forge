defmodule Forge.Credentials.PickTest do
  @moduledoc """
  The choice among a pool's credentials once priorities are known
  (`docs/design/credentials.md` § How a job picks): tiers, the fall-through, the tie-break inside a
  tier, a job keeping its credential and moving up and never sideways, and why nothing was free.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Credentials.Pick

  @reset ~U[2026-12-07 10:00:00Z]
  @later ~U[2026-12-08 10:00:00Z]

  defp candidate(id, opts) do
    Map.merge(
      %{id: id, order: 0, limited_until: nil, held?: false, priority: 0, used: 0, size: 1.0},
      Map.new(opts)
    )
  end

  defp chosen(candidates, kept \\ nil) do
    {:ok, %{id: id}} = Pick.choose(candidates, kept)
    id
  end

  describe "by priority" do
    test "the lowest priority wins whatever has been used" do
      pool = [
        candidate("big", priority: 0, used: 9_000_000, order: 0),
        candidate("small", priority: 5, used: 0, order: 1)
      ]

      assert chosen(pool) == "big"
    end

    test "a pool all at one priority takes the one that has used least, as before rules" do
      pool = [
        candidate("a", used: 300, order: 0),
        candidate("b", used: 100, order: 1),
        candidate("c", used: 200, order: 2)
      ]

      assert chosen(pool) == "b"
    end

    test "inside a tier the oldest takes a tie in what was used" do
      pool = [
        candidate("newer", used: 100, order: 1),
        candidate("older", used: 100, order: 0)
      ]

      # Listed newer first: it is `order`, not the place in the list, that says which is older.
      assert chosen(pool) == "older"
    end

    test "inside a tier the least used wins even against an older one" do
      pool = [candidate("older", used: 200, order: 0), candidate("newer", used: 100, order: 1)]
      assert chosen(pool) == "newer"
    end

    test "a lower tier is reached when the top one is limited" do
      pool = [
        candidate("top", priority: 0, limited_until: @reset),
        candidate("spare", priority: 3, order: 1)
      ]

      assert chosen(pool) == "spare"
    end

    test "a lower tier is reached when the top one is held" do
      pool = [
        candidate("top", priority: 0, held?: true),
        candidate("spare", priority: 3, order: 1)
      ]

      assert chosen(pool) == "spare"
    end

    test "a lower tier is reached when the top one is off" do
      pool = [candidate("top", priority: :off), candidate("spare", priority: 99, order: 1)]
      assert chosen(pool) == "spare"
    end
  end

  describe "for its size (ticket 116)" do
    test "a Max that has used four times a Pro's tokens is still the one with room" do
      pool = [
        candidate("pro", used: 100, size: 1.0, order: 0),
        candidate("max", used: 400, size: 5.0, order: 1)
      ]

      # 100 / 1 = 100 against 400 / 5 = 80.
      assert chosen(pool) == "max"
    end

    test "the order of the list changes nothing" do
      pool = [
        candidate("max", used: 400, size: 5.0, order: 1),
        candidate("pro", used: 100, size: 1.0, order: 0)
      ]

      assert chosen(pool) == "max"
    end

    test "equal sizes pick as the bare spend did" do
      pool = [
        candidate("a", used: 300, size: 2.0, order: 0),
        candidate("b", used: 100, size: 2.0, order: 1)
      ]

      assert chosen(pool) == "b"
    end

    test "equal spend for its size goes to the oldest" do
      pool = [
        candidate("newer-max", used: 500, size: 5.0, order: 1),
        candidate("older-pro", used: 100, size: 1.0, order: 0)
      ]

      assert chosen(pool) == "older-pro"
    end

    test "a size never lifts a credential over a better priority" do
      pool = [
        candidate("big", priority: 5, used: 0, size: 100.0, order: 0),
        candidate("small", priority: 0, used: 9_000_000, size: 1.0, order: 1)
      ]

      assert chosen(pool) == "small"
    end

    test "a kept credential is not left for one that is smaller for its size" do
      pool = [
        candidate("mine", used: 500, size: 1.0, order: 1),
        candidate("max", used: 0, size: 5.0, order: 0)
      ]

      assert chosen(pool, "mine") == "mine"
    end

    test "a fractional size divides as well" do
      pool = [
        candidate("team", used: 125, size: 1.25, order: 0),
        candidate("pro", used: 101, size: 1.0, order: 1)
      ]

      # 100.0 against 101.0.
      assert chosen(pool) == "team"
    end
  end

  describe "a job keeping its credential" do
    test "stays when a free one of the same priority has used less" do
      pool = [candidate("mine", used: 500), candidate("idle", used: 0, order: 1)]
      assert chosen(pool, "mine") == "mine"
    end

    test "stays on a lower tier's credential when nothing free is better" do
      pool = [
        candidate("top", priority: 0, limited_until: @reset),
        candidate("mine", priority: 2, order: 1)
      ]

      assert chosen(pool, "mine") == "mine"
    end

    test "moves up when a free credential has a better priority" do
      pool = [candidate("better", priority: 0), candidate("mine", priority: 4, order: 1)]
      assert chosen(pool, "mine") == "better"
    end

    test "never moves to a worse priority while it is free" do
      pool = [candidate("mine", priority: 0), candidate("worse", priority: 9, used: 0, order: 1)]
      assert chosen(pool, "mine") == "mine"
    end

    test "moves when its credential is off, though it was the best by number" do
      pool = [candidate("mine", priority: :off), candidate("other", priority: 7, order: 1)]
      assert chosen(pool, "mine") == "other"
    end

    test "moves when its credential is limited" do
      pool = [candidate("mine", limited_until: @reset), candidate("other", order: 1)]
      assert chosen(pool, "mine") == "other"
    end

    test "moves when its credential is held by another run" do
      pool = [candidate("mine", held?: true), candidate("other", order: 1)]
      assert chosen(pool, "mine") == "other"
    end

    test "a kept id that is no longer in the pool is ignored" do
      pool = [candidate("a", used: 5), candidate("b", used: 1, order: 1)]
      assert chosen(pool, "gone") == "b"
    end
  end

  describe "when nothing is free" do
    test "everything limited is the earliest reset" do
      pool = [
        candidate("a", limited_until: @later),
        candidate("b", limited_until: @reset, order: 1)
      ]

      assert Pick.choose(pool, nil) == {:limited, @reset}
    end

    test "everything off is off" do
      assert Pick.choose([candidate("a", priority: :off)], nil) == :off
    end

    test "limited beside off is both, with the earliest reset" do
      pool = [
        candidate("a", limited_until: @later),
        candidate("b", priority: :off, order: 1),
        candidate("c", limited_until: @reset, order: 2)
      ]

      assert Pick.choose(pool, nil) == {:limited_or_off, @reset}
    end

    test "only holds is held" do
      assert Pick.choose([candidate("a", held?: true), candidate("b", held?: true)], nil) == :held
    end

    test "off beside a hold is off: the hold is not named" do
      pool = [candidate("a", priority: :off), candidate("b", held?: true, order: 1)]
      assert Pick.choose(pool, nil) == :off
    end

    test "limited beside a hold is limited, as it was" do
      pool = [candidate("a", limited_until: @reset), candidate("b", held?: true, order: 1)]
      assert Pick.choose(pool, nil) == {:limited, @reset}
    end
  end
end
