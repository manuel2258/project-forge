defmodule Forge.Archiving.Sessions do
  @moduledoc """
  A job keeps only its newest session snapshot (`docs/design/storage.md` § Retention and archiving).

  A snapshot is uploaded at every pause and resume and contains the one before it, so older ones
  are most of what the store holds; only `jobs.session_blob` — one key — is ever read, by a resume,
  a fork or a reopened conversation, and nothing names an older key. So when a newer one is recorded
  the others are deleted, on any ticket, open or not.

  **What is kept** is the recorded key, and every key in its own folder numbered above it: a
  conversation uploads `…/session-<nonce>/<n>.jsonl` after every turn, and a turn newer than the one
  just recorded may already be on its way. The flag `jobs.sessions_pruned` is set again only if the
  row still names the key this looked at.

  **A crash between the record and the delete leaves orphans**, which the daily run deletes: every
  job whose flag is false is pruned (`prune_all/0`), and so is every job that predates the flag.
  """

  import Ecto.Query

  alias Forge.{Archiving, Repo, Storage}
  alias Forge.Jobs.Job

  require Logger

  @type removed :: %{files: non_neg_integer(), bytes: non_neg_integer()}

  @doc """
  Deletes `job_id`'s session snapshots but the recorded one and its folder's newer ones. Returns
  how many files and bytes went. A job with no recorded session is left alone while it is live (its
  first upload may be in flight) and has every snapshot deleted otherwise.

  **`sweep: true`** is the daily run's, which did not just record anything: a job that is running
  now is left alone whatever it has recorded, because the run it is on uploads its session into a
  folder of its own (`Forge.Jobs` hands each assignment a new `session-<nonce>/`), which no row names
  until it ends, and a walk would delete it. It is asked again after the listing, so a job that
  started while the walk was listing is left too.
  """
  @spec prune(String.t(), keyword()) :: removed()
  def prune(job_id, opts \\ []) do
    case Repo.get(Job, job_id) do
      nil -> %{files: 0, bytes: 0}
      %Job{} = job -> prune_job(job, Keyword.get(opts, :sweep, false))
    end
  end

  # `none` is a job that has recorded no session: nothing can be named, so everything is an orphan —
  # unless it is running, when the first upload may still arrive.
  defp prune_job(%Job{session_blob: nil, status: status}, _sweep)
       when status in [:pending, :running],
       do: %{files: 0, bytes: 0}

  defp prune_job(%Job{status: :running}, true), do: %{files: 0, bytes: 0}

  defp prune_job(%Job{id: id} = job, sweep) do
    keep = job.session_blob && job.session_blob["key"]

    {:ok, listed} = Storage.list(Storage.Key.job(id, "session-"))

    # **Equivalent mutant for the suite**: this second `running?/1`, asked after the listing, is the
    # guard for a job that started between `prune/2` reading its row and the walk listing its
    # folders — its new `session-<nonce>/` is then in `listed` and no row names it. One process
    # cannot interleave the two steps, and the clause above already covers a job that is running
    # when the row is read, so removing either leaves every test green: each stands in for the
    # other. Do not write a test that cannot fail for it.
    if sweep and running?(id), do: %{files: 0, bytes: 0}, else: delete_old(job, listed, keep)
  end

  defp running?(id), do: Repo.exists?(from j in Job, where: j.id == ^id and j.status == :running)

  defp delete_old(%Job{id: id} = job, listed, keep) do
    doomed = Enum.reject(listed, fn %{key: key} -> kept?(key, keep) end)

    # Only what really went counts: a delete that failed leaves its bytes in the store, its file in
    # the next run's listing and the flag as it was.
    removed = Enum.filter(doomed, &delete_one(job, &1))

    bytes = removed |> Enum.map(& &1.size) |> Enum.sum()
    Archiving.add_bytes(id, -bytes)

    if length(removed) == length(doomed), do: mark_pruned(job, keep)

    %{files: length(removed), bytes: bytes}
  end

  defp delete_one(job, %{key: key}) do
    case Storage.delete(key) do
      :ok ->
        true

      {:error, reason} ->
        warn(job, key, reason)
        false
    end
  end

  defp kept?(_key, nil), do: false
  defp kept?(key, keep), do: key == keep or newer_in_folder?(key, keep)

  defp newer_in_folder?(key, keep) do
    with true <- Path.dirname(key) == Path.dirname(keep),
         {n, ".jsonl"} <- Integer.parse(Path.basename(key)),
         {k, ".jsonl"} <- Integer.parse(Path.basename(keep)) do
      # `n >= k` is an equivalent mutant: `n == k` is the recorded key itself, which `kept?/2` keeps by its
      # first clause before it asks this.
      n > k
    else
      _other -> false
    end
  end

  defp mark_pruned(%Job{id: id}, nil) do
    Repo.update_all(
      from(j in Job, where: j.id == ^id and is_nil(j.session_blob)),
      set: [sessions_pruned: true]
    )
  end

  defp mark_pruned(%Job{id: id}, keep) do
    Repo.update_all(
      from(j in Job, where: j.id == ^id and fragment("?->>'key' = ?", j.session_blob, ^keep)),
      set: [sessions_pruned: true]
    )
  end

  defp warn(job, key, reason),
    do:
      Logger.warning("session snapshot of job #{job.id} not deleted: #{key}: #{inspect(reason)}")

  @doc """
  `prune/1` after a record committed, for a caller that must not fail because of it: the daily run
  deletes whatever this could not.
  """
  @spec after_record(String.t()) :: :ok
  def after_record(job_id) do
    prune(job_id)
    :ok
  rescue
    error ->
      Logger.warning("pruning the sessions of job #{job_id} failed: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Prunes every job whose flag is false but one that is running now, and returns the totals. What the
  first daily run after a deploy does to every job in the store (every existing row is false).
  """
  @spec prune_all() :: removed()
  def prune_all do
    ids =
      Repo.all(
        from j in Job,
          where: not j.sessions_pruned and j.status != :running,
          order_by: [asc: j.inserted_at],
          select: j.id
      )

    Enum.reduce(ids, %{files: 0, bytes: 0}, fn id, total ->
      try do
        removed = prune(id, sweep: true)
        %{files: total.files + removed.files, bytes: total.bytes + removed.bytes}
      rescue
        error ->
          Logger.warning("pruning the sessions of job #{id} failed: #{Exception.message(error)}")
          total
      end
    end)
  end
end
