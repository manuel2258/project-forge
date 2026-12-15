defmodule Forge.Credentials.PlansTest do
  @moduledoc """
  The one table of what a plan counts as, and the words that say it
  (`docs/design/credentials.md` § A credential's plan, ticket 116).
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Credentials.Plans

  defp on(plan, five \\ nil, week \\ nil),
    do: %{weight_plan: plan, weight_five_hour: five, weight_weekly: week}

  describe "weights" do
    test "each plan counts as its row of the table, five-hour then weekly" do
      for {plan, five, week} <- [
            {"pro", 1.0, 1.0},
            {"max", 5.0, 5.0},
            {"ultra", 10.0, 10.0},
            {"team_standard", 1.25, 1.25},
            {"team_premium", 6.25, 6.25}
          ] do
        assert Plans.weights(on(plan)) == %{"five_hour" => five, "seven_day" => week}, plan
      end
    end

    test "not set counts as Pro, which is what keeps a pool with no plan drawing the plain mean" do
      assert Plans.weights(on(nil)) == %{"five_hour" => 1.0, "seven_day" => 1.0}
      assert Plans.size(on(nil)) == 1.0
    end

    test "a plan this release does not know counts as Pro rather than raising" do
      assert Plans.weights(on("platinum")) == %{"five_hour" => 1.0, "seven_day" => 1.0}
    end

    test "custom counts as the owner's own two numbers, from decimals" do
      credential = on("custom", Decimal.new("2.50"), Decimal.new("0.5"))
      assert Plans.weights(credential) == %{"five_hour" => 2.5, "seven_day" => 0.5}
      assert Plans.size(credential) == 2.5
    end

    test "the pick's size is the five-hour weight, not the weekly one" do
      assert Plans.size(on("custom", Decimal.new(2), Decimal.new(40))) == 2.0
    end
  end

  describe "what a select offers" do
    test "Claude Code offers not set and all six plans" do
      assert Plans.offered("claude_code") ==
               [nil, "pro", "max", "ultra", "team_standard", "team_premium", "custom"]
    end

    test "Codex offers not set and Custom only" do
      assert Plans.offered("codex") == [nil, "custom"]
    end
  end

  describe "words" do
    test "a plan as an option and as a chip" do
      assert Plans.label(nil) == "not set (counts as Pro)"
      assert Plans.label("team_premium") == "Team Premium"
      assert Plans.chip_label(nil) == "plan not set"
      assert Plans.chip_label("max") == "Max"
    end

    test "a plan this release does not know is worded as not set, as it is counted" do
      assert Plans.label("platinum") == Plans.label(nil)
      assert Plans.chip_label("platinum") == "plan not set"
    end

    test "a weight drops a trailing zero and keeps two decimals" do
      assert Plans.format(5) == "5"
      assert Plans.format(1.25) == "1.25"
      assert Plans.format(0.5) == "0.5"
      assert Plans.format(Decimal.new("6.25")) == "6.25"
      assert Plans.format(Decimal.new("10.00")) == "10"
    end

    test "the chip's weights, and Pro's wording for not set" do
      assert Plans.weights_text(on("max")) == "5× · 5×"
      assert Plans.weights_text(on("team_premium")) == "6.25× · 6.25×"
      assert Plans.weights_text(on(nil)) == "counts as Pro"
      assert Plans.weights_text(on("custom", Decimal.new(2), Decimal.new(3))) == "2× · 3×"
    end

    test "the settings row says what it counts as, against Pro" do
      assert Plans.counts_text(on(nil)) ==
               "counts 1× on the 5h line and 1× on the week, against Pro"

      assert Plans.counts_text(on("team_standard")) ==
               "counts 1.25× on the 5h line and 1.25× on the week, against Pro"
    end
  end

  describe "describe" do
    test "is the plan and the weights as strings, nil unless custom" do
      assert Plans.describe(on("max")) == %{"plan" => "max", "five_hour" => nil, "weekly" => nil}

      assert Plans.describe(on("custom", Decimal.new("2.50"), Decimal.new("3"))) ==
               %{"plan" => "custom", "five_hour" => "2.5", "weekly" => "3"}

      assert Plans.describe(on(nil)) == %{"plan" => nil, "five_hour" => nil, "weekly" => nil}
    end
  end
end
