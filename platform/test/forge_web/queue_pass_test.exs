defmodule ForgeWeb.QueuePassTest do
  @moduledoc """
  The pass's rules, without a page (`ForgeWeb.QueuePass`, `docs/design/ui.md` § The queue): Later
  goes to the end, deciding moves on, the end is reached, and the queue read again never moves
  what is already in the pass.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.QueuePass

  defp item(key, minutes \\ 0),
    do: %{key: key, since: DateTime.add(~U[2026-11-10 09:00:00Z], minutes, :minute)}

  defp pass(keys), do: QueuePass.new(Enum.map(keys, &item/1), & &1.key)
  defp merge(pass, items), do: QueuePass.merge(pass, items, & &1.key)
  defp asleep(key), do: item(key) |> Map.put(:snooze, %{until: nil})

  test "a new pass opens on the first item, and an empty one at the end" do
    assert pass(~w(a b)).current == "a"
    assert pass([]).current == nil
    assert QueuePass.position(pass(~w(a b))) == 1
    assert QueuePass.position(pass([])) == nil
  end

  test "Later sends the item to the end and shows the next one" do
    pass = QueuePass.later(pass(~w(a b c)))

    assert pass.order == ~w(b c a)
    assert pass.current == "b"
    assert QueuePass.position(pass) == 1
  end

  # What was left for later is not met again on the way, so pressing Later on everything ends the
  # pass rather than going round it for ever.
  test "Later on every item ends the pass, each left for later" do
    pass = pass(~w(a b)) |> QueuePass.later() |> QueuePass.later()

    assert pass.current == nil
    assert Enum.map(QueuePass.left(pass), & &1.key) == ~w(a b)
  end

  test "deciding keeps the item, decided, and shows the next undecided one" do
    pass = pass(~w(a b c)) |> QueuePass.jump("b") |> QueuePass.decide()

    assert pass.current == "c"
    assert pass.order == ~w(a b c)
    assert QueuePass.decided?(pass, "b")
    refute QueuePass.decided?(pass, "a")

    # Deciding the last one ends the pass, with what was skipped by the jump still left.
    pass = QueuePass.decide(pass)
    assert pass.current == nil
    assert Enum.map(QueuePass.left(pass), & &1.key) == ~w(a)
  end

  # Back to an earlier item from the list, deciding it moves on past what was decided since.
  test "deciding moves past what is already decided" do
    pass = pass(~w(a b c)) |> QueuePass.jump("b") |> QueuePass.decide() |> QueuePass.jump("a")

    assert QueuePass.decide(pass).current == "c"
  end

  test "deciding moves past what was left for later" do
    pass = pass(~w(a b c)) |> QueuePass.later() |> QueuePass.decide()

    assert pass.order == ~w(b c a)
    assert pass.current == "c"
    assert pass |> QueuePass.decide() |> Map.get(:current) == nil
  end

  test "a jump shows an item in the pass, or the end, and ignores anything else" do
    pass = pass(~w(a b))

    assert QueuePass.jump(pass, "b").current == "b"
    assert QueuePass.jump(pass, "end").current == nil
    assert QueuePass.jump(pass, "zzz") == pass
  end

  test "nothing happens at the end of the pass" do
    pass = QueuePass.jump(pass(~w(a)), "end")

    assert QueuePass.later(pass) == pass
    assert QueuePass.decide(pass) == pass
    assert QueuePass.current(pass) == nil
  end

  describe "the queue read again" do
    test "what arrives joins the end, and the item on screen stays" do
      pass = pass(~w(a b)) |> QueuePass.jump("b") |> merge([item("c"), item("a"), item("b")])

      assert pass.order == ~w(a b c)
      assert pass.current == "b"
    end

    # Answered on another device while on screen: still drawn, marked gone, until the person
    # moves on — and then it leaves.
    test "the item on screen stays when it stops waiting, marked gone" do
      pass = pass(~w(a b)) |> merge([item("b")])

      assert pass.order == ~w(a b)
      assert QueuePass.current(pass).gone

      # Moving on is when it goes — by Later, or by a jump.
      assert pass |> QueuePass.later() |> Map.get(:order) == ~w(b)
      assert pass |> QueuePass.jump("b") |> Map.get(:order) == ~w(b)
      assert pass |> QueuePass.jump("a") |> Map.get(:order) == ~w(a b)
      # Drawn, but no longer waiting: not among what is left.
      assert pass |> QueuePass.left() |> Enum.map(& &1.key) == ~w(b)
    end

    # Decided, it stopped waiting and is marked gone; visited again from the list, moving on from
    # it does not take it out of the pass.
    test "a decided item that stopped waiting stays when the person moves on from it" do
      pass = pass(~w(a b)) |> QueuePass.decide() |> merge([item("b")])
      assert pass.items["a"].gone

      pass = pass |> QueuePass.jump("a") |> QueuePass.jump("b")
      assert pass.order == ~w(a b)
      assert QueuePass.decided?(pass, "a")
    end

    test "an item that stops waiting off screen leaves, and a decided one stays" do
      pass = pass(~w(a b c)) |> QueuePass.decide() |> merge([item("b")])

      assert pass.order == ~w(a b)
      assert pass.current == "b"
      assert QueuePass.decided?(pass, "a")
      assert QueuePass.left(pass) |> Enum.map(& &1.key) == ~w(b)
    end

    test "a decided item waiting again since later is a new interruption, at the end" do
      pass = pass(~w(a b)) |> QueuePass.decide() |> merge([item("a", 5), item("b")])

      assert pass.order == ~w(b a)
      refute QueuePass.decided?(pass, "a")

      # Waiting since the same moment is the one decided, read before it went.
      same = pass(~w(a b)) |> QueuePass.decide() |> merge([item("a"), item("b")])
      assert QueuePass.decided?(same, "a")
      assert same.order == ~w(a b)
    end

    test "at the end of the pass, what arrives is shown" do
      pass = pass(~w(a)) |> QueuePass.decide() |> merge([item("z")])

      assert pass.current == "z"
      assert pass.order == ~w(a z)
    end
  end

  describe "snoozing (docs/design/ui.md § Snoozing)" do
    test "dropping the item on screen moves on and leaves it out of the pass altogether" do
      pass = pass(~w(a b c)) |> QueuePass.decide() |> QueuePass.drop()

      assert pass.current == "c"
      assert pass.order == ~w(a c)
      refute QueuePass.decided?(pass, "b")
      assert pass.items |> Map.keys() |> Enum.sort() == ~w(a c)
    end

    test "dropping the last item ends the pass, and with nothing on screen changes nothing" do
      assert QueuePass.drop(pass(~w(a))).current == nil
      assert QueuePass.drop(pass([])) == pass([])
    end

    test "an item left for later and then snoozed is in no set" do
      pass = pass(~w(a b)) |> QueuePass.later() |> QueuePass.jump("a") |> QueuePass.drop()

      assert pass.order == ~w(b)
      refute MapSet.member?(pass.later, "a")
    end

    test "an item snoozed elsewhere leaves the pass, and one on screen stays drawn, marked" do
      pass = pass(~w(a b c))

      # Off screen: it simply leaves.
      assert QueuePass.merge(pass, [item("a"), item("b")], [asleep("c")], & &1.key).order ==
               ~w(a b)

      # On screen: kept and redrawn from the snoozed copy, not marked gone.
      merged = QueuePass.merge(pass, [item("b"), item("c")], [asleep("a")], & &1.key)
      assert merged.order == ~w(a b c)
      assert %{snooze: _} = QueuePass.current(merged)
      refute Map.has_key?(QueuePass.current(merged), :gone)

      # Moving on from it takes it out of the pass, and it is not counted as left.
      moved = QueuePass.jump(merged, "b")
      assert moved.order == ~w(b c)
      assert Enum.map(QueuePass.left(merged), & &1.key) == ~w(b c)
    end

    test "a snooze that ended arrives at the end like anything new" do
      pass = pass(~w(a b)) |> QueuePass.drop()
      merged = QueuePass.merge(pass, [item("a"), item("b")], [], & &1.key)

      assert merged.order == ~w(b a)
      assert merged.current == "b"
    end

    test "a snoozed item opened aside has no place in the pass" do
      pass = pass(~w(a b)) |> QueuePass.aside(asleep("z"), "z")

      assert pass.current == "z"
      assert pass.order == ~w(a b)
      assert QueuePass.position(pass) == nil
      assert QueuePass.current(pass).key == "z"

      # Read again, it is kept for as long as it is on screen, and it stays out of the order.
      merged = QueuePass.merge(pass, [item("a"), item("b")], [asleep("z")], & &1.key)
      assert merged.current == "z"
      assert merged.order == ~w(a b)
      assert QueuePass.current(merged).key == "z"

      # Skip goes on with the first item still to meet, never into the order; jumping away forgets it.
      assert QueuePass.later(pass).current == "a"
      assert QueuePass.later(pass).order == ~w(a b)
      refute Map.has_key?(QueuePass.later(pass).items, "z")
      moved = QueuePass.jump(pass, "a")
      assert moved.current == "a"
      refute Map.has_key?(moved.items, "z")
    end

    test "moving on from an item opened aside shows what the pass still has to show, or the end" do
      # Mid-pass: a is decided, b is left for later, c is still to meet.
      mid =
        pass(~w(a b c))
        |> QueuePass.decide()
        |> QueuePass.later()
        |> QueuePass.aside(asleep("z"), "z")

      assert QueuePass.later(mid).current == "c"
      assert QueuePass.decide(mid).current == "c"
      assert QueuePass.drop(mid).current == "c"

      # Nothing left to meet: the end.
      done = pass(~w(a)) |> QueuePass.decide() |> QueuePass.aside(asleep("z"), "z")
      assert QueuePass.later(done).current == nil
    end

    test "bringing an item opened aside back puts it at the end of the pass" do
      pass = pass(~w(a)) |> QueuePass.aside(asleep("z"), "z")
      merged = QueuePass.merge(pass, [item("a"), item("z")], [], & &1.key)

      assert merged.order == ~w(a z)
      assert merged.current == "z"
    end
  end

  describe "several items left for later at once" do
    test "go to the end, and the first other one shows" do
      moved = pass(~w(a b c d)) |> QueuePass.later_all(~w(a c))

      assert moved.order == ~w(b d a c)
      assert moved.current == "b"
      # None of them is met again on the way.
      assert moved |> QueuePass.decide() |> QueuePass.decide() |> Map.fetch!(:current) == nil
    end

    test "leave the one on screen where it is when it is not among them" do
      moved = pass(~w(a b c)) |> QueuePass.later_all(~w(c b))

      assert moved.order == ~w(a b c)
      assert moved.current == "a"
      assert QueuePass.decide(moved).current == nil
    end
  end
end
