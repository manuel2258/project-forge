defmodule Forge.Repo.Migrations.CredentialPlans do
  @moduledoc """
  A credential's plan and, for a custom one, its two weights
  (`docs/design/credentials.md` § A credential's plan, ticket 116).

  **The column is `weight_plan` and not `plan`**: `credentials.plan` is what a ChatGPT login says of
  itself, display only, and is a different thing. Every existing row is *not set* (null), which
  counts as 1 · 1, so nothing a pool draws or picks changes until an owner sets a plan.

  The checks say what the changeset says, behind it: the plan is null or one of the six stored
  keys, the weights are set exactly when the plan is `custom`, and each is above 0 and at most 100.
  `weight_plan = 'custom'` alone is null on a null plan, and a check that is null passes — hence the
  `coalesce`.
  """

  use Ecto.Migration

  @plans ~w(pro max ultra team_standard team_premium custom)

  def change do
    alter table(:credentials) do
      add :weight_plan, :text
      add :weight_five_hour, :decimal, precision: 5, scale: 2
      add :weight_weekly, :decimal, precision: 5, scale: 2
    end

    create constraint(:credentials, :weight_plan_known,
             check:
               "weight_plan IS NULL OR weight_plan IN (" <>
                 Enum.map_join(@plans, ", ", &"'#{&1}'") <> ")"
           )

    create constraint(:credentials, :weights_when_custom,
             check:
               "(coalesce(weight_plan = 'custom', false) AND weight_five_hour IS NOT NULL AND weight_weekly IS NOT NULL) " <>
                 "OR (NOT coalesce(weight_plan = 'custom', false) AND weight_five_hour IS NULL AND weight_weekly IS NULL)"
           )

    create constraint(:credentials, :weights_in_range,
             check:
               "(weight_five_hour IS NULL OR (weight_five_hour > 0 AND weight_five_hour <= 100)) " <>
                 "AND (weight_weekly IS NULL OR (weight_weekly > 0 AND weight_weekly <= 100))"
           )
  end
end
