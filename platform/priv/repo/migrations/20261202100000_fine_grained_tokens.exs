defmodule Forge.Repo.Migrations.FineGrainedTokens do
  @moduledoc """
  One kind of token (`docs/design/tokens.md`): an owner (a person or a project), a reach, seven API
  areas, git, a name and an optional expiry.

  **A breaking change** in that `GET /me` changes shape and `api_access` is gone. Every token keeps
  working: a project token's API access becomes areas (read: the six areas that offer it, Decisions
  none; write: all seven; none: no area) and every `users_tokens` row of context `api` becomes an
  owner's token with the same hash, reaching every project and writing all seven areas, with
  Register projects on, git *nothing* and no expiry — what the user token could do.

  `down` goes back with loss, and **never to more than the token was**: an owner's token goes back to a
  user token only when it is unrevoked, reaches every project, writes all seven areas and never
  expires — which is what a user token was, and so what `up` made of one. Every other owner's token
  is dropped: a user token could not say *read*, *git only* or *a date*, and a copy of one would
  write everything its owner can for ever. A project token's areas become the nearest API access.
  """

  use Ecto.Migration

  @read ~s({"tickets":"read","documents":"read","pages":"read","builds":"read","milestones":"read","schedules":"read"})
  @write ~s({"tickets":"write","decisions":"write","documents":"write","pages":"write","builds":"write","milestones":"write","schedules":"write"})

  # Every table with an author pair `user_id` / `token_id`, and the extra column a person's act
  # through a token is recorded in.
  @authored ~w(answers approvals proposal_decisions attachment_uploads attachments ticket_restarts
               job_extensions ticket_cap_raises page_entries)a

  def up do
    alter table(:git_tokens) do
      add :owner_id, references(:users, type: :binary_id, on_delete: :delete_all)
      add :reach, :string, null: false, default: "project"
      add :areas, :map, null: false, default: %{}
      add :register_projects, :boolean, null: false, default: false
      modify :project_id, :binary_id, null: true, from: {:binary_id, null: false}
      modify :expires_at, :utc_datetime, null: true, from: {:utc_datetime, null: false}
    end

    create index(:git_tokens, [:owner_id])

    create table(:token_projects, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :token_id, references(:git_tokens, type: :binary_id, on_delete: :delete_all),
        null: false

      # A deleted project stays in the list as a project the owner is no longer in.
      add :project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:token_projects, [:token_id])
    create index(:token_projects, [:project_id])

    create table(:token_tickets, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :token_id, references(:git_tokens, type: :binary_id, on_delete: :delete_all),
        null: false

      add :ticket_id, references(:tickets, type: :binary_id, on_delete: :delete_all), null: false
    end

    create unique_index(:token_tickets, [:token_id, :ticket_id])
    create index(:token_tickets, [:ticket_id])

    execute """
    UPDATE git_tokens
       SET areas = CASE api_access
                     WHEN 'read' THEN '#{@read}'::jsonb
                     WHEN 'write' THEN '#{@write}'::jsonb
                     ELSE '{}'::jsonb
                   END
     WHERE job_id IS NULL
    """

    execute """
    INSERT INTO git_tokens
      (id, token_hash, owner_id, reach, areas, register_projects, name, git_access, api_access,
       inserted_at)
    SELECT gen_random_uuid(), t.token, t.user_id, 'every_project', '#{@write}'::jsonb, true,
           COALESCE(NULLIF(t.sent_to, ''), 'earlier token'), 'none', 'none', t.inserted_at
      FROM users_tokens t
     WHERE t.context = 'api'
    """

    execute "DELETE FROM users_tokens WHERE context = 'api'"

    alter table(:git_tokens) do
      remove :api_access
    end

    create constraint(:git_tokens, :git_tokens_one_owner,
             check: "num_nonnulls(project_id, owner_id) = 1"
           )

    create constraint(:git_tokens, :git_tokens_job_has_no_owner,
             check: "job_id IS NULL OR (owner_id IS NULL AND expires_at IS NOT NULL)"
           )

    create constraint(:git_tokens, :git_tokens_register_needs_every_project,
             check: "NOT register_projects OR (owner_id IS NOT NULL AND reach = 'every_project')"
           )

    create constraint(:git_tokens, :git_tokens_reach_fits_owner,
             check:
               "(owner_id IS NOT NULL AND reach IN ('every_project', 'projects', 'tickets')) OR " <>
                 "(project_id IS NOT NULL AND reach IN ('project', 'tickets'))"
           )

    for table <- @authored do
      alter table(table) do
        add :via_token_id, references(:git_tokens, type: :binary_id, on_delete: :restrict)
      end

      create constraint(table, "#{table}_via_needs_a_person",
               check: "via_token_id IS NULL OR user_id IS NOT NULL"
             )

      create index(table, [:via_token_id])
    end

    alter table(:ticket_takeovers) do
      add :via_token_id, references(:git_tokens, type: :binary_id, on_delete: :nilify_all)
      add :back_via_token_id, references(:git_tokens, type: :binary_id, on_delete: :nilify_all)
    end

    create constraint(:ticket_takeovers, :ticket_takeovers_via_needs_a_person,
             check: "via_token_id IS NULL OR user_id IS NOT NULL"
           )

    create constraint(:ticket_takeovers, :ticket_takeovers_back_via_needs_a_person,
             check: "back_via_token_id IS NULL OR back_user_id IS NOT NULL"
           )
  end

  def down do
    drop constraint(:ticket_takeovers, :ticket_takeovers_back_via_needs_a_person)
    drop constraint(:ticket_takeovers, :ticket_takeovers_via_needs_a_person)

    alter table(:ticket_takeovers) do
      remove :back_via_token_id
      remove :via_token_id
    end

    for table <- @authored do
      drop index(table, [:via_token_id])
      drop constraint(table, "#{table}_via_needs_a_person")

      alter table(table) do
        remove :via_token_id
      end
    end

    alter table(:git_tokens) do
      add :api_access, :string, null: false, default: "none"
    end

    execute """
    UPDATE git_tokens
       SET api_access = CASE
             WHEN areas @> '{"tickets":"write"}'::jsonb OR areas @> '{"decisions":"write"}'::jsonb
               OR areas @> '{"documents":"write"}'::jsonb OR areas @> '{"pages":"write"}'::jsonb
               OR areas @> '{"builds":"write"}'::jsonb OR areas @> '{"milestones":"write"}'::jsonb
               OR areas @> '{"schedules":"write"}'::jsonb THEN 'write'
             WHEN areas::text LIKE '%"read"%' THEN 'read'
             ELSE 'none'
           END
     WHERE project_id IS NOT NULL
    """

    execute """
    INSERT INTO users_tokens (id, user_id, token, context, sent_to, inserted_at)
    SELECT gen_random_uuid(), owner_id, token_hash, 'api', name, inserted_at
      FROM git_tokens
     WHERE owner_id IS NOT NULL AND reach = 'every_project' AND revoked_at IS NULL
       AND expires_at IS NULL AND areas @> '#{@write}'::jsonb
    """

    execute "DELETE FROM git_tokens WHERE owner_id IS NOT NULL"

    execute "UPDATE git_tokens SET expires_at = now() + interval '365 days' WHERE expires_at IS NULL"

    drop constraint(:git_tokens, :git_tokens_reach_fits_owner)
    drop constraint(:git_tokens, :git_tokens_register_needs_every_project)
    drop constraint(:git_tokens, :git_tokens_job_has_no_owner)
    drop constraint(:git_tokens, :git_tokens_one_owner)

    drop table(:token_tickets)
    drop table(:token_projects)
    drop index(:git_tokens, [:owner_id])

    alter table(:git_tokens) do
      remove :register_projects
      remove :areas
      remove :reach
      remove :owner_id
      modify :project_id, :binary_id, null: false, from: {:binary_id, null: true}
      modify :expires_at, :utc_datetime, null: false, from: {:utc_datetime, null: true}
    end
  end
end
