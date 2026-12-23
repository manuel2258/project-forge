defmodule Forge.Jobs.Restate do
  @moduledoc """
  Restates what past Claude Code runs used, by model, from the results the platform kept
  (`docs/design/capacity.md` § Usage in weighted tokens, tickets 122 and 120).

  Every `result` Claude Code writes says what the process used since its previous result, per model
  (`model_usage_since_last_result`) and every one is kept for good as a `job.harness.finished`
  event (`docs/design/storage.md` § Retention). Ticket 122 read them to correct output tokens,
  which a worker before 0.36.0 took from placeholders; ticket 120 weighs each model by its class
  and keeps a run's tokens per model (`job_runs.models`). This reads the results by the one rule
  the worker now settles by (`ForgeCore.Usage.by_model/1`).

  **For a run** that is closed, unconverted, has `models` null and has results naming a model, in
  order: `models` becomes the results summed per model; `tokens` become, per kind, the larger of
  what it recorded and those models' sum; and its `usage` becomes those tokens weighed per model
  (`ForgeCore.Usage.weigh/2`), the part the models do not account for (calls streamed after the
  last result) at the common weights and read back as `model not recorded`. **The figure may go
  down**, which ticket 122's could not: a run of Sonnet or Haiku weighs less than it did at the
  common weights. The difference, up or down, is added to the run's job (`jobs.usage`) and, where
  the run's usage went to its ticket in the first place — a workflow job's, and a conversation's
  only when it is a step (`Forge.Jobs.Job.step?/1`) — to `tickets.usage`, neither below zero.
  What reads `job_runs` (the day's total, each credential's spend, the Usage page) follows the run;
  what reads `jobs.usage` or `tickets.usage` (the ledger, the ticket pages, the CLI) follows the
  two additions. Restating moves no ticket: one stuck on its allowance stays stuck.

  **Once**: a restated run has `models`, which is what the next run of this finds it by. A run
  whose results name no model (every one empty) is left exactly as it is, and so is found again and
  left again.

  **Only closed runs are restated.** An open run has not reported yet, and when it does the
  platform adds its whole figure to the run, its job and its ticket (`Forge.Jobs.Runs.close/5`):
  a restated sum under that would be counted twice. A result written by a run that is still open
  falls to no run, not to an earlier one. (A conversation's open run is skipped too, although its
  figure is set and not added: it is left as recorded.)

  **A result belongs to the run that was open when it was written**, by order: the first run, in
  the order they started, that had not closed before the result's second. A swap opens the next run
  in the second its predecessor closed, or the one after (`Forge.Jobs.Swap`), so a result written in
  a run's closing second is that run's.

  **Left as they are:** a converted run (its figure came from dollars), a run with `models`
  already, a run none of whose results carries the field (it ended without one, it is Codex's, or it
  predates the field), and `extensions.usage_before`, which records what was known at the time. A
  run of several processes some of which wrote no result is restated to a lower bound: nothing kept
  says what the others used.

  **Ticket 122's migration does not run this any more**: its own rule (the larger of what a run
  recorded and what its results hold, per kind, usage never lowered) is the first half of this one,
  whose tokens are the same and whose usage is weighed by model. A node that migrates from before
  0.36.0 runs this once, in `usage_by_model`, and reaches the figures the two in turn would have:
  the tokens are `max(recorded, results)` per kind either way, and the net change to a job and a
  ticket is the difference between the old usage and the final one, whether it is taken in one step
  or in two. (Only the clamp at zero, which a sum that holds its runs never reaches, could tell them
  apart.)
  """

  alias ForgeCore.Usage

  @type summary :: %{runs: non_neg_integer(), usage: integer()}

  @doc """
  Restates every run there are results for, inside the caller's transaction, and records it
  (a `usage.restated` event, when any run was restated). Returns how many runs were restated and by
  how much weighted tokens in all, signed.
  """
  @spec run(module()) :: summary()
  def run(repo) do
    summary =
      repo
      |> job_ids()
      |> Enum.reduce(%{runs: 0, usage: 0}, fn job_id, acc ->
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

    {moved, delta} =
      Enum.reduce(runs, {0, 0}, fn run, {moved, delta} ->
        with sum when sum != nil <- Map.get(sums, run.id),
             false <- run.converted,
             nil <- run.models,
             %{} = change <- change(run, sum) do
          update_run(repo, run, change)
          {moved + 1, delta + change.delta}
        else
          _ -> {moved, delta}
        end
      end)

    if delta != 0, do: add_to_job_and_ticket(repo, job_id, delta)
    %{runs: moved, usage: delta}
  end

  defp runs(repo, job_id) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT id, started_at, finished_at, usage, tokens, converted, models
          FROM job_runs WHERE job_id = $1 AND finished_at IS NOT NULL
         ORDER BY started_at, inserted_at, id
        """,
        [job_id]
      )

    Enum.map(rows, fn [id, started, finished, usage, tokens, converted, models] ->
      %{
        id: id,
        started_at: started,
        finished_at: finished,
        usage: usage,
        tokens: Usage.normalize(tokens),
        converted: converted,
        models: models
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

    for [at, since] <- rows, models = Usage.by_model(since), do: {at, models}
  end

  # Run id => the results written while it was the open one, summed per model.
  defp sums_by_run(results, runs) do
    {sums, _rest} =
      Enum.reduce(results, {%{}, runs}, fn {at, models}, {sums, remaining} ->
        case Enum.drop_while(remaining, &closed_before?(&1, at)) do
          [run | _] = open ->
            {Map.update(sums, run.id, models, &Usage.add_models(&1, models)), open}

          [] ->
            {sums, []}
        end
      end)

    sums
  end

  defp closed_before?(%{finished_at: finished}, at),
    do: NaiveDateTime.compare(finished, at) == :lt

  # A run whose results name no model with tokens in them has nothing to restate it by and stays
  # as it is, `models` null included.
  defp change(run, sums) do
    models = for {name, used} <- sums, not zero?(used), into: %{}, do: {name, used}

    if models == %{} do
      nil
    else
      named =
        Enum.reduce(models, Usage.empty(), fn {_name, used}, acc -> Usage.add(acc, used) end)

      tokens = Map.new(Usage.kinds(), fn kind -> {kind, max(run.tokens[kind], named[kind])} end)
      usage = Usage.weigh(tokens, models)

      %{models: models, tokens: tokens, usage: usage, delta: usage - run.usage}
    end
  end

  defp zero?(used), do: Enum.all?(Usage.kinds(), &(used[&1] == 0))

  defp update_run(repo, run, change) do
    repo.query!("UPDATE job_runs SET usage = $1, tokens = $2, models = $3 WHERE id = $4", [
      change.usage,
      stringify(change.tokens),
      Map.new(change.models, fn {name, used} -> {name, stringify(used)} end),
      run.id
    ])
  end

  defp stringify(tokens), do: Map.new(tokens, fn {kind, n} -> {Atom.to_string(kind), n} end)

  defp add_to_job_and_ticket(repo, job_id, delta) do
    repo.query!("UPDATE jobs SET usage = GREATEST(usage + $1, 0) WHERE id = $2", [delta, job_id])

    repo.query!(
      """
      UPDATE tickets SET usage = GREATEST(usage + $1, 0)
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
              jsonb_build_object('runs', $1::bigint, 'usage', $2::bigint, 'rule', 'model'),
              now() AT TIME ZONE 'utc')
      """,
      [summary.runs, summary.usage]
    )
  end
end
