defmodule Forge.Repo.Migrations.QueueSnoozes do
  @moduledoc """
  A person's snooze of one item of their queue (`docs/design/ui.md` § Snoozing).

  One row per person and item: `ref` is the reference `Forge.Queue` builds for one wait, so a new
  wait on the same ticket has a new reference and is not snoozed. `until` null is *until I bring it
  back*. `project_id` and `ticket_id` say what the item is about, so that losing a project can
  forget the snoozes of its items; both are null for the accounts item. A delete of a user, project
  or ticket takes the rows with it.
  """

  use Ecto.Migration

  def up do
    create table(:queue_snoozes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, on_delete: :delete_all, type: :binary_id), null: false
      add :ref, :text, null: false
      add :project_id, references(:projects, on_delete: :delete_all, type: :binary_id)
      add :ticket_id, references(:tickets, on_delete: :delete_all, type: :binary_id)
      add :until, :utc_datetime
      add :choice, :text, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:queue_snoozes, [:user_id, :ref])
    create index(:queue_snoozes, [:project_id])
    create index(:queue_snoozes, [:ticket_id])

    create constraint(:queue_snoozes, :choice_known,
             check: "choice IN ('hour','four_hours','evening','tomorrow','forever','picked')"
           )

    create constraint(:queue_snoozes, :ref_length, check: "char_length(ref) BETWEEN 1 AND 200")
  end

  def down do
    drop table(:queue_snoozes)
  end
end
