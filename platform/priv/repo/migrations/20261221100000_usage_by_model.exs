defmodule Forge.Repo.Migrations.UsageByModel do
  @moduledoc """
  A run's tokens per model, and past Claude Code runs restated by model (ticket 120).

  `job_runs.models` is a map of model name to the tokens by kind that model used, null where nothing
  was kept per model. Usage is weighed by the class of the model that used the tokens
  (`ForgeCore.Usage`, `docs/design/capacity.md` § Usage in weighted tokens), and a run recorded
  before this has no model to weigh by, so `Forge.Jobs.Restate` reads the results the platform kept
  and recomputes each closed run from them, once, moving its job's and its ticket's usage by the
  difference, up or down. It writes one `usage.restated` event when any run was restated.

  The restate reads the weights as they are when this runs, which for a node that migrates after a
  later edit of the table are the later ones. That is accepted, not guarded.

  Going down drops the column and nothing else: the figures the restate replaced were counted at one
  price for every model and are not kept, so a rollback leaves the restated usage as it is.
  """

  use Ecto.Migration

  def up do
    alter table(:job_runs) do
      add :models, :map
    end

    flush()
    Forge.Jobs.Restate.run(repo())
  end

  def down do
    alter table(:job_runs) do
      remove :models
    end
  end
end
