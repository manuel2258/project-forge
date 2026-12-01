defmodule Forge.ImageBuilds.Runner do
  @moduledoc """
  Carries running image builds forward (`Forge.ImageBuilds`), ticking every ten seconds while any
  is running, **every ten minutes while a builder may still be left** (`ImageBuilds.tidy/0`), and
  sleeping when neither is so. Started next to the scheduler, so it runs where jobs run.

  **A restart picks up the rows still running** in `init/1`, so a platform stopped mid-build
  carries on rather than leaving a builder to be found by the sweep alone. Its first tick also
  tidies, which is how builders left before a deploy are asked for again.

  What to do next is `next_wake/2` and `tidy_due?/2`, pure and tested alone. The tick itself is tested
  by calling `handle_info/2` as a function in the test's own process, against the sandbox: it writes
  nothing global, and its timer is sent to the caller.
  """

  use GenServer

  alias Forge.ImageBuilds

  @tick_ms 10_000
  @tidy_ms :timer.minutes(10)

  @doc "How often a running build is looked at, in milliseconds; the page that draws it asks as often."
  @spec tick_ms() :: pos_integer()
  def tick_ms, do: @tick_ms

  @doc "How often a builder that may be left is asked for again, in milliseconds."
  @spec tidy_ms() :: pos_integer()
  def tidy_ms, do: @tidy_ms

  @doc """
  When to wake next: soon while a build runs, slowly while only a builder may be left, never when
  neither is so. **A runner with nothing to do asks the provider for nothing.**
  """
  @spec next_wake(non_neg_integer(), boolean()) :: pos_integer() | nil
  def next_wake(running, _pending) when running > 0, do: @tick_ms
  def next_wake(0, true), do: @tidy_ms
  def next_wake(0, false), do: nil

  @doc "Whether the builders left are asked for again now: at the start, and a full interval after the last time."
  @spec tidy_due?(integer() | nil, integer()) :: boolean()
  def tidy_due?(nil, _now), do: true
  def tidy_due?(last, now), do: now - last >= @tidy_ms

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Wakes the runner now, because a build was just started. Nothing if it is not running."
  @spec poke() :: :ok
  def poke do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, :tick)
    end

    :ok
  end

  @impl GenServer
  def init(_opts) do
    send(self(), :tick)
    {:ok, %{timer: nil, last_tidy: nil}}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    running = ImageBuilds.advance_all()
    now = System.monotonic_time(:millisecond)

    {pending, last_tidy} =
      if tidy_due?(state.last_tidy, now),
        do: {ImageBuilds.tidy(), now},
        else: {ImageBuilds.pending?(), state.last_tidy}

    timer =
      case next_wake(running, pending) do
        nil -> nil
        ms -> Process.send_after(self(), :tick, ms)
      end

    {:noreply, %{state | timer: timer, last_tidy: last_tidy}}
  end
end
