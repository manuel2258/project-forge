defmodule ForgeTest.Log do
  @moduledoc """
  Seeing a line below the suite's level without lowering anyone else's (`docs/design/testing.md` §
  No global state).

  The suite runs at `:warning`, and a test that checks what is logged at `:info` or `:debug` (that
  nothing carries a secret, that a probe is not logged) used to lower the node's level with
  `Logger.configure/1`, which every other test then saw and which kept the module alone in the run.
  `Logger.put_process_level/2` does not do it: the primary level of Erlang's logger drops the event
  before the process is asked.

  So the primary level is `:debug` (`config/test.exs`) and **a primary filter drops what the suite
  does not want**: a line at `:warning` or above passes, and a line below it passes only from a
  process that said it is being watched (`watch/0`, which sets `forge_test_debug: true` in that
  process's logger metadata, which every line it logs carries). `install/0` adds the filter; a
  project's `test_helper.exs` calls it.
  """

  @id :forge_test_level
  @key :forge_test_debug

  @doc "Adds the primary filter, once."
  @spec install() :: :ok
  def install do
    case :logger.add_primary_filter(@id, {&__MODULE__.filter/2, []}) do
      :ok -> :ok
      {:error, {:already_exist, @id}} -> :ok
    end
  end

  @doc "The calling process's lines are kept at every level from now on, and no other process's."
  @spec watch() :: :ok
  def watch do
    Logger.metadata([{@key, true}])
  end

  @doc false
  @spec filter(:logger.log_event(), term()) :: :logger.filter_return()
  def filter(%{level: level, meta: meta} = event, _extra) do
    if :logger.compare_levels(level, :warning) in [:gt, :eq] or Map.get(meta, @key) == true,
      do: event,
      else: :stop
  end
end
