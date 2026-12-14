defmodule Forge.Repo.Migrations.Archives do
  use Ecto.Migration

  # What archiving a ticket needs to remember (`docs/design/storage.md` § Retention and archiving).
  #
  # `tickets.closed_at` is when the ticket last became done or cancelled, kept by
  # `Ticket.progress_changeset/2` from now on and backfilled here from the event that said so
  # (else the row's own `updated_at`). `blob_bytes` on a ticket and on a job is the size of the
  # blobs it holds, kept when one is written or deleted so that no page walks the store; null means
  # *not counted yet*, which the archive's first run fixes, and is what every row that exists now
  # is: a row made from here on starts at 0, which is true of it (the default is set after the
  # columns are added, so it does not fill the rows that exist). `jobs.sessions_pruned` is false while a
  # job may hold a session snapshot older than the one its row names: every row there is, until a
  # run has looked, and a command never holds one.
  def up do
    alter table(:tickets) do
      add :closed_at, :utc_datetime
      add :blob_bytes, :bigint
    end

    execute("""
    UPDATE tickets t
    SET closed_at = COALESCE(
      (SELECT e.inserted_at FROM events e
       WHERE e.ticket_id = t.id AND e.type IN ('ticket.done', 'ticket.cancelled')
       ORDER BY e.seq DESC LIMIT 1),
      t.updated_at)
    WHERE t.status IN ('done', 'cancelled')
    """)

    alter table(:jobs) do
      add :blob_bytes, :bigint
      add :sessions_pruned, :boolean, null: false, default: false
    end

    execute("ALTER TABLE tickets ALTER COLUMN blob_bytes SET DEFAULT 0")
    execute("ALTER TABLE jobs ALTER COLUMN blob_bytes SET DEFAULT 0")

    execute("UPDATE jobs SET sessions_pruned = TRUE WHERE kind = 'command'")
    execute("ALTER TABLE jobs ALTER COLUMN sessions_pruned SET DEFAULT TRUE")

    create table(:archives, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :ticket_id, references(:tickets, type: :binary_id, on_delete: :restrict)
      add :job_id, references(:jobs, type: :binary_id, on_delete: :restrict)
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict), null: false
      add :generation, :integer, null: false, default: 1
      add :pack_key, :string
      add :old_pack_key, :string
      add :pack_bytes, :bigint, null: false, default: 0
      add :packed_count, :integer, null: false, default: 0
      add :packed_bytes, :bigint, null: false, default: 0
      add :removed_count, :integer, null: false, default: 0
      add :removed_bytes, :bigint, null: false, default: 0
      add :kept_count, :integer, null: false, default: 0
      add :kept_bytes, :bigint, null: false, default: 0
      add :restored_bytes, :bigint, null: false, default: 0
      add :archived_at, :utc_datetime, null: false
      add :state, :string, null: false, default: "packed"
      add :settled, :boolean, null: false, default: true
      add :repack, :boolean, null: false, default: false
      add :unpacked_until, :utc_datetime
      add :unpacked_at, :utc_datetime
      add :unpacked_by, :map

      timestamps(type: :utc_datetime)
    end

    create unique_index(:archives, [:ticket_id], where: "ticket_id IS NOT NULL")
    create unique_index(:archives, [:job_id], where: "job_id IS NOT NULL")
    create index(:archives, [:settled], where: "NOT settled")

    create constraint(:archives, :archives_one_subject,
             check: "(ticket_id IS NULL) <> (job_id IS NULL)"
           )

    create constraint(:archives, :archives_state, check: "state IN ('packed', 'unpacked')")

    create table(:archive_entries, primary_key: false) do
      add :key, :string, primary_key: true, size: 512
      add :archive_id, references(:archives, type: :binary_id, on_delete: :restrict), null: false
      add :state, :string, null: false
      add :size, :bigint, null: false
      add :content_hash, :string

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:archive_entries, [:archive_id])

    create constraint(:archive_entries, :archive_entries_state,
             check: "state IN ('packed', 'removed')"
           )
  end

  def down do
    drop table(:archive_entries)
    drop table(:archives)

    alter table(:jobs) do
      remove :sessions_pruned
      remove :blob_bytes
    end

    alter table(:tickets) do
      remove :blob_bytes
      remove :closed_at
    end
  end
end
