defmodule ForgeTest.Telemetry do
  @moduledoc """
  Telemetry handlers a test attaches for itself (`docs/design/testing.md` § No global state).

  `:telemetry.attach/4` is global: a handler one test attaches hears every other test's events,
  and the guard refuses the call. `attach/4` and `attach_many/4` take the same arguments and keep
  the handler **for the calling test**: one router handler per event, attached once, for the whole
  run, by a process the guard does not watch, calls a test's function only for an event emitted by
  that test or a process it started (`ForgeTest.Owner`). An event from a process no test owns (the
  endpoint's own acceptor) reaches every handler for that event, which each already filters.
  The handler is detached when the test ends.
  """

  alias ForgeTest.Owner

  @table :forge_test_telemetry

  @doc "Called once from `test_helper.exs`."
  def start do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :bag, read_concurrency: true])
      parent = self()

      spawn(fn ->
        Process.register(self(), __MODULE__)
        send(parent, :router_ready)
        loop(MapSet.new())
      end)

      receive do
        :router_ready -> :ok
      end
    end

    :ok
  end

  @doc "`:telemetry.attach/4`, for the calling test."
  @spec attach(term(), [atom()], function(), term()) :: :ok
  def attach(id, event, fun, config), do: attach_many(id, [event], fun, config)

  @doc "`:telemetry.attach_many/4`, for the calling test."
  @spec attach_many(term(), [[atom()]], function(), term()) :: :ok
  def attach_many(id, events, fun, config) do
    owner =
      case Owner.info(self()) do
        nil ->
          raise ArgumentError, "ForgeTest.Telemetry.attach is called from a process no test owns"

        info ->
          info.pid
      end

    ref = make_ref()
    send(router(), {:ensure, self(), ref, events})

    receive do
      {^ref, :ok} -> :ok
    end

    for event <- events, do: :ets.insert(@table, {event, id, owner, fun, config})
    ExUnit.Callbacks.on_exit(fn -> detach(id) end)
    :ok
  end

  @doc "`:telemetry.detach/1`."
  @spec detach(term()) :: :ok | {:error, :not_found}
  def detach(id) do
    case :ets.match_object(@table, {:_, id, :_, :_, :_}) do
      [] ->
        {:error, :not_found}

      rows ->
        Enum.each(rows, &:ets.delete_object(@table, &1))
        :ok
    end
  end

  @doc false
  # The router handler: runs in the process that emitted the event.
  def route(event, measurements, metadata, _config) do
    emitter = Owner.info(self())

    for {_event, _id, owner, fun, config} <- :ets.lookup(@table, event),
        emitter == nil or emitter.pid == owner do
      try do
        fun.(event, measurements, metadata, config)
      catch
        _kind, _reason -> :ok
      end
    end

    :ok
  end

  defp router do
    # The router is the process spawned in `start/0`; found by its registered name.
    Process.whereis(__MODULE__) || raise "ForgeTest.Telemetry.start/0 was not called"
  end

  defp loop(attached) do
    receive do
      {:ensure, from, ref, events} ->
        attached =
          Enum.reduce(events, attached, fn event, acc ->
            if MapSet.member?(acc, event) do
              acc
            else
              :telemetry.attach({__MODULE__, event}, event, &__MODULE__.route/4, nil)
              MapSet.put(acc, event)
            end
          end)

        send(from, {ref, :ok})
        loop(attached)
    end
  end
end
