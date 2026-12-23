defmodule ForgeCore.Usage do
  @moduledoc """
  What a run used, as **weighted tokens**: its tokens by kind, weighted by the **class** of the model
  that used them (`docs/design/capacity.md` § Usage in weighted tokens). Nothing else in the code
  holds a weight.

  Tokens are a map of `:input` (fresh), `:cache_write`, `:cache_read` and `:output` (reasoning
  included), each a non-negative integer. A model's class is the one of `fable`, `mythos`, `opus`,
  `sonnet` and `haiku` its name contains, and each class has four weights (`weights/1`); a model in
  no class, or in two, and a part whose model is not recorded, takes the common weights, which are
  what every model was counted at before ticket 120. Weights are held in hundred-thousandths so the
  arithmetic is integer: a process's usage is `div(sum + 50_000, 100_000)`, rounded once over all
  its calls and models and not per call. (A job that runs more than one process, as a correction
  does, adds their rounded figures.)

  **A run's tokens per model** are a map of model name to tokens by kind (`by_model/1`). The part
  of the run's tokens that no name accounts for is not stored: it is `remainder/2`, per kind
  `max(0, tokens − Σ models)`, and is weighed at the common weights.

  A dollar figure enters only through `from_dollars/1`, at the placeholder rate `per_dollar/0`, to
  convert old figures once.
  """

  @kinds [:input, :cache_write, :cache_read, :output]

  # Hundred-thousandths of a weighted token per token, in the order of `@kinds`: fresh input, cache
  # write, cache read, output. Opus's fresh input is 1 (`docs/design/capacity.md` § Usage in
  # weighted tokens, which holds the same table with its date and source;
  # `ForgeCore.UsageTest` reads that table and compares it with this one).
  @common %{input: 100_000, cache_write: 125_000, cache_read: 10_000, output: 500_000}

  @classes %{
    "opus" => %{input: 100_000, cache_write: 125_000, cache_read: 5_000, output: 500_000},
    "sonnet" => %{input: 50_000, cache_write: 62_500, cache_read: 2_500, output: 250_000},
    "haiku" => %{input: 2_500, cache_write: 3_125, cache_read: 250, output: 12_500},
    "fable" => %{input: 200_000, cache_write: 250_000, cache_read: 5_000, output: 1_000_000},
    "mythos" => %{input: 200_000, cache_write: 250_000, cache_read: 5_000, output: 1_000_000}
  }

  @unit 100_000

  # A placeholder like `window_tokens`, said so in capacity.md: $5 per million fresh input tokens
  # (an Opus-class price) at weight 1. Migrations write their own copy of it as a literal.
  @per_dollar 200_000

  @type kind :: :input | :cache_write | :cache_read | :output
  @type tokens :: %{optional(kind()) => non_neg_integer()}
  @type models :: %{optional(String.t()) => tokens()}
  @type part :: {String.t() | nil, %{kind() => non_neg_integer()}, non_neg_integer()}

  # A thousand trillion weighted tokens: far past any real budget, and a long way under the
  # `bigint` (about 9.2e18) every figure here is stored in.
  @max 1_000_000_000_000_000

  @doc "The most weighted tokens any limit, budget or figure may be."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "The kinds of token a run is counted in, in the order they are drawn."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The model classes, by name."
  @spec classes() :: [String.t()]
  def classes, do: Map.keys(@classes)

  @doc """
  The class of a model: the one of `classes/0` its name contains, whatever the case, or nil — a name
  that contains none, one that contains more than one (it cannot pick the cheaper of two), a
  missing name and anything that is not a string. Every version of a class is of it: the alias
  `opus`, `claude-opus-5-5` and a dated id alike.
  """
  @spec class(term()) :: String.t() | nil
  def class(model) when is_binary(model) do
    name = String.downcase(model)

    case Enum.filter(Map.keys(@classes), &String.contains?(name, &1)) do
      [class] -> class
      _none_or_several -> nil
    end
  end

  def class(_), do: nil

  @doc """
  The weight of each kind, in hundred-thousandths of a weighted token, for a class. A class that is
  nil or not one of `classes/0` has the common weights.
  """
  @spec weights(String.t() | nil) :: %{kind() => pos_integer()}
  def weights(class), do: Map.get(@classes, class, @common)

  @doc "Weighted tokens to the dollar: the rate old dollar figures are converted at."
  @spec per_dollar() :: pos_integer()
  def per_dollar, do: @per_dollar

  @doc "A token map with every kind present and zero."
  @spec empty() :: %{kind() => 0}
  def empty, do: Map.new(@kinds, &{&1, 0})

  @doc "The weighted tokens of `tokens` at the common weights. A kind that is absent counts as zero."
  @spec weigh(tokens()) :: non_neg_integer()
  def weigh(tokens) when is_map(tokens), do: round_units(units(tokens, nil))

  @doc """
  The weighted tokens of a run whose tokens were `tokens` and of which `models` says what each model
  used: each named model at its class, and what no name accounts for (`remainder/2`) at the common
  weights, **rounded once over the whole**. With no models it is `weigh/1`.
  """
  @spec weigh(tokens(), models() | nil) :: non_neg_integer()
  def weigh(tokens, models) when is_map(tokens) do
    tokens
    |> parts(models)
    |> Enum.reduce(0, fn {_model, _used, units}, acc -> acc + units end)
    |> round_units()
  end

  @doc """
  What of `tokens` the named `models` do not account for, per kind and never below zero: the calls
  a worker streamed with no model name, and what a restated run recorded after its last result.
  """
  @spec remainder(tokens(), models() | nil) :: %{kind() => non_neg_integer()}
  def remainder(tokens, models) do
    named = Enum.reduce(models || %{}, empty(), fn {_name, used}, acc -> add(acc, used) end)
    Map.new(@kinds, fn kind -> {kind, max(0, count(tokens, kind) - named[kind])} end)
  end

  @doc """
  A run's parts: `{model, tokens, units}` for each named model and, as `{nil, …}`, the remainder,
  with a part that has no tokens left out. `units` is the part's weight before rounding, in
  hundred-thousandths. Ordered by units, the largest first, the part with no name last.
  """
  @spec parts(tokens(), models() | nil) :: [part()]
  def parts(tokens, models) do
    named =
      for {name, raw} <- models || %{}, used = normalize(raw), not zero?(used) do
        {name, used, units(used, class(name))}
      end

    rest = remainder(tokens, models)
    unnamed = if zero?(rest), do: [], else: [{nil, rest, units(rest, nil)}]

    Enum.sort_by(named, fn {name, _used, units} -> {-units, name} end) ++ unnamed
  end

  @doc """
  `total` shared out among `parts` (from `parts/2`) in proportion to their units, in whole numbers
  that **sum to `total` exactly**: each part gets the floor of its share and the ones with the
  largest remainders get the one left over each. With no units to share, every part gets zero.
  """
  @spec split(non_neg_integer(), [part()]) :: [non_neg_integer()]
  def split(total, parts) do
    weights = Enum.map(parts, fn {_model, _used, units} -> units end)
    whole = Enum.sum(weights)

    if whole == 0,
      do: Enum.map(parts, fn _ -> 0 end),
      else: share_out(total, Enum.map(weights, &{div(total * &1, whole), rem(total * &1, whole)}))
  end

  # `{floor, remainder}` of each part's share: the floors fall short of the total by a few, which
  # the largest remainders get one each; a tie goes to the earlier part, whose position is its rank.
  defp share_out(total, shares) do
    leftover = total - (shares |> Enum.map(&elem(&1, 0)) |> Enum.sum())
    indexed = Enum.with_index(shares)

    winners =
      indexed
      |> Enum.sort_by(fn {{_floor, remainder}, index} -> {-remainder, index} end)
      |> Enum.take(leftover)
      |> MapSet.new(fn {_share, index} -> index end)

    Enum.map(indexed, fn {{floor, _remainder}, index} ->
      if MapSet.member?(winners, index), do: floor + 1, else: floor
    end)
  end

  defp units(tokens, class) do
    Enum.reduce(weights(class), 0, fn {kind, weight}, acc ->
      acc + count(tokens, kind) * weight
    end)
  end

  defp round_units(units), do: div(units + div(@unit, 2), @unit)

  defp zero?(tokens), do: Enum.all?(@kinds, &(count(tokens, &1) == 0))

  @doc """
  What a Claude Code `result` line's `model_usage_since_last_result` says each model used since the
  previous result: a map of model name to that model's `inputTokens`, `cacheCreationInputTokens`,
  `cacheReadInputTokens` and `outputTokens`, by kind. `%{}` is nothing, which is a result that
  follows another with nothing in between; anything that is not a map is nil, a result that does not
  say. An entry that is not a model's usage, or has no name, is dropped.

  The worker settles a run against it and the platform restates past runs by it, so the two share
  this one reading (`docs/design/claude-code-events.md` § Usage, counted during the run).
  """
  @spec by_model(term()) :: %{String.t() => %{kind() => non_neg_integer()}} | nil
  def by_model(%{} = since) do
    for {model, %{} = used} <- since, is_binary(model), model != "", into: %{} do
      {model,
       %{
         input: whole(used["inputTokens"]),
         cache_write: whole(used["cacheCreationInputTokens"]),
         cache_read: whole(used["cacheReadInputTokens"]),
         output: whole(used["outputTokens"])
       }}
    end
  end

  def by_model(_), do: nil

  @doc "Two maps of model to tokens merged, adding the tokens of a model that is in both. Nil is empty."
  @spec add_models(models() | nil, models() | nil) :: models()
  def add_models(a, b), do: Map.merge(a || %{}, b || %{}, fn _name, x, y -> add(x, y) end)

  defp whole(n) when is_integer(n) and n >= 0, do: n
  defp whole(_), do: 0

  @doc "Two token maps added kind by kind."
  @spec add(tokens(), tokens()) :: %{kind() => non_neg_integer()}
  def add(a, b), do: Map.new(@kinds, &{&1, count(a, &1) + count(b, &1)})

  @doc """
  A token map from a stored or wire map, whose keys may be strings. Unknown keys are dropped and
  anything that is not a non-negative integer counts as zero.
  """
  @spec normalize(map() | nil) :: %{kind() => non_neg_integer()}
  def normalize(map) when is_map(map), do: Map.new(@kinds, &{&1, count(map, &1)})
  def normalize(_), do: empty()

  @doc """
  Weighted tokens for a dollar figure, at `per_dollar/0`, and never more than `max/0`: a figure
  from a stored spec or a workflow that is past what the `bigint` columns hold is held there
  rather than overflowing the multiplication or the insert.
  """
  @spec from_dollars(number()) :: non_neg_integer()
  def from_dollars(dollars)
      when is_number(dollars) and dollars >= 0 and dollars > @max / @per_dollar,
      do: @max

  def from_dollars(dollars) when is_number(dollars) and dollars >= 0,
    do: round(dollars * @per_dollar)

  @doc """
  Parses `800k`, `4M`, `84.2M` or a plain integer (as an integer or a string) into weighted tokens.
  """
  @spec parse(term()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def parse(value) when is_integer(value) and value >= 0 and value <= @max, do: {:ok, value}

  def parse(value) when is_binary(value) do
    # Checked before the multiplication, not after: `1e308M` overflows a float and raises, and a
    # figure past `@max` does not fit the `bigint` columns it is stored in.
    with {number, suffix} <- Float.parse(String.trim(value)),
         {:ok, multiplier} <- multiplier(suffix),
         true <- number >= 0 and number <= @max / multiplier do
      {:ok, round(number * multiplier)}
    else
      _ -> {:error, "must be a number of weighted tokens such as 800k, 4M or 84.2M"}
    end
  end

  def parse(_), do: {:error, "must be a number of weighted tokens such as 800k, 4M or 84.2M"}

  defp multiplier(""), do: {:ok, 1}
  defp multiplier("k"), do: {:ok, 1_000}
  defp multiplier("M"), do: {:ok, 1_000_000}
  defp multiplier(_), do: :error

  @doc """
  Weighted tokens as `parse/1` reads them: `800k`, `4M`, `84.2M`, else the whole number. Only a
  figure that a suffix states exactly is abbreviated, so `format/1` never loses a digit.
  """
  @spec format(non_neg_integer()) :: String.t()
  def format(n) when is_integer(n) and n >= 1_000_000 and rem(n, 100_000) == 0,
    do: "#{trim(n / 1_000_000)}M"

  def format(n) when is_integer(n) and n >= 1_000 and rem(n, 1_000) == 0,
    do: "#{div(n, 1_000)}k"

  def format(n) when is_integer(n), do: Integer.to_string(n)

  defp trim(float) do
    text = :erlang.float_to_binary(float, decimals: 1)
    if String.ends_with?(text, ".0"), do: binary_part(text, 0, byte_size(text) - 2), else: text
  end

  defp count(map, kind) do
    case Map.get(map, kind, Map.get(map, Atom.to_string(kind))) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end
end
