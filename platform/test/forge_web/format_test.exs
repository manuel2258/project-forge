defmodule ForgeWeb.FormatTest do
  @moduledoc """
  The relative age on every queue row and every chat row.

  It is one `case` of four clauses and the unit is only implied by the letter after the number, so
  a clause that divides by the wrong constant produces a figure that is still short, still plausible
  and still monotonic — `90m` for an hour and a half reads as fine, and so does `1h` for ninety
  seconds. Nothing downstream can catch it: the queue's sort key is the timestamp, not this. So
  each boundary is pinned here with a duration whose answer is different in every clause.
  """

  use ForgeTest.Case, tier: :unit

  # A unit test reads no environment (`docs/design/testing.md`): the size of a window, which
  # `windows/1` divides by, is set here for this test and is what `config/config.exs` says.
  setup do
    ForgeTest.Config.put(:forge, :capacity, window_tokens: 1_000_000)
    :ok
  end

  alias ForgeWeb.Format

  defp ago(seconds) do
    now = ~U[2026-09-15 12:00:00Z]
    Format.ago(DateTime.add(now, -seconds, :second), now)
  end

  # `docs/design/ui.md`: the waiting figure is the queue's sort key made visible, set large and
  # right-aligned so the age of the whole queue reads down one edge. A column of figures in
  # inconsistent units is worse than no column.
  test "each unit covers its own span" do
    # Seconds are "now", because a queue item that has just arrived does not need a number
    # ticking on it.
    assert ago(0) == "now"
    assert ago(59) == "now"

    assert ago(60) == "1m"
    assert ago(90) == "1m"
    assert ago(59 * 60) == "59m"

    assert ago(3_600) == "1h"
    assert ago(90 * 60) == "1h"
    assert ago(23 * 3_600) == "23h"

    assert ago(86_400) == "1d"
    assert ago(30 * 3_600) == "1d"
    assert ago(3 * 86_400) == "3d"
  end

  # The phrase a sentence carries: "now" read with " ago" after it was "now ago" on the merge queue
  # and Docs (`7b`, `6a`), so every "… ago" is this one function.
  test "the phrase is just now under a minute and an age ago after it" do
    now = ~U[2026-11-10 12:00:00Z]
    assert Format.ago_phrase(DateTime.add(now, -59, :second), now) == "just now"
    assert Format.ago_phrase(DateTime.add(now, -60, :second), now) == "1m ago"
    assert Format.ago_phrase(DateTime.add(now, -3 * 86_400, :second), now) == "3d ago"
  end

  # A duration after the word for it, and a countdown after "in": neither says `now` inside a
  # sentence — "stuck now", "suspended now", "resets in now" (r3 L3).
  test "a duration is <1m under a minute, and a countdown in under a minute" do
    now = ~U[2026-11-10 12:00:00Z]
    assert Format.lasted(DateTime.add(now, -59, :second), now) == "<1m"
    assert Format.lasted(DateTime.add(now, -60, :second), now) == "1m"
    assert Format.lasted(~N[2026-11-10 09:00:00], now) == "3h"
    assert Format.until_phrase(DateTime.add(now, 59, :second), now) == "in under a minute"
    assert Format.until_phrase(DateTime.add(now, 72 * 60, :second), now) == "in 1h 12m"
  end

  # `inserted_at` on a schema without a timezone is a `NaiveDateTime`, and every row this figure
  # is drawn on hands it one. Read as anything other than UTC it is hours out.
  test "a naive timestamp is read as UTC" do
    now = ~U[2026-09-15 12:00:00Z]

    assert Format.ago(~N[2026-09-15 09:00:00], now) == "3h"
  end

  # The countdown to a window's reset, `docs/design/capacity.md`'s `1h 12m`. Each span pinned with
  # a duration whose answer differs in every clause, for the reason the moduledoc gives.
  test "a countdown is minutes, then hours and minutes, then days and hours" do
    now = ~U[2026-09-15 12:00:00Z]
    until = &Format.until(DateTime.add(now, &1, :second), now)

    assert until.(-5) == "now"
    assert until.(59) == "now"
    assert until.(60) == "1m"
    assert until.(59 * 60 + 59) == "59m"
    assert until.(3_600) == "1h 0m"
    assert until.(72 * 60) == "1h 12m"
    assert until.(23 * 3_600 + 59 * 60) == "23h 59m"
    assert until.(86_400) == "1d 0h"
    assert until.(2 * 86_400 + 3 * 3_600 + 59) == "2d 3h"
  end

  # A job that never started has no started_at, and the column simply has nothing in it rather
  # than an age counted from the epoch.
  test "nothing is not a time" do
    assert Format.ago(nil, ~U[2026-09-15 12:00:00Z]) == nil
  end

  describe "counted/2" do
    # `1 turns` was drawn on the job page and on a step's job rows (UX pass, B19).
    test "puts the noun in the plural but for one" do
      assert Format.counted(1, "turn") == "1 turn"
      assert Format.counted(3, "turn") == "3 turns"
      assert Format.counted(0, "job") == "0 jobs"
      assert Format.counted(nil, "turn") == "0 turns"
    end
  end

  describe "allowance/2" do
    # The figure in force, and from what it was raised (ticket 58).
    test "is the workflow's cap, or the raised figure and the workflow's it was raised from" do
      cap = 100_000_000
      ticket = %Forge.Tickets.Ticket{cap_raise: 0}

      workflow = %ForgeCore.Workflow{
        initial: "a",
        states: %{},
        transitions: [],
        limits: %{ticket_tokens: cap}
      }

      assert Format.allowance(ticket, workflow) == Format.windows(cap)

      raised = %{ticket | cap_raise: 20_000_000}

      assert Format.allowance(raised, workflow) ==
               Format.windows(cap + 20_000_000) <> " · raised from " <> Format.windows(cap)
    end
  end

  describe "spent/1" do
    # A row leaves a zero out rather than print `0 windows` (UX pass, A11).
    test "is the windows used, and nothing for nothing used" do
      assert Format.spent(300_000) == Format.windows(300_000)
      assert Format.spent(300_000) != nil
      assert Format.spent(0) == nil
      assert Format.spent(0.0) == nil
      assert Format.spent(nil) == nil
    end
  end

  describe "who acted, through a token" do
    @person %{"kind" => "user", "id" => "u1"}
    @via %{"kind" => "user", "id" => "u1", "via" => %{"id" => "t1", "name" => "ci-reader"}}

    test "a project's token is `API · name`; a person is nobody to name" do
      assert Format.author(%{"kind" => "api", "name" => "bot"}) == "API · bot"
      assert Format.author(@person) == nil
    end

    test "a person through a token says via, with their address when it is known" do
      assert Format.via(@via) == "via token ci-reader"
      assert Format.via(@person) == nil
      assert Format.author(@via) == "via token ci-reader"

      assert Format.author(@via, %{"u1" => "ana@example.com"}) ==
               "ana@example.com · via token ci-reader"

      assert Format.author(@via, %{}) == "via token ci-reader"
      assert Format.author(@person, %{"u1" => "ana@example.com"}) == "ana@example.com"
    end

    test "with_via adds it after any words, and only when there is one" do
      assert Format.with_via("you", @via) == "you · via token ci-reader"
      assert Format.with_via("you", @person) == "you"
    end
  end
end
