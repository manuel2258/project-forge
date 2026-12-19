defmodule Forge.Jobs.RestateTest do
  @moduledoc """
  Past Claude Code runs restated from the results the platform kept (`Forge.Jobs.Restate`, ticket
  122): each run takes the larger of what it recorded and what its results say, a result belongs
  to the run that was open when it was written, and what is not known stays as it was.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.Jobs.{Job, Restate, Run}
  alias Forge.Tickets.Ticket

  @t0 ~N[2026-11-20 10:00:00]

  defp at(seconds), do: NaiveDateTime.add(@t0, seconds)
  defp utc(seconds), do: DateTime.from_naive!(at(seconds), "Etc/UTC")

  # The placeholder-recorded run: 3,706 output where the results say 343,117.
  defp recorded(job, started, finished, tokens, extra \\ []) do
    run!(
      job,
      [
        started_at: utc(started),
        finished_at: utc(finished),
        tokens: tokens,
        usage: ForgeCore.Usage.weigh(tokens)
      ] ++ extra
    )
  end

  defp result(job, seconds, since) do
    Repo.query!(
      "INSERT INTO events (job_id, ticket_id, actor, type, payload, inserted_at) " <>
        ~s|VALUES ($1, $2, '{"kind":"system","id":null}'::jsonb, 'job.harness.finished', $3::jsonb, $4)|,
      [
        Ecto.UUID.dump!(job.id),
        job.ticket_id && Ecto.UUID.dump!(job.ticket_id),
        %{"raw" => %{"type" => "result", "model_usage_since_last_result" => since}},
        at(seconds)
      ]
    )
  end

  defp model(input, cache_write, cache_read, output),
    do: %{
      "inputTokens" => input,
      "cacheCreationInputTokens" => cache_write,
      "cacheReadInputTokens" => cache_read,
      "outputTokens" => output
    }

  defp run_of(run), do: Repo.get!(Run, run.id)

  defp seeded do
    ticket = ticket_fixture()
    job = job_fixture(%{ticket: ticket})
    # The job and the ticket already hold what the runs did.
    Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [usage: 1_000])
    Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [usage: 5_000])
    {ticket, job}
  end

  test "a run takes the output its results say, and its job and ticket take the difference" do
    {ticket, job} = seeded()
    old = %{input: 694, cache_write: 901_039, cache_read: 69_953_040, output: 3_706}
    run = recorded(job, 0, 100, old)

    # Results one after another, the queued ones empty, subagents' calls in the first's figures.
    result(job, 90, %{
      "opus" => model(694, 901_039, 69_953_040, 300_000),
      "haiku" => model(0, 0, 0, 43_117)
    })

    result(job, 95, %{})
    result(job, 100, %{})

    assert %{runs: 1, output_tokens: 339_411} = summary = Restate.run(Repo)

    assert %{usage: usage, tokens: tokens} = run_of(run)
    assert tokens["output"] == 343_117
    assert tokens["input"] == 694

    assert usage ==
             ForgeCore.Usage.weigh(%{
               input: 694,
               cache_write: 901_039,
               cache_read: 69_953_040,
               output: 343_117
             })

    assert summary.usage == usage - ForgeCore.Usage.weigh(old)

    assert Repo.get!(Job, job.id).usage == 1_000 + summary.usage
    assert Repo.get!(Ticket, ticket.id).usage == 5_000 + summary.usage
  end

  test "a result goes to the run that was open, and one in a run's closing second is that run's" do
    {_ticket, job} = seeded()
    first = recorded(job, 0, 100, %{output: 10})
    second = recorded(job, 100, 200, %{output: 10})

    result(job, 100, %{"m" => model(0, 0, 0, 1_000)})
    result(job, 150, %{"m" => model(0, 0, 0, 2_000)})

    Restate.run(Repo)

    assert run_of(first).tokens["output"] == 1_000
    assert run_of(second).tokens["output"] == 2_000
  end

  test "a run keeps what it recorded where that is more, and the sums of several results are added" do
    {_ticket, job} = seeded()
    run = recorded(job, 0, 100, %{input: 5_000, output: 10})

    result(job, 10, %{"m" => model(100, 0, 0, 400)})
    result(job, 20, %{"m" => model(100, 0, 0, 600)})

    Restate.run(Repo)

    assert %{"input" => 5_000, "output" => 1_000} = run_of(run).tokens
  end

  # A run still open has not reported: when it does, `Forge.Jobs.Runs.close/5` adds its whole
  # figure to the run, its job and its ticket, so a restated sum under that would count twice.
  test "an open run is left alone, and its result goes to no earlier run" do
    {ticket, job} = seeded()
    closed = recorded(job, 0, 100, %{output: 10})
    open = run!(job, started_at: utc(100), tokens: %{output: 10}, usage: 50)

    result(job, 150, %{"m" => model(0, 0, 0, 2_000)})

    before = Repo.get!(Ticket, ticket.id).usage
    assert %{runs: 0, usage: 0} = Restate.run(Repo)

    assert %{tokens: %{"output" => 10}} = run_of(closed)
    assert %{usage: 50} = run_of(open)
    assert Repo.get!(Ticket, ticket.id).usage == before
    assert Repo.get!(Job, job.id).usage == 1_000
  end

  # Usage can be above the weight of the tokens beside it (a run that was extended, a figure
  # added across processes); restating never takes it down.
  test "a run's usage is never lowered to the weight of its tokens" do
    {_ticket, job} = seeded()

    run =
      run!(job,
        started_at: utc(0),
        finished_at: utc(100),
        tokens: %{output: 10},
        usage: 9_000
      )

    result(job, 50, %{"m" => model(0, 0, 0, 20)})

    # Output 20 weighs 100, less than the 9,000 recorded: the tokens move, the usage does not.
    assert %{runs: 1, usage: 0, output_tokens: 10} = Restate.run(Repo)
    assert %{usage: 9_000, tokens: %{"output" => 20}} = run_of(run)
  end

  test "a run with no result, a converted run and a Codex run are left as they are" do
    {ticket, job} = seeded()
    none = recorded(job, 0, 10, %{output: 5})

    converted_job = job_fixture(%{ticket: ticket, attempt: 2})

    converted =
      recorded(converted_job, 0, 10, %{output: 5})
      |> Ecto.Changeset.change(converted: true)
      |> Repo.update!()

    result(converted_job, 5, %{"m" => model(0, 0, 0, 9_999)})

    codex_job = job_fixture(%{ticket: ticket, attempt: 3})
    codex = recorded(codex_job, 0, 10, %{output: 5})
    # A Codex result carries no such field.
    Repo.query!(
      "INSERT INTO events (job_id, ticket_id, actor, type, payload, inserted_at) " <>
        ~s|VALUES ($1, $2, '{"kind":"system","id":null}'::jsonb, 'job.harness.finished', '{"raw":{}}'::jsonb, $3)|,
      [Ecto.UUID.dump!(codex_job.id), Ecto.UUID.dump!(ticket.id), at(5)]
    )

    before = Repo.get!(Ticket, ticket.id).usage

    assert %{runs: 0, usage: 0} = Restate.run(Repo)

    for run <- [none, converted, codex] do
      assert %{usage: 25, tokens: %{"output" => 5}} = run_of(run)
    end

    assert Repo.get!(Ticket, ticket.id).usage == before
  end

  test "a conversation moves its ticket only when it is a step" do
    ticket = ticket_fixture()
    Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [usage: 7])

    plain = chat_fixture(%{ticket_id: ticket.id})
    step = chat_fixture(%{ticket_id: ticket.id, state: "refining", attempt: 5})
    project_chat = chat_fixture()

    runs =
      for chat <- [plain, step, project_chat] do
        run = recorded(chat, 0, 10, %{output: 5})
        result(chat, 5, %{"m" => model(0, 0, 0, 100)})
        run
      end

    assert %{runs: 3} = Restate.run(Repo)

    for run <- runs, do: assert(run_of(run).tokens["output"] == 100)
    for chat <- [plain, step, project_chat], do: assert(Repo.get!(Job, chat.id).usage == 475)
    # 475 more, from the step alone.
    assert Repo.get!(Ticket, ticket.id).usage == 7 + 475
  end

  test "it says what it did once, and a second run finds nothing to move" do
    {_ticket, job} = seeded()
    recorded(job, 0, 10, %{output: 5})
    result(job, 5, %{"m" => model(0, 0, 0, 100)})

    assert %{runs: 1, usage: 475} = Restate.run(Repo)

    assert %{rows: [[%{"runs" => 1, "usage" => 475, "output_tokens" => 95}]]} =
             Repo.query!("SELECT payload FROM events WHERE type = 'usage.restated'")

    assert %{runs: 0, usage: 0} = Restate.run(Repo)

    assert %{num_rows: 1} = Repo.query!("SELECT 1 FROM events WHERE type = 'usage.restated'")
  end
end
