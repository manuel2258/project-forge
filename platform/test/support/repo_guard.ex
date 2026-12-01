defmodule Forge.RepoGuard do
  @moduledoc """
  Tells `ForgeTest.Guard` that a test queried the database (`docs/design/testing.md` § The guard).

  A query is not a call the tracer can see by name — Postgrex is a pool of processes — but Ecto
  emits `[:forge, :repo, :query]` in the process that made it, so the handler asks the guard from
  there. The handler only records: telemetry detaches a handler that raises, and a detached guard
  would be a guard that stopped without saying so.

  It attaches once, from `test_helper.exs`, which is not a test and so writes no test's state.
  """

  def attach do
    :telemetry.attach(
      "forge-test-guard-database",
      [:forge, :repo, :query],
      &__MODULE__.handle/4,
      nil
    )
  end

  @doc false
  def handle(_event, _measurements, _metadata, _config) do
    ForgeTest.Guard.note(:database, self())
  end
end
