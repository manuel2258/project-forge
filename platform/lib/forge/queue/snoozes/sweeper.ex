defmodule Forge.Queue.Snoozes.Sweeper do
  @moduledoc """
  Runs `Forge.Queue.Snoozes.sweep/0` once a day, the first time ten minutes after boot so that a
  deploy does not sweep before it is serving. It deletes the snoozes of items that stopped waiting.
  Housekeeping only: a stale reference never matches an item again, so nothing a person sees
  depends on it. Runs where the scheduler does and is off in the suite, which calls the function.
  """

  use GenServer

  require Logger

  @first :timer.minutes(10)
  @every :timer.hours(24)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :sweep, @first)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    case Forge.Queue.Snoozes.sweep() do
      0 -> :ok
      rows -> Logger.info("queue: swept #{rows} snooze(s) of items that stopped waiting")
    end

    Process.send_after(self(), :sweep, @every)
    {:noreply, state}
  rescue
    error ->
      Logger.error("queue: snooze sweep failed: #{Exception.message(error)}")
      Process.send_after(self(), :sweep, @every)
      {:noreply, state}
  end
end
