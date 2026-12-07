defmodule Forge.Repo.Migrations.CredentialRules do
  @moduledoc """
  Rules and rulesets that rank a credential, and the ruleset a credential follows
  (`docs/design/credentials.md` § Rules and rulesets).

  **The keys are composite with `user_id`.** A ruleset holds only its owner's rules and a credential
  follows only its owner's ruleset, and the database says so behind the context's own guard: a row
  naming somebody else's is refused whatever reached it.

  **The deletes that matter are `no action`, not `restrict`.** Deleting a user cascades to their
  credentials, rules and rulesets in one statement, and `restrict` is checked at once, so it would
  fail on whichever order the cascade happens to run in; `no action` is checked when the statement
  is done, when nothing is left to point at anything.

  Written with `execute` so that each constraint is spelled out where it is read, and does not
  depend on what the pinned `ecto_sql` generates.
  """

  use Ecto.Migration

  @kinds ~w(always days hours dates resets_within window_used used_today project chat_or_job model)

  def up do
    create table(:credential_rules, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, on_delete: :delete_all, type: :binary_id), null: false
      add :name, :text, null: false
      add :condition, :map, null: false
      add :off, :boolean, null: false, default: false
      add :priority, :smallint

      timestamps(type: :utc_datetime)
    end

    create unique_index(:credential_rules, [:user_id, :name])
    create unique_index(:credential_rules, [:id, :user_id])

    create constraint(:credential_rules, :name_length,
             check: "char_length(name) BETWEEN 1 AND 100"
           )

    create constraint(:credential_rules, :effect,
             check:
               "(off AND priority IS NULL) OR (NOT off AND priority IS NOT NULL AND priority BETWEEN 0 AND 99)"
           )

    create constraint(:credential_rules, :condition_kind,
             check: "condition->>'kind' IN (" <> Enum.map_join(@kinds, ", ", &"'#{&1}'") <> ")"
           )

    create table(:credential_rulesets, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, on_delete: :delete_all, type: :binary_id), null: false
      add :name, :text, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:credential_rulesets, [:user_id, :name])
    create unique_index(:credential_rulesets, [:id, :user_id])

    create constraint(:credential_rulesets, :name_length,
             check: "char_length(name) BETWEEN 1 AND 100"
           )

    create table(:credential_ruleset_rules, primary_key: false) do
      add :ruleset_id, :binary_id, null: false, primary_key: true
      add :rule_id, :binary_id, null: false, primary_key: true
      add :user_id, :binary_id, null: false
      add :position, :integer, null: false
    end

    create index(:credential_ruleset_rules, [:rule_id])

    execute(
      """
      ALTER TABLE credential_ruleset_rules
        ADD CONSTRAINT credential_ruleset_rules_ruleset_fkey
        FOREIGN KEY (ruleset_id, user_id) REFERENCES credential_rulesets (id, user_id)
        ON DELETE CASCADE
      """,
      "ALTER TABLE credential_ruleset_rules DROP CONSTRAINT credential_ruleset_rules_ruleset_fkey"
    )

    execute(
      """
      ALTER TABLE credential_ruleset_rules
        ADD CONSTRAINT credential_ruleset_rules_rule_fkey
        FOREIGN KEY (rule_id, user_id) REFERENCES credential_rules (id, user_id)
        ON DELETE NO ACTION
      """,
      "ALTER TABLE credential_ruleset_rules DROP CONSTRAINT credential_ruleset_rules_rule_fkey"
    )

    alter table(:credentials) do
      add :ruleset_id, :binary_id
    end

    create index(:credentials, [:ruleset_id])

    execute(
      """
      ALTER TABLE credentials
        ADD CONSTRAINT credentials_ruleset_fkey
        FOREIGN KEY (ruleset_id, user_id) REFERENCES credential_rulesets (id, user_id)
        ON DELETE NO ACTION
      """,
      "ALTER TABLE credentials DROP CONSTRAINT credentials_ruleset_fkey"
    )
  end

  def down do
    execute "ALTER TABLE credentials DROP CONSTRAINT credentials_ruleset_fkey"

    alter table(:credentials) do
      remove :ruleset_id
    end

    drop table(:credential_ruleset_rules)
    drop table(:credential_rulesets)
    drop table(:credential_rules)
  end
end
