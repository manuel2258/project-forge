defmodule Forge.Repo.Migrations.ReturnStarts do
  @moduledoc """
  How an attempt began and what a run's context held
  (`docs/design/workflow-grammar-v1.md` § How a return starts, ticket 119).

  - `jobs`: the way the attempt began (`start`: fresh, resume or compact), who chose it
    (`start_by`), why the rule said so (`start_reason`), the size it read (`start_size`: the previous
    attempt's context, in tokens), the size it was set against (`start_limit`: the 150k of *Auto* or
    the workflow's own `resume_below`, where one decided) and, when a person chose, who
    (`start_user_id`, `start_token_id`, `start_via_token_id`, as `ticket_restarts` records its
    author).
  - `job_runs`: the context a run ended with (`context_tokens`) and, for a run that compacted, the
    size before and after.
  - `job_extensions`: the way the reopened run begins, and who chose and why, as on a job.

  **Every column is nullable, and null on an old row means *not recorded*.** A job made before
  this release began however it began; the page and the API say nothing of it rather than guess.
  The checks say what the changesets say, behind them: a word that is none of the known ones, and
  a size below nothing, cannot be stored.
  """

  use Ecto.Migration

  @ways ~w(fresh resume compact)
  @by ~w(first transition state defaults auto person engine)
  @reasons ~w(below at_or_above no_size ended nothing_to_carry instructions_changed)

  def change do
    alter table(:jobs) do
      add :start, :text
      add :start_by, :text
      add :start_reason, :text
      add :start_size, :bigint
      add :start_limit, :bigint
      add :start_user_id, references(:users, type: :binary_id, on_delete: :restrict)
      add :start_token_id, references(:git_tokens, type: :binary_id, on_delete: :restrict)
      add :start_via_token_id, references(:git_tokens, type: :binary_id, on_delete: :restrict)
    end

    alter table(:job_runs) do
      add :context_tokens, :bigint
      add :compacted_before, :bigint
      add :compacted_after, :bigint
    end

    alter table(:job_extensions) do
      add :start, :text
      add :start_by, :text
      add :start_reason, :text
      add :start_size, :bigint
      add :start_limit, :bigint
    end

    for table <- [:jobs, :job_extensions] do
      create constraint(table, :"#{table}_start_known",
               check: "start IS NULL OR start IN (#{words(@ways)})"
             )

      create constraint(table, :"#{table}_start_by_known",
               check: "start_by IS NULL OR start_by IN (#{words(@by)})"
             )

      create constraint(table, :"#{table}_start_reason_known",
               check: "start_reason IS NULL OR start_reason IN (#{words(@reasons)})"
             )

      create constraint(table, :"#{table}_start_size_not_negative",
               check: "start_size IS NULL OR start_size >= 0"
             )

      create constraint(table, :"#{table}_start_limit_positive",
               check: "start_limit IS NULL OR start_limit > 0"
             )
    end

    create constraint(:job_runs, :job_runs_sizes_not_negative,
             check:
               "(context_tokens IS NULL OR context_tokens >= 0) AND " <>
                 "(compacted_before IS NULL OR compacted_before >= 0) AND " <>
                 "(compacted_after IS NULL OR compacted_after >= 0)"
           )
  end

  defp words(list), do: Enum.map_join(list, ", ", &"'#{&1}'")
end
