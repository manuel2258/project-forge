defmodule Forge.Archiving.ClockTest do
  @moduledoc """
  The two columns the daily run reads that a changeset keeps (`docs/design/storage.md` § Retention
  and archiving): `tickets.closed_at`, the moment the archive's clock starts, and
  `jobs.sessions_pruned`, whether the store may hold a snapshot older than the one a job names.
  """

  use Forge.Case, tier: :unit

  alias Forge.Jobs.Job
  alias Forge.Tickets.Ticket

  @closed ~U[2026-11-01 10:00:00Z]

  defp ticket(attrs),
    do: struct(Ticket, Map.merge(%{state: "building", status: :active, usage: 0}, attrs))

  defp move(ticket, status), do: Ticket.progress_changeset(ticket, %{status: status})

  describe "closed_at" do
    test "is set when a ticket becomes done or cancelled" do
      for status <- [:done, :cancelled] do
        before = DateTime.utc_now(:second)
        changeset = move(ticket(%{}), status)

        assert %DateTime{} = closed = Ecto.Changeset.get_change(changeset, :closed_at)
        assert DateTime.compare(closed, before) in [:gt, :eq]
      end
    end

    test "is cleared when a closed ticket is open again, in either open status" do
      for status <- [:active, :stuck] do
        changeset = move(ticket(%{status: :done, closed_at: @closed}), status)
        assert Map.fetch!(changeset.changes, :closed_at) == nil
      end
    end

    test "is left alone by a move that does not change the status, and by one that never had it" do
      assert move(ticket(%{closed_at: nil}), :active).changes == %{}

      changeset = Ticket.progress_changeset(ticket(%{}), %{usage: 5})
      refute Map.has_key?(changeset.changes, :closed_at)

      # Open and never closed: nothing to clear.
      refute Map.has_key?(
               move(ticket(%{status: :stuck, closed_at: nil}), :active).changes,
               :closed_at
             )
    end
  end

  describe "sessions_pruned" do
    test "a newly recorded session snapshot says the store may hold older ones" do
      job = %Job{sessions_pruned: true, session_blob: nil}
      blob = %{"key" => "job/x/session-a/2.jsonl", "version" => 2, "cost_usd" => 0.1}

      changeset = Job.progress_changeset(job, %{session_blob: blob})
      assert Ecto.Changeset.get_change(changeset, :sessions_pruned) == false
    end

    test "other progress leaves it as it was" do
      changeset = Job.progress_changeset(%Job{sessions_pruned: true}, %{turns: 3})
      refute Map.has_key?(changeset.changes, :sessions_pruned)
    end
  end
end
