defmodule Forge.Jobs.RestateTest do
  @moduledoc """
  Past Claude Code runs restated by model from the results the platform kept (`Forge.Jobs.Restate`,
  tickets 122 and 120): each run's models are what its results say, its tokens the larger of that and
  what it recorded, its usage those weighed by class and the difference, up or down, goes to its job
  and ticket; a result belongs to the run that was open when it was written, and what is not known
  stays as it was.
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
    Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [usage: 10_000_000])
    Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [usage: 50_000_000])
    {ticket, job}
  end

  test "a run's usage is its models weighed by class, and its job and ticket take the difference" do
    {ticket, job} = seeded()
    old = %{input: 694, cache_write: 901_039, cache_read: 69_953_040, output: 3_706}
    run = recorded(job, 0, 100, old)

    # Results one after another, the queued ones empty, subagents' calls in the first's figures.
    result(job, 90, %{
      "claude-opus-5-5" => model(694, 901_039, 69_953_040, 300_000),
      "claude-haiku-5-5" => model(0, 0, 0, 43_117)
    })

    result(job, 95, %{})
    result(job, 100, %{})

    assert %{runs: 1, usage: delta} = Restate.run(Repo)

    assert %{usage: usage, tokens: tokens, models: models} = run_of(run)
    assert tokens["output"] == 343_117
    assert tokens["input"] == 694

    assert models == %{
             "claude-opus-5-5" => %{
               "input" => 694,
               "cache_write" => 901_039,
               "cache_read" => 69_953_040,
               "output" => 300_000
             },
             "claude-haiku-5-5" => %{
               "input" => 0,
               "cache_write" => 0,
               "cache_read" => 0,
               "output" => 43_117
             }
           }

    # Opus 612,464,475,000 and Haiku 538,962,500 hundred-thousandths, rounded once. At the common
    # weights the run weighed 8,140,827: it goes *down*.
    assert usage == 6_130_034
    assert delta == 6_130_034 - 8_140_827

    assert Repo.get!(Job, job.id).usage == 10_000_000 + delta
    assert Repo.get!(Ticket, ticket.id).usage == 50_000_000 + delta
  end

  # What a run recorded beyond what its results hold (the calls streamed after its last result) is
  # kept, at the common weights, as the part whose model is not recorded.
  test "tokens the results do not hold stay, weighed at the common weights, as an unnamed part" do
    {_ticket, job} = seeded()
    run = recorded(job, 0, 100, %{input: 5_000, output: 10})

    result(job, 10, %{"claude-opus-5-5" => model(100, 0, 0, 100)})
    result(job, 20, %{"claude-opus-5-5" => model(100, 0, 0, 300)})

    Restate.run(Repo)

    %{tokens: tokens, models: models, usage: usage} = run_of(run)
    assert %{"input" => 5_000, "output" => 400} = tokens

    assert models == %{
             "claude-opus-5-5" => %{
               "input" => 200,
               "cache_write" => 0,
               "cache_read" => 0,
               "output" => 400
             }
           }

    # Opus 200 + 400 x 5, and 4,800 fresh input no result accounts for at 1.
    assert usage == 2_200 + 4_800
    assert ForgeCore.Usage.remainder(ForgeCore.Usage.normalize(tokens), models).input == 4_800
  end

  test "a result goes to the run that was open, and one in a run's closing second is that run's" do
    {_ticket, job} = seeded()
    first = recorded(job, 0, 100, %{output: 10})
    second = recorded(job, 100, 200, %{output: 10})

    result(job, 100, %{"opus" => model(0, 0, 0, 1_000)})
    result(job, 150, %{"haiku" => model(0, 0, 0, 2_000)})

    Restate.run(Repo)

    assert %{tokens: %{"output" => 1_000}, models: %{"opus" => _}} = run_of(first)
    assert %{tokens: %{"output" => 2_000}, models: %{"haiku" => _}} = run_of(second)
    assert run_of(first).usage == 5_000
    assert run_of(second).usage == 250
  end

  # A run still open has not reported: when it does, `Forge.Jobs.Runs.close/5` adds its whole
  # figure to the run, its job and its ticket, so a restated sum under that would count twice.
  test "an open run is left alone, and its result goes to no earlier run" do
    {ticket, job} = seeded()
    closed = recorded(job, 0, 100, %{output: 10})
    open = run!(job, started_at: utc(100), tokens: %{output: 10}, usage: 50)

    result(job, 150, %{"opus" => model(0, 0, 0, 2_000)})

    before = Repo.get!(Ticket, ticket.id).usage
    assert %{runs: 0, usage: 0} = Restate.run(Repo)

    assert %{tokens: %{"output" => 10}, models: nil} = run_of(closed)
    assert %{usage: 50, models: nil} = run_of(open)
    assert Repo.get!(Ticket, ticket.id).usage == before
    assert Repo.get!(Job, job.id).usage == 10_000_000
  end

  test "a run that goes below what its job holds takes the job and the ticket to zero, not under" do
    ticket = ticket_fixture()
    job = job_fixture(%{ticket: ticket})
    Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [usage: 100])
    Repo.update_all(from(t in Ticket, where: t.id == ^ticket.id), set: [usage: 100])

    recorded(job, 0, 100, %{input: 1_000_000})
    result(job, 50, %{"claude-haiku-5-5" => model(1_000_000, 0, 0, 0)})

    assert %{runs: 1, usage: -975_000} = Restate.run(Repo)
    assert Repo.get!(Job, job.id).usage == 0
    assert Repo.get!(Ticket, ticket.id).usage == 0
  end

  test "a run with models, a run with no result, a converted run and a Codex run are left as they are" do
    {ticket, job} = seeded()
    none = recorded(job, 0, 10, %{output: 5})

    named_job = job_fixture(%{ticket: ticket, attempt: 4})

    named =
      recorded(named_job, 0, 10, %{output: 5}, models: %{"haiku" => %{"output" => 5}})

    result(named_job, 5, %{"opus" => model(0, 0, 0, 9_999)})

    converted_job = job_fixture(%{ticket: ticket, attempt: 2})

    converted =
      recorded(converted_job, 0, 10, %{output: 5})
      |> Ecto.Changeset.change(converted: true)
      |> Repo.update!()

    result(converted_job, 5, %{"opus" => model(0, 0, 0, 9_999)})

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

    for run <- [none, named, converted, codex] do
      assert %{usage: 25, tokens: %{"output" => 5}} = run_of(run)
    end

    assert run_of(named).models == %{"haiku" => %{"output" => 5}}
    assert Repo.get!(Ticket, ticket.id).usage == before
  end

  # Results that name no model with tokens in them (every one queued behind another) have nothing to
  # restate a run by: it keeps its figure and its null models, and a later run finds it the same.
  test "a run whose results name no model is left exactly as it was" do
    {_ticket, job} = seeded()
    run = recorded(job, 0, 10, %{input: 7})
    result(job, 5, %{})
    result(job, 6, %{"opus" => model(0, 0, 0, 0)})

    assert %{runs: 0, usage: 0} = Restate.run(Repo)
    assert %{models: nil, usage: 7, tokens: %{"input" => 7}} = run_of(run)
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
        result(chat, 5, %{"claude-3-opus" => model(0, 0, 0, 100)})
        run
      end

    assert %{runs: 3} = Restate.run(Repo)

    for run <- runs, do: assert(run_of(run).tokens["output"] == 100)

    # Output 100 weighs 500 as Opus, as it did at the common weights: 475 more than the 25 recorded.
    for chat <- [plain, step, project_chat], do: assert(Repo.get!(Job, chat.id).usage == 475)
    # 475 more, from the step alone.
    assert Repo.get!(Ticket, ticket.id).usage == 7 + 475
  end

  test "it says what it did once, and a second run finds nothing to move" do
    {_ticket, job} = seeded()
    recorded(job, 0, 10, %{output: 5})
    result(job, 5, %{"claude-haiku-5-5" => model(0, 0, 0, 100)})

    # Haiku's 100 output weighs 13 (12.5, rounded), where the 5 recorded weighed 25.
    assert %{runs: 1, usage: -12} = Restate.run(Repo)

    assert %{rows: [[%{"runs" => 1, "usage" => -12, "rule" => "model"} = payload]]} =
             Repo.query!("SELECT payload FROM events WHERE type = 'usage.restated'")

    refute Map.has_key?(payload, "output_tokens")

    assert %{runs: 0, usage: 0} = Restate.run(Repo)

    assert %{num_rows: 1} = Repo.query!("SELECT 1 FROM events WHERE type = 'usage.restated'")
  end
end
