defmodule ForgeCore.RateLimitTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.RateLimit

  @now ~U[2026-12-07 12:00:00Z]
  @ahead DateTime.to_unix(~U[2026-12-07 14:00:00Z])
  @behind DateTime.to_unix(~U[2026-12-07 10:00:00Z])

  describe "blocks?/1" do
    test "a status blocks unless it begins allowed" do
      assert RateLimit.blocks?("rejected")
      assert RateLimit.blocks?("blocked")
      refute RateLimit.blocks?("allowed")
      refute RateLimit.blocks?("allowed_warning")
    end

    test "something that is not a status blocks nothing" do
      refute RateLimit.blocks?(nil)
      refute RateLimit.blocks?(5)
    end
  end

  describe "blocks_until/2" do
    test "a blocking report blocks until its reset" do
      report = %{"status" => "rejected", "resets_at" => @ahead}
      assert RateLimit.blocks_until(report, @now) == ~U[2026-12-07 14:00:00Z]
    end

    test "an allowed report blocks nothing, whatever its reset" do
      assert RateLimit.blocks_until(%{"status" => "allowed", "resets_at" => @ahead}, @now) == nil

      assert RateLimit.blocks_until(%{"status" => "allowed_warning", "resets_at" => @ahead}, @now) ==
               nil
    end

    test "a report with no reset, or one in the past, blocks nothing" do
      assert RateLimit.blocks_until(%{"status" => "rejected"}, @now) == nil

      assert RateLimit.blocks_until(%{"status" => "rejected", "resets_at" => @behind}, @now) ==
               nil

      assert RateLimit.blocks_until(
               %{"status" => "rejected", "resets_at" => DateTime.to_unix(@now)},
               @now
             ) ==
               nil
    end

    test "a reset outside the calendar blocks nothing and does not raise" do
      assert RateLimit.blocks_until(
               %{"status" => "rejected", "resets_at" => 1.0e30 |> trunc()},
               @now
             ) ==
               nil
    end

    test "no report blocks nothing" do
      assert RateLimit.blocks_until(nil, @now) == nil
      assert RateLimit.blocks_until("rejected", @now) == nil
    end
  end

  describe "at/1" do
    test "reads a Unix time and refuses what is not one" do
      assert RateLimit.at(0) == ~U[1970-01-01 00:00:00Z]
      assert RateLimit.at("0") == nil
      assert RateLimit.at(nil) == nil
    end
  end
end
