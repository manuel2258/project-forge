defmodule Forge.Repo.Migrations.Backlog do
  @moduledoc """
  One backlog (`docs/design/ticket-proposals.md`, `docs/design/ui.md` § The backlog page, ticket 127).

  - `tickets.priority`: 1 high, 2 normal, 3 low. Every ticket that exists is normal. Ordering by
    `(priority, position)` is the priority order.
  - `ticket_dependencies`: a ticket waits on another until that one is done. The row says who
    depends on whom; the event says who made it so.
  - `queued_proposals`: one row per proposal whose current wait began after this release. A
    proposal is a queue item when it is open and has a row, so the proposals open now — which have
    none, and are deliberately not backfilled — stay in the Proposals view.
  """

  use Ecto.Migration

  def change do
    alter table(:tickets) do
      add :priority, :smallint, null: false, default: 2
    end

    create constraint(:tickets, :tickets_priority_known, check: "priority IN (1, 2, 3)")

    create table(:ticket_dependencies, primary_key: false) do
      add :ticket_id, references(:tickets, type: :binary_id, on_delete: :delete_all), null: false

      add :depends_on_id, references(:tickets, type: :binary_id, on_delete: :delete_all),
        null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:ticket_dependencies, [:ticket_id, :depends_on_id])
    create index(:ticket_dependencies, [:depends_on_id])

    create constraint(:ticket_dependencies, :ticket_dependencies_not_itself,
             check: "ticket_id <> depends_on_id"
           )

    create table(:queued_proposals, primary_key: false) do
      add :artifact_id, references(:artifacts, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :since, :utc_datetime, null: false
    end

    create index(:queued_proposals, [:project_id])
  end
end
