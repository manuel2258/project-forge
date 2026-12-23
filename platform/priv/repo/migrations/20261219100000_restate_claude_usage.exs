defmodule Forge.Repo.Migrations.RestateClaudeUsage do
  @moduledoc """
  Past Claude Code runs' output tokens, restated from the results the platform kept (ticket 122).

  A worker took a run's output from the placeholders on the lines it streamed, so every Claude
  run since 0.20.0 recorded a fraction of what it wrote. `Forge.Jobs.Restate` says how a run is
  restated and what is left as it is; this runs it once, and writes one `usage.restated` event with
  how many runs moved and by how much. Nothing is added to the schema.

  Not reversible: the figures it replaced were wrong, and are not kept.

  **It does nothing any more** (ticket 120). `Forge.Jobs.Restate` now restates by model, which needs
  `job_runs.models`, a column the migration after this one adds: on a node older than 0.36.0 this
  would run it before the column exists. Its rule is the first half of the one `usage_by_model`
  runs (the tokens a run ends with are the larger of what it recorded and what its results hold,
  per kind, either way), so a node that skips it reaches the same figures; see `Forge.Jobs.Restate`.
  A node that already ran it keeps what it did, and `usage_by_model` restates those runs again by
  model.
  """

  use Ecto.Migration

  def up, do: :ok

  def down, do: :ok
end
