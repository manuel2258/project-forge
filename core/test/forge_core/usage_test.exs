defmodule ForgeCore.UsageTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Usage

  # Read when the module compiles: a unit test reads no file (`docs/design/testing.md` § The guard).
  @root Path.expand("../../..", __DIR__)
  @capacity Path.join(@root, "docs/design/capacity.md")
  @external_resource @capacity
  @capacity_text File.read!(@capacity)

  describe "by_model/1" do
    test "reads each model's four kinds, keeping the model" do
      by_model = %{
        "a" => %{
          "inputTokens" => 1,
          "cacheCreationInputTokens" => 2,
          "cacheReadInputTokens" => 3,
          "outputTokens" => 4
        },
        "b" => %{"inputTokens" => 10, "outputTokens" => 40, "costUSD" => 1.5}
      }

      assert Usage.by_model(by_model) == %{
               "a" => %{input: 1, cache_write: 2, cache_read: 3, output: 4},
               "b" => %{input: 10, cache_write: 0, cache_read: 0, output: 40}
             }
    end

    test "an empty map is nothing, and what is not a map says nothing" do
      assert Usage.by_model(%{}) == %{}
      assert Usage.by_model(nil) == nil
      assert Usage.by_model("x") == nil
    end

    test "a figure that is not a count is zero, and an entry that is not a model's usage is dropped" do
      assert Usage.by_model(%{
               "a" => %{"outputTokens" => -3, "inputTokens" => "x"},
               "b" => 5,
               "" => %{"inputTokens" => 9},
               7 => %{"inputTokens" => 9}
             }) == %{"a" => Usage.empty()}
    end
  end

  describe "class/1" do
    test "is the one class word the name contains, whatever the case" do
      assert Usage.class("opus") == "opus"
      assert Usage.class("claude-opus-5-5") == "opus"
      assert Usage.class("claude-3-5-sonnet-20241022") == "sonnet"
      assert Usage.class("CLAUDE-HAIKU") == "haiku"
      assert Usage.class("claude-opus-4-1[1m]") == "opus"
      assert Usage.class("claude-fable-5-2") == "fable"
      assert Usage.class("mythos-preview") == "mythos"
    end

    test "is nil for a name with no class, with two, and for what is not a name" do
      assert Usage.class("claude-nova-6") == nil
      assert Usage.class("gpt-5-codex") == nil
      # A name cannot pick the cheaper of two classes it plainly names.
      assert Usage.class("opus-or-haiku") == nil
      assert Usage.class("haiku-sonnet-opus") == nil
      assert Usage.class("") == nil
      assert Usage.class(nil) == nil
      assert Usage.class(:opus) == nil
      assert Usage.class(5) == nil
    end
  end

  describe "weights/1" do
    test "each class has its own, and a name with none has the common weights" do
      assert Usage.weights("opus") ==
               %{input: 100_000, cache_write: 125_000, cache_read: 5_000, output: 500_000}

      assert Usage.weights("sonnet") ==
               %{input: 50_000, cache_write: 62_500, cache_read: 2_500, output: 250_000}

      assert Usage.weights("haiku") ==
               %{input: 2_500, cache_write: 3_125, cache_read: 250, output: 12_500}

      assert Usage.weights("fable") == Usage.weights("mythos")

      assert Usage.weights("fable") ==
               %{input: 200_000, cache_write: 250_000, cache_read: 5_000, output: 1_000_000}

      common = %{input: 100_000, cache_write: 125_000, cache_read: 10_000, output: 500_000}
      assert Usage.weights(nil) == common
      assert Usage.weights("claude-nova-6") == common
    end

    # `capacity.md` is the table's note and this is its code: the one is read against the other, as
    # `WorkerProtocolTest` reads `flake.nix`, so editing one without the other fails here.
    test "are the table in capacity.md, in hundred-thousandths" do
      rows =
        for line <- String.split(@capacity_text, "\n"),
            [_blank, class | figures] <- [line |> String.split("|") |> Enum.map(&String.trim/1)],
            class in ["fable", "mythos", "opus", "sonnet", "haiku", "*no class*"],
            do: {class, figures |> Enum.take(4) |> Enum.map(&units/1)}

      assert Enum.map(rows, &elem(&1, 0)) == [
               "fable",
               "mythos",
               "opus",
               "sonnet",
               "haiku",
               "*no class*"
             ]

      for {class, [input, cache_write, cache_read, output]} <- rows do
        code = if class == "*no class*", do: nil, else: class

        assert Usage.weights(code) ==
                 %{input: input, cache_write: cache_write, cache_read: cache_read, output: output},
               class
      end
    end
  end

  defp units(text) do
    {number, ""} = Float.parse(text)
    round(number * 100_000)
  end

  describe "weigh/2" do
    test "weighs each model's tokens at its own class" do
      models = %{
        "claude-opus-5-5" => %{input: 1_000, output: 1_000},
        "claude-haiku-5-5" => %{input: 40_000, output: 8_000}
      }

      tokens = %{input: 41_000, output: 9_000}
      # Opus 1,000 + 5,000; Haiku 40,000 x 0.025 + 8,000 x 0.125.
      assert Usage.weigh(tokens, models) == 6_000 + 2_000
    end

    test "a part no model accounts for is weighed at the common weights" do
      models = %{"opus" => %{input: 1_000}}
      assert Usage.weigh(%{input: 1_000, cache_read: 10_000}, models) == 1_000 + 1_000
    end

    test "a model in no class, or in two, is weighed at the common weights" do
      tokens = %{cache_read: 10_000}
      assert Usage.weigh(tokens, %{"claude-nova-6" => tokens}) == 1_000
      assert Usage.weigh(tokens, %{"opus-haiku" => tokens}) == 1_000
      assert Usage.weigh(tokens, %{"opus" => tokens}) == 500
    end

    test "is rounded once over the run, not per model" do
      # Ten Opus cache reads are half a weighted token, which rounds up to one on its own; two such
      # parts are one weighted token between them, where rounded per model they would be two.
      models = %{"claude-opus-5-5" => %{cache_read: 10}, "claude-opus-4-1" => %{cache_read: 10}}
      assert Usage.weigh(%{cache_read: 20}, models) == 1
      assert Usage.weigh(%{cache_read: 10}, %{"opus" => %{cache_read: 10}}) == 1
      assert Usage.weigh(%{cache_read: 9}, %{"opus" => %{cache_read: 9}}) == 0
    end

    test "with no models it is weigh/1, and a model that has no tokens counts nothing" do
      tokens = %{input: 7, cache_write: 9, cache_read: 123, output: 55}
      assert Usage.weigh(tokens, nil) == Usage.weigh(tokens)
      assert Usage.weigh(tokens, %{}) == Usage.weigh(tokens)
      assert Usage.weigh(tokens, %{"<synthetic>" => Usage.empty()}) == Usage.weigh(tokens)
    end
  end

  describe "remainder/2 and parts/2" do
    test "the remainder is what no name accounts for, per kind and never below zero" do
      models = %{"a" => %{input: 3, output: 9}, "b" => %{input: 1}}

      assert Usage.remainder(%{input: 10, output: 5}, models) == %{
               input: 6,
               cache_write: 0,
               cache_read: 0,
               output: 0
             }

      assert Usage.remainder(%{input: 4}, nil) == %{
               input: 4,
               cache_write: 0,
               cache_read: 0,
               output: 0
             }
    end

    test "parts are ordered by their weight with the unnamed one last, and empty ones are dropped" do
      models = %{
        "claude-haiku-5-5" => %{input: 1_000},
        "claude-opus-5-5" => %{input: 1_000},
        "claude-nova-6" => %{input: 100},
        "idle" => Usage.empty()
      }

      parts = Usage.parts(%{input: 2_100, cache_read: 50_000}, models)

      assert Enum.map(parts, &elem(&1, 0)) ==
               ["claude-opus-5-5", "claude-nova-6", "claude-haiku-5-5", nil]

      assert [
               {_, %{input: 1_000}, 100_000_000},
               {_, _, 10_000_000},
               {_, _, 2_500_000},
               {nil, rest, units}
             ] =
               parts

      assert rest == %{input: 0, cache_write: 0, cache_read: 50_000, output: 0}
      # The unnamed part is last however heavy it is.
      assert units == 500_000_000
    end

    test "a run with nothing in it has no parts" do
      assert Usage.parts(Usage.empty(), %{}) == []
      assert Usage.parts(Usage.empty(), nil) == []
    end
  end

  describe "split/2" do
    test "shares a total among the parts in proportion to their weight, exactly" do
      parts = [{"a", %{}, 1}, {"b", %{}, 1}, {"c", %{}, 1}]
      assert Usage.split(10, parts) == [4, 3, 3]
      assert Usage.split(0, parts) == [0, 0, 0]
    end

    test "the largest remainders get what is left over, and the shares always sum to the total" do
      parts = [{"a", %{}, 7}, {"b", %{}, 20}, {"c", %{}, 73}]
      shares = Usage.split(101, parts)
      # 7.07, 20.2, 73.73 -> 7, 20, 73 and the one over goes to the largest remainder.
      assert shares == [7, 20, 74]
      assert Enum.sum(shares) == 101

      for total <- 0..60, weights <- [[1, 2, 3], [5, 5], [1, 1, 1, 1, 1, 1, 1], [97, 1, 1, 1]] do
        parts = for w <- weights, do: {nil, %{}, w}
        assert parts |> then(&Usage.split(total, &1)) |> Enum.sum() == total
      end
    end

    test "with no weight to share every part gets nothing" do
      assert Usage.split(5, [{"a", %{}, 0}, {"b", %{}, 0}]) == [0, 0]
      assert Usage.split(5, []) == []
    end
  end

  describe "add_models/2" do
    test "merges two maps, adding the tokens of a model that is in both" do
      a = %{"x" => %{input: 1}, "y" => %{output: 2}}
      b = %{"x" => %{input: 10, output: 1}, "z" => %{cache_read: 3}}

      assert Usage.add_models(a, b) == %{
               "x" => %{input: 11, cache_write: 0, cache_read: 0, output: 1},
               "y" => %{output: 2},
               "z" => %{cache_read: 3}
             }
    end

    test "nil is an empty map" do
      assert Usage.add_models(nil, nil) == %{}
      assert Usage.add_models(nil, %{"x" => %{input: 1}}) == %{"x" => %{input: 1}}
    end
  end

  describe "weigh/1" do
    test "weights each kind: input 1, cache write 1.25, cache read 0.1, output 5" do
      assert Usage.weigh(%{input: 1000}) == 1000
      assert Usage.weigh(%{cache_write: 1000}) == 1250
      assert Usage.weigh(%{cache_read: 1000}) == 100
      assert Usage.weigh(%{output: 1000}) == 5000
    end

    test "rounds once over the sum, half up" do
      # 5 cache reads are 50 hundredths: half a weighted token, rounded up.
      assert Usage.weigh(%{cache_read: 5}) == 1
      assert Usage.weigh(%{cache_read: 4}) == 0
      # Rounded once over the sum, not per kind: three cache reads (30) and one cache write (125)
      # are 155 hundredths, which is 2; rounded per kind they would be 0 and 1.
      assert Usage.weigh(%{cache_read: 3, cache_write: 1}) == 2
    end

    test "an absent kind counts as zero and string keys are read" do
      assert Usage.weigh(%{}) == 0
      assert Usage.weigh(%{"output" => 10, "input" => 5}) == 55
    end

    test "something that is not a count is zero" do
      assert Usage.weigh(%{input: -5, output: "x", cache_read: 1.5}) == 0
    end
  end

  test "add/2 adds kind by kind and returns every kind" do
    assert Usage.add(%{input: 1, output: 2}, %{"input" => 3, cache_read: 4}) ==
             %{input: 4, cache_write: 0, cache_read: 4, output: 2}
  end

  test "normalize/1 keeps the four kinds, drops the rest" do
    assert Usage.normalize(%{"input" => 1, "bogus" => 9}) == %{
             input: 1,
             cache_write: 0,
             cache_read: 0,
             output: 0
           }

    assert Usage.normalize(nil) == Usage.empty()
  end

  test "from_dollars/1 converts at the placeholder rate" do
    assert Usage.per_dollar() == 200_000
    assert Usage.from_dollars(4.0) == 800_000
    assert Usage.from_dollars(421) == 84_200_000
    assert Usage.from_dollars(0.5) == 100_000
  end

  describe "parse/1 and format/1" do
    test "read the notation" do
      assert Usage.parse("800k") == {:ok, 800_000}
      assert Usage.parse("4M") == {:ok, 4_000_000}
      assert Usage.parse("84.2M") == {:ok, 84_200_000}
      assert Usage.parse("12345") == {:ok, 12_345}
      assert Usage.parse(12_345) == {:ok, 12_345}
      assert Usage.parse(" 1.5k ") == {:ok, 1500}
    end

    test "refuse what is not a number of tokens" do
      for bad <- ["", "k", "-5", "4G", "4 M", "abc", nil, 1.5, -1, "4m"] do
        assert {:error, _} = Usage.parse(bad), inspect(bad)
      end
    end

    # `1e308M` raised an ArithmeticError from the multiplication, and a figure past what a `bigint`
    # holds overflowed the insert it was going to.
    test "refuse a figure no column can hold, and do not raise for one" do
      for huge <- ["1e308M", "1e400", "1e20", "1e19k", "2000000000000000", 10_000_000_000_000_000] do
        assert {:error, _} = Usage.parse(huge), inspect(huge)
      end

      # Under the bound before the suffix and over it after: the multiplier is part of the check.
      for scaled <- ["1e13M", "2000000000M", "1e10M", "1000000001000k"] do
        assert {:error, _} = Usage.parse(scaled), inspect(scaled)
      end

      assert Usage.parse("1000000000M") == {:ok, Usage.max()}

      assert Usage.parse("1000000000000000") == {:ok, Usage.max()}
      assert Usage.parse("1e9k") == {:ok, 1_000_000_000_000}
      assert Usage.from_dollars(1.0e308) == Usage.max()
      assert Usage.from_dollars(1.0e300) == Usage.max()
    end

    test "format what parse reads, losing no digit" do
      assert Usage.format(800_000) == "800k"
      assert Usage.format(4_000_000) == "4M"
      assert Usage.format(84_200_000) == "84.2M"
      assert Usage.format(1_500_000) == "1.5M"
      assert Usage.format(12_345) == "12345"
      assert Usage.format(1_234_567) == "1234567"
      assert Usage.format(0) == "0"
    end

    test "format and parse round trip" do
      for n <- [0, 7, 999, 1000, 10_000, 800_000, 1_000_000, 1_100_000, 84_200_000, 1_234_567] do
        assert Usage.parse(Usage.format(n)) == {:ok, n}
      end
    end
  end
end
