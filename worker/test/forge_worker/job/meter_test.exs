defmodule ForgeWorker.Job.MeterTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Usage
  alias ForgeWorker.Job.Meter

  defp call(meter, id, tokens, model \\ nil),
    do: Meter.observe(meter, %{message_id: id, tokens: tokens, model: model})

  describe "the context of the last main-thread call" do
    test "is fresh input plus cache read plus cache write, and nil before any call" do
      assert Meter.context(Meter.new()) == nil

      meter =
        call(Meter.new(), "a", %{input: 1000, cache_write: 400, cache_read: 5000, output: 90})

      assert Meter.context(meter) == 6400
    end

    test "is the last call's, not the largest or the sum" do
      meter =
        Meter.new()
        |> call("a", %{input: 100, cache_read: 9000})
        |> call("b", %{input: 100, cache_read: 4000})

      assert Meter.context(meter) == 4100
    end

    test "a call repeated across lines is the call's final size" do
      meter =
        Meter.new()
        |> call("a", %{input: 100, cache_read: 500})
        |> call("a", %{input: 100, cache_read: 500, output: 40})

      assert Meter.context(meter) == 600
    end

    test "a subagent's call and a settlement (a compaction's spend) are counted in the usage and are not the context" do
      meter =
        Meter.new()
        |> call("a", %{input: 100, cache_read: 500})
        |> Meter.observe(%{
          message_id: "s",
          parent_tool_use_id: "t0",
          tokens: %{input: 90_000, output: 10}
        })
        |> Meter.observe(%{settled: %{"m" => %{input: 490_100, cache_read: 500, output: 10}}})

      assert Meter.context(meter) == 600
      assert Meter.tokens(meter).input == 490_100
    end

    test "a call with no input does not replace a size already seen" do
      meter = Meter.new() |> call("a", %{input: 100}) |> call("b", %{output: 5})
      assert Meter.context(meter) == 100
    end
  end

  test "a call repeated across lines is counted once" do
    meter =
      Meter.new()
      |> call("a", %{input: 100, output: 10})
      |> call("a", %{input: 100, output: 10})
      |> call("a", %{input: 100, output: 10})

    assert Meter.tokens(meter) == %{input: 100, cache_write: 0, cache_read: 0, output: 10}
    assert Meter.usage(meter) == 150
  end

  test "a repeated call adds only its increase, and never takes tokens back" do
    meter =
      Meter.new()
      |> call("a", %{input: 100, output: 10})
      |> call("a", %{input: 100, output: 40})
      |> call("a", %{input: 50, output: 20})

    assert Meter.tokens(meter) == %{input: 100, cache_write: 0, cache_read: 0, output: 40}
  end

  # Taking the lesser line's figure as the new one made the total dip, and the next line that
  # repeated the call at its full size counted the difference again. Only the total *between* the
  # lines shows it: the last one lands on the same number either way.
  test "a shorter repeat leaves the total where it was, and a later full one adds nothing" do
    meter = Meter.new() |> call("a", %{output: 40}) |> call("a", %{output: 20})
    assert Meter.tokens(meter).output == 40

    meter = call(meter, "a", %{output: 40})
    assert Meter.tokens(meter).output == 40
    assert Meter.usage(meter) == 200
  end

  test "different calls add, whoever made them" do
    meter =
      Meter.new()
      |> call("a", %{input: 100})
      |> call("b", %{input: 200, cache_read: 1000})

    assert Meter.tokens(meter) == %{input: 300, cache_write: 0, cache_read: 1000, output: 0}
    assert Meter.usage(meter) == 400
  end

  test "a payload that names no call counts for nothing" do
    assert Meter.new() |> Meter.observe(%{tokens: %{input: 5}}) |> Meter.usage() == 0

    assert Meter.new() |> Meter.observe(%{message_id: nil, tokens: %{input: 5}}) |> Meter.usage() ==
             0
  end

  # Claude Code writes each line of a call before the call's real output is known: the output on a
  # line is a few tokens, the same on every line, and only the result has the figure.
  describe "a result's settlement" do
    @opus "claude-opus-5-5"

    defp settle(meter, by_model), do: Meter.observe(meter, %{settled: by_model})

    defp streamed do
      Meter.new()
      |> call("m1", %{input: 1000, output: 8}, @opus)
      |> call("m1", %{input: 1000, output: 8}, @opus)
      |> call("s1", %{input: 100, output: 3}, @opus)
    end

    test "takes the real output where the stream had a placeholder" do
      assert Meter.tokens(streamed()).output == 11

      meter =
        settle(streamed(), %{@opus => %{input: 1100, cache_write: 0, cache_read: 50, output: 900}})

      assert Meter.tokens(meter) == %{input: 1100, cache_write: 0, cache_read: 50, output: 900}
      assert Meter.models(meter) == %{@opus => Meter.tokens(meter)}
      # Opus: 1,100 + 50 x 0.05 + 900 x 5, rounded once.
      assert Meter.usage(meter) == 1100 + 3 + 4500
    end

    # What a result says a model used is the whole of it. A call streamed before the result that the
    # result does not hold (one still in flight) is not counted beside it: counting the larger of the
    # two per kind double-counts a model the stream and the result name differently (next test), and
    # the call is in the next result.
    test "is the whole of what its model used until then" do
      meter = settle(streamed(), %{@opus => %{input: 1000, output: 900}})
      assert Meter.tokens(meter).input == 1000
      assert Meter.tokens(meter).output == 900
    end

    test "a model the stream and the result name differently is not counted twice" do
      meter =
        Meter.new()
        |> call("a", %{input: 1000, output: 5}, "claude-opus-5-5")
        |> settle(%{"claude-opus-5-5[1m]" => %{input: 1000, output: 700}})

      assert Meter.tokens(meter) == %{input: 1000, cache_write: 0, cache_read: 0, output: 700}
      assert Meter.models(meter) == %{"claude-opus-5-5[1m]" => Meter.tokens(meter)}
    end

    test "a call streamed after the settlement adds its own figures" do
      meter =
        streamed()
        |> settle(%{@opus => %{input: 1100, output: 900}})
        |> call("m2", %{input: 50, output: 2}, @opus)

      assert Meter.tokens(meter) == %{input: 1150, cache_write: 0, cache_read: 0, output: 902}
      assert Meter.models(meter) == %{@opus => Meter.tokens(meter)}
    end

    test "results that follow with nothing in between add nothing" do
      once = settle(streamed(), %{@opus => %{input: 1100, output: 900}})
      many = once |> settle(%{}) |> settle(%{})
      assert Meter.tokens(many) == Meter.tokens(once)
    end

    test "each result counts the calls since the last once" do
      meter =
        streamed()
        |> settle(%{@opus => %{input: 1100, output: 900}})
        |> call("m2", %{input: 50, output: 2}, @opus)
        |> settle(%{@opus => %{input: 50, output: 300}})

      assert Meter.tokens(meter) == %{input: 1150, cache_write: 0, cache_read: 0, output: 1200}
    end

    test "a run that never settles is what it streamed" do
      assert Meter.tokens(streamed()) == %{input: 1100, cache_write: 0, cache_read: 0, output: 11}
    end

    test "over? reads the settled figure" do
      meter = settle(streamed(), %{@opus => %{input: 1100, output: 900}})
      assert Meter.usage(meter) == 5600
      assert Meter.over?(meter, 5599)
      refute Meter.over?(streamed(), 5599)
    end
  end

  # Each model is weighed at its own class and the run's figure is the sum, rounded once
  # (`ForgeCore.Usage`).
  describe "per model" do
    test "each model's tokens are weighed by its class" do
      meter =
        Meter.new()
        |> call("a", %{input: 1000}, "claude-opus-5-5")
        |> call("b", %{input: 40_000}, "claude-haiku-5-5")
        |> call("c", %{input: 1000}, "claude-nova-6")

      assert Meter.usage(meter) == 1000 + 1000 + 1000
      assert Meter.tokens(meter).input == 42_000

      assert Meter.models(meter) == %{
               "claude-opus-5-5" => %{input: 1000, cache_write: 0, cache_read: 0, output: 0},
               "claude-haiku-5-5" => %{input: 40_000, cache_write: 0, cache_read: 0, output: 0},
               "claude-nova-6" => %{input: 1000, cache_write: 0, cache_read: 0, output: 0}
             }
    end

    test "a call repeated across lines is counted once, under the model it was first seen with" do
      meter =
        Meter.new()
        |> call("a", %{input: 1000}, "claude-haiku-5-5")
        |> call("a", %{input: 1000, output: 40}, nil)
        |> call("a", %{input: 1000, output: 40}, "claude-haiku-5-5")

      assert Meter.models(meter) == %{
               "claude-haiku-5-5" => %{input: 1000, cache_write: 0, cache_read: 0, output: 40}
             }
    end

    test "a call that names no model is in the tokens and in no named part" do
      meter =
        Meter.new() |> call("a", %{input: 1000}) |> call("b", %{input: 10}, "claude-opus-5-5")

      assert Meter.tokens(meter).input == 1010
      assert Map.keys(Meter.models(meter)) == ["claude-opus-5-5"]
      # The part no name accounts for is weighed at the common weights, as a model in no class is.
      assert Meter.usage(meter) == 1010
    end

    test "an empty name is no name: the call is in the tokens and in no part" do
      meter =
        Meter.new() |> call("a", %{input: 10}, "") |> call("b", %{input: 5}, "claude-opus-5-5")

      assert Meter.tokens(meter).input == 15
      assert Map.keys(Meter.models(meter)) == ["claude-opus-5-5"]
    end

    test "a named model that used nothing is not a part" do
      meter =
        Meter.new()
        |> call("a", %{input: 10}, "claude-opus-5-5")
        |> call("b", Usage.empty(), "<synthetic>")
        |> settle(%{"claude-opus-5-5" => %{input: 10}, "idle" => Usage.empty()})

      assert Map.keys(Meter.models(meter)) == ["claude-opus-5-5"]
    end

    # Haiku's 1,000,000 fresh input tokens weigh 25,000: under the common weights they would be
    # over this budget.
    test "over? is judged on the weighted figure of the models" do
      haiku = call(Meter.new(), "a", %{input: 1_000_000}, "claude-haiku-5-5")
      blind = call(Meter.new(), "a", %{input: 1_000_000})

      assert Meter.usage(haiku) == 25_000
      refute Meter.over?(haiku, 100_000)
      assert Meter.over?(blind, 100_000)
      assert Meter.over?(haiku, 24_999)
    end
  end

  test "over? is past the budget, not at it, and never without one" do
    meter = call(Meter.new(), "a", %{input: 1000})

    refute Meter.over?(meter, nil)
    refute Meter.over?(meter, 1001)
    refute Meter.over?(meter, 1000)
    assert Meter.over?(meter, 999)
    refute Meter.over?(Meter.new(), 0)
  end
end
