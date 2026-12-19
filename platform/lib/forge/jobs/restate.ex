defmodule Forge.Jobs.Restate do
  @moduledoc """
  Restates what past Claude Code runs used, from the results the platform kept
  (`docs/design/capacity.md` § Usage in weighted tokens, ticket 122).

  Until 0.36.0 a worker took a run's output tokens from the `assistant` lines it streamed, where
  they are a few tokens' placeholder, and counted nothing else the stream does not show. Every
  `result` Claude Code writes says what the process used since its previous result
  (`model_usage_since_last_result`) and every one is kept for good as a `job.harness.finished`
  event (`docs/design/storage.md` § Retention). This reads them again by the one rule the worker
  now settles by (`ForgeCore.Usage.from_model_usage/1`).

  **For a run**, in order: the sum of its results' figures, per kind; the run's tokens become
  the larger of that and what it recorded; its `usage` is those tokens weighed, and never less than
  it was. The difference is added to the run's job (`jobs.usage`) and, where the run's usage went to
  its ticket in the first place — a workflow job's, and a conversation's only when it is a step
  (`Forge.Jobs.Job.step?/1`) — to `tickets.usage`. What reads `job_runs` (the day's total, each
  credential's spend, the Usage page) follows the run; what reads `jobs.usage` or `tickets.usage`
  (the ledger, the ticket pages, the CLI) follows the two additions.

  **Only closed runs are restated.** An open run has not reported yet, and when it does the
  platform adds its whole figure to the run, its job and its ticket (`Forge.Jobs.Runs.close/5`):
  a restated sum under that would be counted twice. A result written by a run that is still open
  falls to no run, not to an earlier one. (A conversation's open run is skipped too, although its
  figure is set and not added: it is left as recorded.)

  **A result belongs to the run that was open when it was written**, by order: the first run, in
  the order they started, that had not closed before the result's second. A swap opens the next run
  in the second its predecessor closed, or the one after (`Forge.Jobs.Swap`), so a result written in
  a run's closing second is that run's.

  **Left as they are:** a converted run (its figure came from dollars), a run none of whose results
  carries the field (it ended without one, it is Codex's, or it predates the field),
  and `extensions.usage_before`, which records what was known at the time. A run of several
  processes some of which wrote no result is restated to a lower bound: nothing kept says what the
  others used.
  """

  alias ForgeCore.Usage

  @type summary :: %{
          runs: non_neg_integer(),
          usage: non_neg_integer(),
          output_tokens: non_neg_integer()
        }

  @doc """
  Restates every run there are results for, inside the caller's transaction, and records it
  (a `usage.restated` event, when any run moved). Returns how many runs moved and by how much.
  """
  @spec run(module()) :: summary()
  def run(repo) do
    summary =
      repo
      |> job_ids()
      |> Enum.reduce(%{runs: 0, usage: 0, output_tokens: 0}, fn job_id, acc ->
        job_id |> restate(repo) |> merge(acc)
      end)

    if summary.runs > 0, do: record(repo, summary)
    summary
  end

  defp merge(a, b), do: Map.new(a, fn {key, n} -> {key, n + Map.fetch!(b, key)} end)

  # The `IS NOT NULL` on the field only narrows which jobs are read: `results/2` drops a result
  # without it, so removing the condition changes no figure. It is an equivalent mutant, kept
  # because most jobs have no such result and the query is cheaper without reading them.
  defp job_ids(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT DISTINCT job_id FROM events
       WHERE type = 'job.harness.finished' AND job_id IS NOT NULL
         AND payload->'raw'->'model_usage_since_last_result' IS NOT NULL
      """)

    Enum.map(rows, fn [id] -> id end)
  end

  defp restate(job_id, repo) do
    runs = runs(repo, job_id)
    sums = job_id |> results(repo) |> sums_by_run(runs)

    {moved, delta_usage, delta_output} =
      Enum.reduce(runs, {0, 0, 0}, fn run, {moved, usage, output} ->
        with sum when sum != nil <- Map.get(sums, run.id),
             false <- run.converted,
             %{} = change <- change(run, sum) do
          update_run(repo, run, change)
          {moved + 1, usage + change.delta, output + change.output}
        else
          _ -> {moved, usage, output}
        end
      end)

    if delta_usage > 0, do: add_to_job_and_ticket(repo, job_id, delta_usage)
    %{runs: moved, usage: delta_usage, output_tokens: delta_output}
  end

  defp runs(repo, job_id) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT id, started_at, finished_at, usage, tokens, converted
          FROM job_runs WHERE job_id = $1 AND finished_at IS NOT NULL
         ORDER BY started_at, inserted_at, id
        """,
        [job_id]
      )

    Enum.map(rows, fn [id, started, finished, usage, tokens, converted] ->
      %{
        id: id,
        started_at: started,
        finished_at: finished,
        usage: usage,
        tokens: Usage.normalize(tokens),
        converted: converted
      }
    end)
  end

  defp results(job_id, repo) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT inserted_at, payload->'raw'->'model_usage_since_last_result' FROM events
         WHERE job_id = $1 AND type = 'job.harness.finished'
         ORDER BY seq
        """,
        [job_id]
      )

    for [at, since] <- rows, tokens = Usage.from_model_usage(since), do: {at, tokens}
  end

  # Run id => summed tokens of the results written while it was the open one.
  defp sums_by_run(results, runs) do
    {sums, _rest} =
      Enum.reduce(results, {%{}, runs}, fn {at, tokens}, {sums, remaining} ->
        case Enum.drop_while(remaining, &closed_before?(&1, at)) do
          [run | _] = open ->
            {Map.update(sums, run.id, tokens, &Usage.add(&1, tokens)), open}

          [] ->
            {sums, []}
        end
      end)

    sums
  end

  defp closed_before?(%{finished_at: finished}, at),
    do: NaiveDateTime.compare(finished, at) == :lt

  defp change(run, sum) do
    tokens = Map.new(Usage.kinds(), fn kind -> {kind, max(run.tokens[kind], sum[kind])} end)
    usage = max(run.usage, Usage.weigh(tokens))

    if tokens == run.tokens and usage == run.usage,
      do: nil,
      else: %{
        tokens: tokens,
        usage: usage,
        delta: usage - run.usage,
        output: tokens.output - run.tokens.output
      }
  end

  defp update_run(repo, run, change) do
    repo.query!("UPDATE job_runs SET usage = $1, tokens = $2 WHERE id = $3", [
      change.usage,
      Map.new(change.tokens, fn {kind, n} -> {Atom.to_string(kind), n} end),
      run.id
    ])
  end

  defp add_to_job_and_ticket(repo, job_id, delta) do
    repo.query!("UPDATE jobs SET usage = usage + $1 WHERE id = $2", [delta, job_id])

    repo.query!(
      """
      UPDATE tickets SET usage = usage + $1
       WHERE id = (SELECT ticket_id FROM jobs
                    WHERE id = $2 AND NOT (kind = 'chat' AND state IS NULL))
      """,
      [delta, job_id]
    )
  end

  defp record(repo, summary) do
    repo.query!(
      """
      INSERT INTO events (actor, type, payload, inserted_at)
      VALUES ('{"kind":"system","id":null}'::jsonb, 'usage.restated',
              jsonb_build_object('runs', $1::bigint, 'usage', $2::bigint,
                                 'output_tokens', $3::bigint),
              now() AT TIME ZONE 'utc')
      """,
      [summary.runs, summary.usage, summary.output_tokens]
    )
  end
end
