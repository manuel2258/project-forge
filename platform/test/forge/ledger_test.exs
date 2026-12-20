defmodule Forge.LedgerTest do
  @moduledoc """
  The ledger `list_jobs` returns (`docs/design/archive.md` § The ledger): a row for every job of the
  project with the columns the retired `jobs.tsv` had, nil for what was never recorded, no account
  and no machine, counts of extensions and never who or why — and, the part that is a guard, only
  ever the project the question is asked in.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.Ledger

  setup do
    project = project_fixture()
    %{project: project, ticket: ticket_fixture(%{project: project, number: 1})}
  end

  test "has the nineteen columns in the order the ledger has always had, then how it began" do
    assert Ledger.columns() ==
             ~w(ticket state attempt kind outcome status started_at finished_at turns usage model
                effort memory_max cores runs extensions extension_tokens restarted
                extension_seconds start start_by start_reason start_size compacted_before
                compacted_after)
  end

  test "has a row for every job, nil for what was never recorded, and no account",
       %{project: project, ticket: ticket} do
    credential = credential_fixture(Forge.AccountsFixtures.user_fixture())
    worker = Forge.FakeWorker.connect()

    never =
      job_fixture(%{ticket: ticket})
      |> Ecto.Changeset.change(credential_id: credential.id, worker_id: worker.id)
      |> Repo.update!()

    ran =
      job_fixture(%{ticket: ticket, attempt: 2, status: :running})
      |> Ecto.Changeset.change(
        started_at: ~U[2026-03-04 05:06:07Z],
        turns: 12,
        usage: 300_000
      )
      |> Repo.update!()

    run!(ran)
    run!(ran)
    chat_fixture(%{project: project, model: "opus", effort: "high"})

    %{rows: rows, total: 3} = Ledger.jobs(project.id)
    assert Enum.all?(rows, &(Map.keys(&1) |> Enum.sort() == Enum.sort(Ledger.columns())))

    refute inspect(rows) =~ credential.id
    refute inspect(rows) =~ worker.id

    [never_row] = Enum.filter(rows, &(&1["attempt"] == 1 and &1["kind"] == "workflow"))
    assert never_row["ticket"] == 1
    assert never_row["memory_max"] == never.memory_max and never_row["cores"] == never.cores
    assert never_row["outcome"] == nil and never_row["started_at"] == nil
    assert never_row["runs"] == 0
    extension_columns = ~w(extensions extension_tokens restarted extension_seconds)
    assert Enum.map(extension_columns, &never_row[&1]) == [0, 0, false, 0]

    [ran_row] = Enum.filter(rows, &(&1["attempt"] == 2))

    assert %{"status" => "running", "started_at" => "2026-03-04T05:06:07Z", "turns" => 12} =
             ran_row

    assert ran_row["usage"] == 300_000 and ran_row["runs"] == 2

    [chat_row] = Enum.filter(rows, &(&1["kind"] == "chat"))
    assert chat_row["ticket"] == nil
    assert chat_row["model"] == "opus" and chat_row["effort"] == "high"
  end

  test "the model and effort a job's spec carries stand in when the job has none",
       %{project: project, ticket: ticket} do
    job_fixture(%{ticket: ticket, spec: %{"model" => "sonnet", "effort" => "low"}})

    assert %{rows: [%{"model" => "sonnet", "effort" => "low"}]} = Ledger.jobs(project.id)
  end

  test "a title or a state is one cell: no space run, bar or line break opens another",
       %{project: project, ticket: ticket} do
    job_fixture(%{ticket: ticket, state: "a | b\tc\nd"})

    assert %{rows: [%{"state" => "a b c d"}]} = Ledger.jobs(project.id)
  end

  test "counts a job's extensions, their tokens and seconds, and marks a restart",
       %{project: project, ticket: ticket} do
    person = Forge.AccountsFixtures.user_fixture()
    extended = job_fixture(%{ticket: ticket, attempt: 3})

    for {tokens, timeout_ms} <- [{6_000_000, 7_200_000}, {1_500_000, 5_400_000}] do
      Repo.insert!(%Forge.Jobs.Extension{
        job_id: extended.id,
        ticket_id: ticket.id,
        user_id: person.id,
        tokens: tokens,
        timeout_ms: timeout_ms,
        note: "SECRET-NOTE"
      })
    end

    restart =
      Repo.insert!(%Forge.Tickets.Restart{
        ticket_id: ticket.id,
        user_id: person.id,
        state: "refining"
      })

    job_fixture(%{ticket: ticket, attempt: 4, restart_id: restart.id})
    job_fixture(%{ticket: ticket, attempt: 5})

    %{rows: rows} = Ledger.jobs(project.id)

    figures = fn attempt ->
      row = Enum.find(rows, &(&1["attempt"] == attempt))
      Enum.map(~w(extensions extension_tokens restarted extension_seconds), &row[&1])
    end

    # 2h and 90m make 12,600 whole seconds.
    assert figures.(3) == [2, 7_500_000, false, 12_600]
    assert figures.(4) == [0, 0, true, 0]
    assert figures.(5) == [0, 0, false, 0]

    # Not who, and not why.
    refute inspect(rows) =~ person.id
    refute inspect(rows) =~ "SECRET-NOTE"
  end

  test "is the project's jobs only, and a ticket's own when one is named",
       %{project: project, ticket: ticket} do
    job_fixture(%{ticket: ticket})
    second = ticket_fixture(%{project: project, number: 2})
    job_fixture(%{ticket: second})
    theirs = ticket_fixture(%{project: project_fixture(), number: 1})
    job_fixture(%{ticket: theirs, state: "zz-theirs"})

    assert %{total: 2} = Ledger.jobs(project.id)
    refute inspect(Ledger.jobs(project.id)) =~ "zz-theirs"
    assert %{total: 1, rows: [%{"ticket" => 2}]} = Ledger.jobs(project.id, second.id)
  end

  test "pages with an offset and a limit and says how many there are in all",
       %{project: project, ticket: ticket} do
    for attempt <- 1..5, do: job_fixture(%{ticket: ticket, attempt: attempt})

    %{rows: all} = Ledger.jobs(project.id)
    assert length(all) == 5

    assert %{total: 5, rows: rows} = Ledger.jobs(project.id, nil, offset: 1, limit: 2)
    assert rows == Enum.slice(all, 1, 2)
    assert %{total: 5, rows: tail} = Ledger.jobs(project.id, nil, offset: 3)
    assert tail == Enum.slice(all, 3, 2)
    assert %{total: 5, rows: []} = Ledger.jobs(project.id, nil, offset: 9)
  end
end
