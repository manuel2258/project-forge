defmodule ForgeWorker.Job.Meter do
  @moduledoc """
  Counts what a run uses, in weighted tokens (`ForgeCore.Usage`;
  `docs/design/capacity.md` § Usage in weighted tokens), from two things a harness driver emits as
  `usage` events.

  **A call's lines.** `message_id` and `tokens` by kind, for each model call the driver sees.
  **One call is counted once**: Claude Code's stream repeats a call across several `assistant`
  lines, so the meter keeps what it has counted per `message_id` and a repeated line adds only its
  increase (per kind, never a decrease). A subagent's lines count like any other, because they
  carry their own ids. **Those lines are not the whole of a call**: Claude Code writes each one
  before the call's last figures arrive, so `output` on them is the start-of-message placeholder
  (a few tokens), and a call or two the stream never shows are missing from the other kinds too.

  **A settlement.** `settled`, the tokens a result says the process used since its previous
  result, which is the whole of it: every model and subagent, output at its real figure. The meter
  adds the settlements up and a run's tokens, per kind, are the calls streamed plus whatever the
  settlements hold above what had been streamed at the last one. That equals the result at each
  result, keeps a call streamed after the last result (a run killed with none records what it
  streamed), and counts a call once however many results the process writes. Only this process's
  calls are in the sum, so a resumed run's usage is its own and never its session's running total.

  `over?/2` is the whole of "forge stops a run itself": the runner asks it after every line and
  stops the process once usage has passed its budget. The call that crosses the line has already
  been paid for, and the process is stopped by a signal, so a run overshoots by what the harness
  streams before it ends: that call and anything already in flight. That is the cap working, as
  the dollar cap did, and it is not bounded at one call.
  """

  alias ForgeCore.Usage

  defstruct counted: %{},
            streamed: %{input: 0, cache_write: 0, cache_read: 0, output: 0},
            settled: %{input: 0, cache_write: 0, cache_read: 0, output: 0},
            streamed_at_settle: %{input: 0, cache_write: 0, cache_read: 0, output: 0},
            context: nil

  @type t :: %__MODULE__{
          counted: %{String.t() => Usage.tokens()},
          streamed: Usage.tokens(),
          settled: Usage.tokens(),
          streamed_at_settle: Usage.tokens(),
          context: pos_integer() | nil
        }

  @doc "A meter that has counted nothing."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Takes one `usage` event's payload into the count."
  @spec observe(t(), map()) :: t()
  def observe(%__MODULE__{} = meter, %{message_id: id, tokens: tokens} = payload)
      when is_binary(id) do
    seen = Usage.normalize(Map.get(meter.counted, id))
    now = Usage.normalize(tokens)

    # Per kind the larger of the two, so a line that repeats a call with less than a line before
    # it (a partial write) cannot take tokens back.
    kept = Map.new(Usage.kinds(), fn kind -> {kind, max(seen[kind], now[kind])} end)
    added = Map.new(Usage.kinds(), fn kind -> {kind, kept[kind] - seen[kind]} end)

    %{
      meter
      | counted: Map.put(meter.counted, id, kept),
        streamed: Usage.add(meter.streamed, added),
        context: context(meter.context, payload, kept)
    }
  end

  def observe(%__MODULE__{} = meter, %{settled: %{} = tokens}) do
    %{meter | settled: Usage.add(meter.settled, tokens), streamed_at_settle: meter.streamed}
  end

  def observe(%__MODULE__{} = meter, _payload), do: meter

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

  @doc "Weighted tokens counted so far."
  @spec usage(t()) :: non_neg_integer()
  def usage(%__MODULE__{} = meter), do: meter |> tokens() |> Usage.weigh()

  @doc "Tokens counted so far, by kind."
  @spec tokens(t()) :: Usage.tokens()
  def tokens(%__MODULE__{} = meter) do
    Map.new(Usage.kinds(), fn kind ->
      # Never below what was streamed; above it by what the settlements hold beyond the stream as
      # it stood at the last one.
      {kind, meter.streamed[kind] + max(0, meter.settled[kind] - meter.streamed_at_settle[kind])}
    end)
  end

  @doc """
  Whether usage has passed `budget`. A run with no budget (`nil`) is never over, and a run is over
  only when it has *passed* the line: using exactly the budget is not exceeding it.
  """
  @spec over?(t(), non_neg_integer() | nil) :: boolean()
  def over?(_meter, nil), do: false
  def over?(%__MODULE__{} = meter, budget), do: usage(meter) > budget
end
