defmodule Forge.Repo.Migrations.RestateClaudeUsage do
  @moduledoc """
  Past Claude Code runs' output tokens, restated from the results the platform kept (ticket 122).

  A worker took a run's output from the placeholders on the lines it streamed, so every Claude
  run since 0.20.0 recorded a fraction of what it wrote. `Forge.Jobs.Restate` says how a run is
  restated and what is left as it is; this runs it once, and writes one `usage.restated` event with
  how many runs moved and by how much. Nothing is added to the schema.

  Not reversible: the figures it replaced were wrong, and are not kept.
  """

  use Ecto.Migration

  def up, do: Forge.Jobs.Restate.run(repo())

  def down, do: :ok
end
