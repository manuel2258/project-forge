defmodule Forge.Repo.Migrations.OwnWorkflow do
  @moduledoc """
  A ticket that may change its own workflow (`docs/design/own-workflow.md`, ticket 108).

  - `workflow_edits`: the switch a person turns, off for every ticket that exists.
  - `workflow_from`: where the pin was read from, `default` (the default branch, or any commit the
    platform reads for a ticket as it reads one at admission) or `branch` (the ticket's own branch).
    The merge guard follows it and not the switch.
  - `baseline_secrets`: the names of the secrets the workflow of the ticket's last pin from the
    default branch hands out, set at the first pin read from the branch and null while the pin is the
    default branch's own. A change read from the branch may name no secret outside it.

  No backfill: every existing row is `default` with no baseline. The check says what the changesets
  say, behind them: a pin from the branch has a baseline and one from the default branch has none.
  """

  use Ecto.Migration

  def change do
    alter table(:tickets) do
      add :workflow_edits, :boolean, null: false, default: false
      add :workflow_from, :text, null: false, default: "default"
      add :baseline_secrets, {:array, :text}
    end

    create constraint(:tickets, :tickets_workflow_from_known,
             check: "workflow_from IN ('default', 'branch')"
           )

    create constraint(:tickets, :tickets_baseline_follows_branch_pin,
             check: "(workflow_from = 'branch') = (baseline_secrets IS NOT NULL)"
           )
  end
end
