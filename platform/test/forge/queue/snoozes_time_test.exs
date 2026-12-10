defmodule Forge.Queue.SnoozesTimeTest do
  @moduledoc """
  The one place a snooze's time is checked (`Forge.Queue.Snoozes.parse/3`, `docs/design/ui.md`
  § Snoozing): the device reads the named times and sends one moment, and the server decides
  whether it is a real one in the future. The mutation aimed at it is `>` for `>=`.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Queue.{Snooze, Snoozes}

  @now ~U[2026-12-09 12:00:00Z]

  test "each of the six choices is read" do
    for choice <- Snooze.choices() do
      name = Atom.to_string(choice)
      until = if choice == :forever, do: nil, else: "2026-12-09T13:00:00Z"
      assert {:ok, ^choice, expected} = Snoozes.parse(name, until, @now)
      assert expected == if(choice == :forever, do: nil, else: ~U[2026-12-09 13:00:00Z])
    end
  end

  test "now and the past are refused, a second after now is not" do
    assert {:error, :bad_time} = Snoozes.parse("picked", "2026-12-09T12:00:00Z", @now)
    assert {:error, :bad_time} = Snoozes.parse("picked", "2026-12-09T11:59:59Z", @now)

    assert {:ok, :picked, ~U[2026-12-09 12:00:01Z]} =
             Snoozes.parse("picked", "2026-12-09T12:00:01Z", @now)
  end

  test "garbage, a missing time and a time that is not text are refused" do
    for bad <- ["tomorrow", "", "2026-12-09", "2026-13-40T00:00:00Z", nil, 12, %{}, ["x"]] do
      assert {:error, :bad_time} = Snoozes.parse("hour", bad, @now)
    end
  end

  test "a name outside the six is refused whatever the time" do
    for bad <- ["", "week", "HOUR", nil, 1, :hour] do
      assert {:error, :bad_choice} = Snoozes.parse(bad, "2030-01-01T00:00:00Z", @now)
    end
  end

  test "there is no upper limit, and an offset is normalised to UTC" do
    assert {:ok, :picked, ~U[9999-12-31 23:00:00Z]} =
             Snoozes.parse("picked", "9999-12-31T23:00:00Z", @now)

    assert {:ok, :picked, ~U[2026-12-09 13:00:00Z]} =
             Snoozes.parse("picked", "2026-12-09T15:00:00+02:00", @now)
  end

  test "until I bring it back ignores whatever time came with it" do
    assert {:ok, :forever, nil} = Snoozes.parse("forever", "garbage", @now)
    assert {:ok, :forever, nil} = Snoozes.parse("forever", nil, @now)
  end

  test "a snooze is active while it has no end or an end after now" do
    assert Snooze.active?(%Snooze{until: nil}, @now)
    assert Snooze.active?(%Snooze{until: ~U[2026-12-09 12:00:01Z]}, @now)
    refute Snooze.active?(%Snooze{until: @now}, @now)
    refute Snooze.active?(%Snooze{until: ~U[2026-12-09 11:00:00Z]}, @now)
  end

  test "each refusal has its words" do
    assert Snoozes.explain(:not_waiting) == "It is no longer waiting on you."
    assert Snoozes.explain(:bad_time) == "Pick a date and time in the future."
    assert Snoozes.explain(:not_snoozed) == "It is not snoozed any more."
  end
end
