defmodule ForgeWeb.UsagePanelTest do
  @moduledoc """
  The usage panel's reset line (`docs/design/capacity.md` § Two objects): when a window resets, as
  a clock time and a countdown a sentence carries.
  """

  use ForgeTest.Case, tier: :unit

  import Phoenix.LiveViewTest

  alias ForgeWeb.UsagePanel

  # A reset under a minute off is "in under a minute", never "in now" (r3 L3).
  test "a reset under a minute off is said in words" do
    now = ~U[2026-11-10 13:59:30Z]
    window = %{type: "five_hour", resets_at: ~U[2026-11-10 14:00:00Z], pace: nil}

    text =
      render_component(&UsagePanel.reset_line/1, window: window, now: now)
      |> Floki.parse_fragment!()
      |> Floki.text()
      |> String.replace(~r/\s+/, " ")

    assert text =~ "resets 14:00 · in under a minute"

    later = %{window | resets_at: ~U[2026-11-10 15:12:30Z]}
    html = render_component(&UsagePanel.reset_line/1, window: later, now: now)
    assert html =~ "resets 15:12 · in 1h 13m"
  end

  # The panel and `/usage` draw different sets — a project's pool, your own credentials — and each
  # says which, so their figures are not read as one moving (UX pass, D7).
  test "names the set its figures are of" do
    one = %{own: [%{}], others: %{count: 0}}
    pool = %{own: [%{}], others: %{count: 2}}

    assert UsagePanel.set_label(nil, one) == "your 1 credential"
    assert UsagePanel.set_label(nil, %{own: [], others: %{count: 0}}) == "your 0 credentials"
    assert UsagePanel.set_label(%{name: "game"}, pool) == "game's pool · 3 credentials"
  end

  # A figure with a line that has no share — an estimate with no window cost configured — is not
  # handed out: there is nothing to multiply (review fixes 7, L2).
  test "a line with no share is drawn as none, beside a figure" do
    assert [%{shown: "—"}, %{shown: "20%"}] =
             UsagePanel.shown([%{share: nil}, %{share: 0.2}], 0.5)
  end

  # A share is drawn against the whole track; an estimate past one window fills it and no more.
  test "a bar is its share of the track, at most all of it" do
    assert ForgeWeb.UsagePanel.bar(0.303) == 30.3
    assert ForgeWeb.UsagePanel.bar(1.7) == 100.0
    assert ForgeWeb.UsagePanel.bar(nil) == 0
  end

  describe "a credential's words (ticket 116)" do
    test "its state, as the pill says it" do
      now = ~U[2026-11-10 10:00:00Z]

      assert UsagePanel.state_text(:free, now) == "free"
      assert UsagePanel.state_text(:in_use, now) == "in use by another run"

      assert UsagePanel.state_text({:off, ["weekend-off", "night"]}, now) ==
               "off, by weekend-off, night"

      # Within the day a clock time; further off its day too.
      assert UsagePanel.state_text({:limited, ~U[2026-11-10 12:57:00Z]}, now) ==
               "limited until 12:57"

      assert UsagePanel.state_text({:limited, ~U[2026-11-12 12:57:00Z]}, now) ==
               "limited until Thu 12:57"
    end

    test "a pill is quiet when free and warns otherwise" do
      now = ~U[2026-11-10 10:00:00Z]
      free = render_component(&UsagePanel.state_pill/1, state: :free, now: now)
      busy = render_component(&UsagePanel.state_pill/1, state: :in_use, now: now)

      refute free =~ "usage-pill--warning"
      assert busy =~ "usage-pill--warning"
    end

    test "a window's reset is a clock for the hour and names its day for the week" do
      at = ~U[2026-11-11 16:41:00Z]

      assert UsagePanel.reset_clock("five_hour", at) == "16:41"
      assert UsagePanel.reset_clock("seven_day", at) == "Wed 16:41"
    end

    test "a window's own percent: limited is full, no figure is none, a figure is clamped" do
      assert UsagePanel.own_percent(%{limited: true, utilization: 0.2}) == 100
      assert UsagePanel.own_percent(%{limited: false, utilization: 0.456}) == 46
      assert UsagePanel.own_percent(%{limited: false, utilization: 1.7}) == 100
      assert UsagePanel.own_percent(%{limited: false, utilization: -0.2}) == 0
      assert UsagePanel.own_percent(%{limited: false, utilization: nil}) == nil
      assert UsagePanel.own_percent(nil) == nil
    end

    test "what a figure is over counts credentials and says it is weighted" do
      assert UsagePanel.reporting(%{reporting: 3, known: 4}) ==
               "3 of 4 credentials reporting · weighted by plan"

      assert UsagePanel.reporting(%{reporting: 1, known: 1}) ==
               "1 of 1 credential reporting · weighted by plan"
    end
  end
end
