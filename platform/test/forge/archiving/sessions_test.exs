defmodule Forge.Archiving.SessionsTest do
  @moduledoc """
  A job keeps only its newest session snapshot (`docs/design/storage.md` § Retention and archiving):
  what a record deletes, what it must not, what a resume and a fork still read, and what the daily run
  finds for the jobs that were there before. Not async: the store is configuration.
  """

  use Forge.DataCase, tier: :integration

  import Ecto.Query
  import Forge.ForgeFixtures

  alias Forge.Archiving.{Run, Sessions}
  alias Forge.{Jobs, Repo, Storage}
  alias Forge.Jobs.Job

  defp session(job, nonce, n, bytes \\ "snapshot") do
    key = Storage.Key.job(job.id, "session-#{nonce}/#{n}.jsonl")
    {:ok, _info} = Storage.put(key, bytes)
    key
  end

  defp record(job, key) do
    job
    |> Job.progress_changeset(%{session_blob: %{"key" => key, "version" => 1}})
    |> Repo.update!()
  end

  defp keys(job) do
    {:ok, listed} = Storage.list(Storage.Key.job(job.id, "session-"))
    listed |> Enum.map(& &1.key) |> Enum.sort()
  end

  defp finished(attrs \\ %{}) do
    job_fixture(attrs)
    |> Job.progress_changeset(%{status: :finished, outcome: :converged})
    |> Repo.update!()
  end

  test "recording a new session deletes every other snapshot of the job" do
    job = finished()
    first = session(job, "aa", 1)
    second = session(job, "aa", 2)
    third = session(job, "bb", 1)
    job = record(job, third)
    assert job.sessions_pruned == false

    assert %{files: 2, bytes: bytes} = Sessions.prune(job.id)
    assert bytes == 2 * byte_size("snapshot")

    assert keys(job) == [third]
    assert {:error, :not_found} = Storage.get(first)
    assert {:error, :not_found} = Storage.get(second)
    assert Repo.get(Job, job.id).sessions_pruned
  end

  test "a turn numbered above the recorded one in its own folder is on its way and is kept" do
    job = finished()
    older = session(job, "aa", 1)
    recorded = session(job, "aa", 2)
    newer = session(job, "aa", 3)
    job = record(job, recorded)

    assert %{files: 1} = Sessions.prune(job.id)
    assert keys(job) == [recorded, newer]
    refute older in keys(job)
  end

  test "another job's snapshots are not touched" do
    job = finished()
    other = finished()
    session(job, "aa", 1)
    theirs = session(other, "aa", 1)
    job = record(job, session(job, "bb", 1))

    Sessions.prune(job.id)

    assert keys(other) == [theirs]
  end

  test "a job with no recorded session loses every snapshot, unless it is running" do
    done = finished()
    running = job_fixture(%{status: :running})
    session(done, "aa", 1)
    kept = session(running, "aa", 1)

    assert %{files: 1} = Sessions.prune(done.id)
    assert %{files: 0} = Sessions.prune(running.id)

    assert keys(done) == []
    assert keys(running) == [kept]
  end

  test "the daily sweep leaves a running job alone: the run's own upload is in a folder no row names yet" do
    running = job_fixture(%{status: :running})
    recorded = session(running, "aa", 1)
    in_flight = session(running, "bb", 1)
    running = record(running, recorded)

    assert %{files: 0, bytes: 0} = Sessions.prune(running.id, sweep: true)
    assert keys(running) == [recorded, in_flight]
    assert %{"sessions_files" => 0} = Run.run()
    assert keys(running) == [recorded, in_flight]
  end

  test "a job that is no longer running is pruned by the sweep as by a record" do
    job = finished()
    old = session(job, "aa", 1)
    job = record(job, session(job, "bb", 1))

    assert %{files: 1} = Sessions.prune(job.id, sweep: true)
    refute old in keys(job)
  end

  test "only session snapshots are deleted: another file of the job's folder is not one" do
    job = finished()
    session(job, "aa", 1)
    other = Storage.Key.job(job.id, "out/report.md")
    {:ok, _info} = Storage.put(other, "kept")
    job = record(job, session(job, "bb", 1))

    Sessions.prune(job.id)

    assert {:ok, "kept"} = Storage.get(other)
  end

  test "pruning twice, or with nothing new recorded, deletes nothing more and never the recorded one" do
    job = finished()
    session(job, "aa", 1)
    job = record(job, session(job, "aa", 2))

    assert %{files: 1} = Sessions.prune(job.id)
    assert %{files: 0, bytes: 0} = Sessions.prune(job.id)
    assert keys(job) == [Storage.Key.job(job.id, "session-aa/2.jsonl")]
  end

  test "after_record prunes what the commit left, and answers :ok" do
    job = finished()
    old = session(job, "aa", 1)
    new = session(job, "bb", 1)

    record(job, new)

    # What `Jobs.hibernate/5`, `Jobs.complete/2` and a conversation's turn call once they committed.
    assert :ok = Sessions.after_record(job.id)
    assert keys(job) == [new]
    refute old in keys(job)
  end

  test "the sizes go off what the subject holds" do
    job = finished()

    Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^job.ticket_id),
      set: [blob_bytes: 1_000]
    )

    session(job, "aa", 1, String.duplicate("x", 300))
    job = record(job, session(job, "bb", 1, "x"))

    Sessions.prune(job.id)

    assert Repo.get(Forge.Tickets.Ticket, job.ticket_id).blob_bytes == 700
  end

  describe "the daily run" do
    test "finds every job of the store that has older snapshots, and says how many files and bytes" do
      job = finished()
      session(job, "aa", 1, "12345")
      session(job, "aa", 2, "123")
      job = record(job, session(job, "bb", 1))
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [sessions_pruned: false])

      assert %{"sessions_files" => 2, "sessions_bytes" => 8} = Run.run(DateTime.utc_now())
      assert keys(job) == [Storage.Key.job(job.id, "session-bb/1.jsonl")]
    end

    test "a migrated job (the flag false, nothing recorded since) is pruned once, then left" do
      job = finished()
      session(job, "aa", 1)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [sessions_pruned: false])

      assert %{"sessions_files" => 1} = Run.run(DateTime.utc_now())
      assert %{"sessions_files" => 0} = Run.run(DateTime.utc_now())
    end

    test "a running job is skipped by it" do
      job = job_fixture(%{status: :running})
      kept = session(job, "aa", 1)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [sessions_pruned: false])

      Run.run(DateTime.utc_now())

      assert keys(job) == [kept]
    end
  end

  test "the session a resume reads is the recorded one, after the older are gone" do
    job = finished() |> Job.progress_changeset(%{harness_session_id: "abc"}) |> Repo.update!()
    session(job, "aa", 1)
    new = session(job, "bb", 1)
    job = record(job, new)
    Sessions.prune(job.id)

    assert {"abc", %{"key" => ^new}, _fork?} = Jobs.resume_source(Repo.get(Job, job.id))
    assert {:ok, "snapshot"} = Storage.get(new)
  end
end
