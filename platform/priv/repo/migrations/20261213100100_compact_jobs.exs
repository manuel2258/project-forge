defmodule Forge.Repo.Migrations.CompactJobs do
  use Ecto.Migration

  # The diffs `StripChangesetDiffs` took out of the specs are dead space until the table is
  # rewritten; this gives it back to the disk, as `CompactEvents` does for the event log. `VACUUM`
  # cannot run inside a transaction, so this migration has none and takes no migration lock. It
  # holds `jobs` for its duration, which is why the release that carries it is deployed while the
  # platform is not serving.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up, do: execute("VACUUM (FULL, ANALYZE) jobs")

  # A rewrite has nothing to undo.
  def down, do: :ok
end
