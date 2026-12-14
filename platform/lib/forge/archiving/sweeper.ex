defmodule Forge.Archiving.Sweeper do
  @moduledoc """
  Runs `Forge.Archiving.Run.run/1` once a day, the first time ten minutes after boot
  (`first_after_ms`) so that a deploy does not archive before it is serving. It runs where the
  scheduler does and is off in the suite, which calls the function. **The one sweeper and the one
  daily schedule** the harness stream's sweep used to have of its own
  (`docs/design/storage.md` § Retention and archiving).
  """

  use GenServer

  require Logger

  alias Forge.Archiving
  alias Forge.Archiving.Run

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :run, Archiving.first_after_ms())
    {:ok, nil}
  end

  @impl true
  def handle_info(:run, state) do
    result = Run.run()

    Logger.info(
      "archive: #{result["archived"]} archived, #{result["failed"]} failed, " <>
        "#{result["sessions_files"]} old session file(s) removed"
    )

    schedule()
    {:noreply, state}
  rescue
    error ->
      Logger.error("archive: run failed: #{Exception.message(error)}")
      schedule()
      {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :run, Archiving.every_ms())
end
