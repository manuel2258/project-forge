defmodule ForgeTest.TelemetryTest do
  @moduledoc """
  The router that keeps a telemetry handler for the test that attached it
  (`ForgeTest.Telemetry`, `docs/design/testing.md` § No global state): a handler hears its own
  test's events and a stranger's, never another test's.
  """

  use Forge.Case, tier: :unit

  alias ForgeTest.Telemetry

  @event [:forge_kit, :telemetry, :probe]

  defp listen(id) do
    me = self()

    Telemetry.attach(
      id,
      @event,
      fn _event, measures, meta, to -> send(to, {:heard, measures, meta}) end,
      me
    )
  end

  # Emits `@event` from a process the test did not start, and waits until it has.
  defp emit_from(pid) do
    me = self()
    send(pid, {:emit, me})
    assert_receive :emitted
  end

  defp emitter do
    spawn(fn ->
      receive do
        {:emit, to} ->
          :telemetry.execute(@event, %{n: 1}, %{from: :other})
          send(to, :emitted)
      end
    end)
  end

  test "a handler hears what its own test emits" do
    listen("kit-own-#{System.unique_integer([:positive])}")
    :telemetry.execute(@event, %{n: 1}, %{from: :me})
    assert_received {:heard, %{n: 1}, %{from: :me}}
  end

  test "a handler does not hear another test's events" do
    listen("kit-other-#{System.unique_integer([:positive])}")

    other = emitter()
    ForgeTest.Owner.register(other, tier: :unit, module: __MODULE__, test: :other)
    on_exit(fn -> ForgeTest.Owner.unregister(other) end)

    emit_from(other)
    refute_received {:heard, _, _}
  end

  test "a process no test owns is heard by every handler" do
    listen("kit-stranger-#{System.unique_integer([:positive])}")
    emit_from(emitter())
    assert_received {:heard, %{n: 1}, %{from: :other}}
  end

  test "a detached handler hears nothing, and detaching twice says so" do
    id = "kit-detach-#{System.unique_integer([:positive])}"
    listen(id)
    assert :ok = Telemetry.detach(id)
    assert {:error, :not_found} = Telemetry.detach(id)
    :telemetry.execute(@event, %{n: 1}, %{from: :me})
    refute_received {:heard, _, _}
  end
end
