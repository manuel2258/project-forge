defmodule Forge.Jobs.Reads do
  @moduledoc """
  What a job read of the project's past, as one event per distinct version
  (`docs/design/archive.md` § What is recorded): `job.archive_read`, written when a job opens a
  document or file through MCP or the raw download its token opens, and drawn as one figure on the
  job page. The event is kept for good and never listed in a stream (`Forge.Events`), so no row of a
  page names a file.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Artifacts.Version
  alias Forge.Events
  alias Forge.Jobs.Job
  alias Forge.Repo

  @doc """
  Records that `job` opened a version, once per distinct version. Returns `:recorded` or `:seen`.
  `facts` names the ticket's number and the artifact.
  """
  @spec record(Job.t(), Version.t(), %{ticket: pos_integer(), artifact: String.t()}) ::
          :recorded | :seen
  def record(%Job{} = job, %Version{} = version, %{ticket: ticket, artifact: artifact}) do
    {:ok, result} =
      Repo.transaction(fn ->
        # Two reads of one file at once would both find nothing recorded and both record it; the
        # lock is on the pair, held to the end of the transaction. The lock is an equivalent
        # mutant for the suite: the sandbox runs every process on one connection, where a session
        # advisory lock is taken again by the same session and so excludes nobody.
        Repo.query!("select pg_advisory_xact_lock(hashtext($1))", [job.id <> version.id])

        if seen?(job, version) do
          :seen
        else
          {:ok, _event} =
            Events.append("job.archive_read", :system, %{
              ticket_id: job.ticket_id,
              job_id: job.id,
              payload: %{
                "ticket" => ticket,
                "artifact" => artifact,
                "version" => version.version,
                "version_id" => version.id
              }
            })

          :recorded
        end
      end)

    result
  end

  defp seen?(job, version) do
    Repo.exists?(
      from e in Events.Event,
        where:
          e.job_id == ^job.id and e.type == "job.archive_read" and
            fragment("?->>'version_id' = ?", e.payload, ^version.id)
    )
  end

  @doc "How many distinct versions the job opened: the one figure the job page shows."
  @spec count(String.t()) :: non_neg_integer()
  def count(job_id) do
    Repo.one(
      from e in Events.Event,
        where: e.job_id == ^job_id and e.type == "job.archive_read",
        select: count()
    )
  end
end
