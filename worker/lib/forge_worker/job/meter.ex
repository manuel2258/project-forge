defmodule ForgeWorker.Job.Meter do
  @moduledoc """
  Counts what a run uses, in weighted tokens (`ForgeCore.Usage`;
  `docs/design/capacity.md` § Usage in weighted tokens), from two things a harness driver emits as
  `usage` events, **per model**: each model's tokens are weighed by its own class.

  **A call's lines.** `message_id`, the `model` and `tokens` by kind, for each model call the driver
  sees. **One call is counted once**: Claude Code's stream repeats a call across several
  `assistant` lines, so the meter keeps what it has counted per `message_id` and a repeated line
  adds only its increase (per kind, never a decrease), under the line's model when it names one and
  the one the call was first seen with when it does not. A subagent's lines count like any other, because they carry
  their own ids. **Those lines are not the whole of a call**: Claude Code writes each one before
  the call's last figures arrive, so `output` on them is the start-of-message placeholder (a few
  tokens), and a call or two the stream never shows are missing from the other kinds too.

  **A settlement.** `settled`, a map of model to the tokens a result says that model used since the
  process's previous result, which is the whole of it: every model and subagent, output at its real
  figure. The meter adds the settlements up, and **a model's tokens are what the results say plus
  what was streamed under that model since the last one**:
  `settled[m] + (streamed[m] − streamed_at_settle[m])`. That equals the result at each result, keeps
  a call streamed after the last result (a run killed with none records what it streamed), and
  counts a call once however many results the process writes. Only this process's calls are in the
  sum, so a resumed run's usage is its own and never its session's running total.

  **Why not the larger of the two per model and kind**, which is what the meter did while every
  model weighed alike: it counts a call twice whenever the stream's name for a model and the
  result's key for it differ (an alias, a `[1m]` suffix), once under each. The rule here cannot.
  On the runs measured the results equal the stream on input and cache and exceed it on output, so
  the figure is the same. What it trusts is that a result holds every call streamed before it. A
  call the stream showed under no name (`nil`) and that no result's figure holds under one is
  therefore dropped at the next settlement rather than kept beside the result's own.

  `over?/2` is the whole of "forge stops a run itself": the runner asks it after every line and
  stops the process once usage has passed its budget. The call that crosses the line has already
  been paid for, and the process is stopped by a signal, so a run overshoots by what the harness
  streams before it ends: that call and anything already in flight. That is the cap working, as
  the dollar cap did, and it is not bounded at one call.
  """

  alias ForgeCore.Usage

  defstruct counted: %{},
            streamed: %{},
            settled: %{},
            streamed_at_settle: %{},
            context: nil

  # `counted` is message id to `{model, tokens}`; the three others are model (nil for a call that
  # named none) to tokens.
  @type t :: %__MODULE__{
          counted: %{String.t() => {String.t() | nil, Usage.tokens()}},
          streamed: %{(String.t() | nil) => Usage.tokens()},
          settled: %{(String.t() | nil) => Usage.tokens()},
          streamed_at_settle: %{(String.t() | nil) => Usage.tokens()},
          context: pos_integer() | nil
        }

  @doc "A meter that has counted nothing."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Takes one `usage` event's payload into the count."
  @spec observe(t(), map()) :: t()
  def observe(%__MODULE__{} = meter, %{message_id: id, tokens: tokens} = payload)
      when is_binary(id) do
    {seen_model, seen_tokens} = Map.get(meter.counted, id, {nil, Usage.empty()})
    seen = Usage.normalize(seen_tokens)
    now = Usage.normalize(tokens)
    model = model_name(Map.get(payload, :model)) || seen_model

    # Per kind the larger of the two, so a line that repeats a call with less than a line before
    # it (a partial write) cannot take tokens back.
    kept = Map.new(Usage.kinds(), fn kind -> {kind, max(seen[kind], now[kind])} end)
    added = Map.new(Usage.kinds(), fn kind -> {kind, kept[kind] - seen[kind]} end)

    %{
      meter
      | counted: Map.put(meter.counted, id, {model, kept}),
        streamed: add_to(meter.streamed, model, added),
        context: context(meter.context, payload, kept)
    }
  end

  def observe(%__MODULE__{} = meter, %{settled: %{} = by_model}) do
    settled =
      Enum.reduce(by_model, meter.settled, fn {model, used}, acc -> add_to(acc, model, used) end)

    %{meter | settled: settled, streamed_at_settle: meter.streamed}
  end

  def observe(%__MODULE__{} = meter, _payload), do: meter

  defp add_to(by_model, model, tokens),
    do: Map.update(by_model, model, Usage.normalize(tokens), &Usage.add(&1, tokens))

  defp model_name(name) when is_binary(name) and name != "", do: name
  defp model_name(_), do: nil

  # **The context of the last call the main thread made**: fresh input plus cache read plus cache
  # write — what the model was handed, and so how much of its window the session fills
  # (`docs/design/workflow-grammar-v1.md` § How a return starts). A subagent's call (a
  # `parent_tool_use_id`) is counted in the usage and is not the session's context, and nor is a
  # settlement (a result's spend, a compaction's included), which is no call and never reaches here.
  # A call that carries no input at all — the first line of a stream, before the call's usage is
  # known — does not replace a size already seen.
  defp context(previous, payload, kept) do
    size = kept.input + kept.cache_read + kept.cache_write

    cond do
      Map.get(payload, :parent_tool_use_id) != nil -> previous
      size > 0 -> size
      true -> previous
    end
  end

  @doc """
  The context of the last model call the main thread made, or nil when none was made
  (`docs/design/claude-code-events.md` § The size a run reports).
  """
  @spec context(t()) :: pos_integer() | nil
  def context(%__MODULE__{context: context}), do: context

  @doc "Weighted tokens counted so far: each model's tokens at its class, rounded once."
  @spec usage(t()) :: non_neg_integer()
  def usage(%__MODULE__{} = meter), do: Usage.weigh(tokens(meter), models(meter))

  @doc "Tokens counted so far, by kind."
  @spec tokens(t()) :: Usage.tokens()
  def tokens(%__MODULE__{} = meter) do
    meter
    |> parts()
    |> Enum.reduce(Usage.empty(), fn {_model, used}, acc -> Usage.add(acc, used) end)
  end

  @doc """
  Tokens counted so far, by the model that used them. A call that named no model is in no part
  here (`tokens/1` holds it, and `ForgeCore.Usage.remainder/2` finds it), and a part with no tokens
  is left out, so a model that was named and used nothing, such as `<synthetic>`, never shows.
  """
  @spec models(t()) :: Usage.models()
  def models(%__MODULE__{} = meter) do
    for {model, used} <- parts(meter),
        is_binary(model),
        Enum.any?(Usage.kinds(), &(used[&1] > 0)),
        into: %{} do
      {model, used}
    end
  end

  # Model to tokens: what the results say plus what was streamed under the model since the last.
  defp parts(meter) do
    models = Enum.uniq(Map.keys(meter.streamed) ++ Map.keys(meter.settled))

    for model <- models do
      settled = Map.get(meter.settled, model, Usage.empty())
      streamed = Map.get(meter.streamed, model, Usage.empty())
      at_settle = Map.get(meter.streamed_at_settle, model, Usage.empty())

      {model,
       Map.new(Usage.kinds(), fn kind ->
         {kind, settled[kind] + streamed[kind] - at_settle[kind]}
       end)}
    end
  end

  @doc """
  Whether usage has passed `budget`. A run with no budget (`nil`) is never over, and a run is over
  only when it has *passed* the line: using exactly the budget is not exceeding it.
  """
  @spec over?(t(), non_neg_integer() | nil) :: boolean()
  def over?(_meter, nil), do: false
  def over?(%__MODULE__{} = meter, budget), do: usage(meter) > budget
end
