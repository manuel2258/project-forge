defmodule Forge.Repo.Migrations.AccessGrants do
  @moduledoc """
  What a job asks for beyond reading its own project, and what a person grants it
  (`docs/design/tokens.md` § A job's access).

  `access_requests` is what an agent asked for, as it wrote it: `projects` and `tickets` are names
  and are never resolved for the job. `told_run_id` is the run the decision was told to. At most one is open per job (a partial unique index).
  `access_grants` is what a person lent the job, checked on every use against the granter: at most
  one is in force per job (a partial unique index on `ended_at is null`), and deleting the granter
  deletes it, so a person who is gone has granted nothing — the events keep the record.
  `access_grant_projects` are the projects a grant reaches when it names some.
  """

  use Ecto.Migration

  def up do
    create table(:access_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false
      add :reason, :text, null: false
      add :reach, :string, null: false
      add :projects, {:array, :text}, null: false, default: []
      add :tickets, {:array, :text}, null: false, default: []
      add :areas, :map, null: false, default: %{}
      add :git_access, :string, null: false, default: "none"
      add :git_ticket, :text
      add :status, :string, null: false, default: "open"
      add :decided_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :decided_at, :utc_datetime
      add :comment, :text
      # The run that was told how the request was decided, or nil while none has been: a run taken
      # back with no report lets go of it (`Forge.Grants.untell/2`), so the next is told again.
      add :told_run_id, references(:job_runs, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:access_requests, [:job_id])

    create unique_index(:access_requests, [:job_id],
             where: "status = 'open'",
             name: :access_requests_one_open_per_job
           )

    create constraint(:access_requests, :status_known,
             check: "status IN ('open','granted','refused','replaced')"
           )

    create constraint(:access_requests, :reach_known,
             check: "reach IN ('project','projects','tickets','every_project')"
           )

    create table(:access_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false
      add :granter_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :request_id, references(:access_requests, type: :binary_id, on_delete: :nilify_all)
      add :how, :string, null: false
      add :reach, :string, null: false
      add :areas, :map, null: false, default: %{}
      add :git_access, :string, null: false, default: "none"
      add :git_ticket_id, references(:tickets, type: :binary_id, on_delete: :nilify_all)
      add :ended_at, :utc_datetime
      add :ended_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :end_reason, :string

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:access_grants, [:job_id])
    create index(:access_grants, [:granter_id])

    create unique_index(:access_grants, [:job_id],
             where: "ended_at IS NULL",
             name: :access_grants_one_in_force_per_job
           )

    create constraint(:access_grants, :how_known,
             check: "how IN ('as_asked','changed','unasked')"
           )

    create constraint(:access_grants, :reach_known,
             check: "reach IN ('project','projects','every_project')"
           )

    create constraint(:access_grants, :end_reason_known,
             check: "end_reason IS NULL OR end_reason IN ('replaced','withdrawn')"
           )

    create table(:access_grant_projects, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :grant_id, references(:access_grants, type: :binary_id, on_delete: :delete_all),
        null: false

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false
    end

    create unique_index(:access_grant_projects, [:grant_id, :project_id])
    create index(:access_grant_projects, [:project_id])
  end

  def down do
    drop table(:access_grant_projects)
    drop table(:access_grants)
    drop table(:access_requests)
  end
end
