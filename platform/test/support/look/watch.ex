defmodule Forge.Look.Watch do
  @moduledoc """
  What the browser cannot report: the server's side of a look (`docs/design/look.md` § What fails
  a step).

  A LiveView that raises in `mount` shows the browser a reconnecting page, not an error, and a 500
  is a page that looks like any page. So the platform is listened to as well: a status of 500 or
  more at the endpoint, an exception in a LiveView's `mount`, `handle_params` or `handle_event`
  (or a component's), and any error-level log report — which is what a crashed LiveView process
  makes. The runner drains the list after each step and fails the step naming what happened.

  Telemetry and the logger are global, so **the handlers are installed once and every event is filed
  under whose it is**: the test that owns the process it happened in (`ForgeTest.Owner`, which a
  request's process and a LiveView's are allowed to by `Forge.TestOwnerPlug`), or `:global` for the
  look tool's own run, where no test exists. A look listens to its own key (`attach/0`), drains its own
  (`drain/0`) and stops (`detach/0`) without touching anyone else's, so looks run side by side.
  `install/0` is the only call that writes global state: `test_helper.exs` makes it before any test
  starts, and `attach/0` makes it where no helper did (the tool).
  """

  @table __MODULE__
  @telemetry_id "forge-look-watch"
  @logger_id :forge_look_watch
  @exceptions [
    [:phoenix, :live_view, :mount, :exception],
    [:phoenix, :live_view, :handle_params, :exception],
    [:phoenix, :live_view, :handle_event, :exception],
    [:phoenix, :live_component, :handle_event, :exception]
  ]

  @doc """
  Attaches the handlers and makes the table, once for the VM. The process that calls it owns the
  table, so it is the helper's of a suite, or the look tool's own.
  """
  @spec install() :: :ok
  def install do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :duplicate_bag])

      :telemetry.attach(
        @telemetry_id <> "-stop",
        [:phoenix, :endpoint, :stop],
        &__MODULE__.handle_stop/4,
        nil
      )

      :telemetry.attach_many(
        @telemetry_id <> "-exception",
        @exceptions,
        &__MODULE__.handle_exception/4,
        nil
      )

      _ = :logger.add_handler(@logger_id, __MODULE__, %{level: :error})
    end

    :ok
  end

  @doc "Start listening for the calling process's own (or the tool's) events. Idempotent."
  @spec attach() :: :ok
  def attach do
    install()
    :ets.insert(@table, {{:listening, key()}})
    :ets.match_delete(@table, {key(), :_, :_})
    :ok
  end

  @doc "Stop listening for the caller's own events and drop what was recorded for it."
  @spec detach() :: :ok
  def detach do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_object(@table, {{:listening, key()}})
      :ets.match_delete(@table, {key(), :_, :_})
    end

    :ok
  end

  @doc "What has happened for the caller since the last drain, oldest first, and forget it."
  @spec drain() :: [String.t()]
  def drain do
    if :ets.whereis(@table) == :undefined do
      []
    else
      key = key()
      rows = :ets.match_object(@table, {key, :_, :_})
      :ets.match_delete(@table, {key, :_, :_})
      rows |> Enum.sort() |> Enum.map(fn {_key, _seq, text} -> text end)
    end
  end

  # Whose an event is: the test the calling process belongs to, or the tool's own run.
  defp key do
    case ForgeTest.Owner.owner(self()) do
      nil -> :global
      test -> test
    end
  end

  @doc false
  def handle_stop(_event, _measurements, %{conn: %{status: status} = conn}, _config)
      when is_integer(status) and status >= 500 do
    record("the server answered #{status} for #{conn.method} #{conn.request_path}")
  end

  def handle_stop(_event, _measurements, _metadata, _config), do: :ok

  # A miss is an answer, not a crash: a page that raises `Ecto.NoResultsError` for a row it cannot
  # see renders the not-found page (`ui.md` § Not found), which a look photographs. Whatever has a
  # status under 500 is the platform answering; the endpoint's status still records a 500.
  @doc false
  def handle_exception(event, _measurements, metadata, _config) do
    if answer?(metadata), do: :ok, else: exception(event, metadata)
  end

  defp answer?(%{kind: :error, reason: reason}) when is_exception(reason),
    do: Plug.Exception.status(reason) < 500

  defp answer?(_metadata), do: false

  defp exception(event, metadata) do
    callback = event |> Enum.slice(1..-2//1) |> Enum.map_join(" ", &to_string/1)
    reason = metadata |> Map.get(:reason, Map.get(metadata, :kind, :error)) |> inspect(limit: 5)
    record("#{callback} raised: #{String.slice(reason, 0, 300)}")
  end

  # The `:logger` handler callback.
  @doc false
  def log(%{msg: msg}, _config), do: record("error logged: " <> format(msg))

  defp format({:string, text}), do: text |> IO.chardata_to_string() |> clip()
  defp format({:report, report}), do: report |> inspect(limit: 8) |> clip()
  defp format({fmt, args}), do: fmt |> :io_lib.format(args) |> IO.chardata_to_string() |> clip()
  defp clip(text), do: String.slice(text, 0, 300)

  defp record(text) do
    if :ets.whereis(@table) != :undefined and :ets.member(@table, {:listening, key()}),
      do: :ets.insert(@table, {key(), System.unique_integer([:monotonic]), text})

    :ok
  end
end
