defmodule Forge.Ledger do
  @moduledoc """
  The ledger of the jobs that ran in a project, or on one ticket: what `list_jobs` returns over MCP
  (`docs/design/archive.md` § The ledger, `docs/design/api-and-ui.md` § MCP). It was `jobs.tsv` in
  the archive folder; the columns are the same, in the same order, and the rules are the same.

  **No credential, no machine and no owner is read at all.** A field the platform did not record is
  nil (`n/a` in the old file) and the row is kept: a job that never started is still a job that ran
  here. A title or a state is text and never opens another column.

  Every question takes the project and scopes its query by it, so a ticket of another project is no
  row of this one.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Jobs.{Job, Run}
  alias Forge.Repo
  alias Forge.Tickets.Ticket

  @columns ~w(ticket state attempt kind outcome status started_at finished_at turns usage model effort memory_max cores runs extensions extension_tokens restarted extension_seconds start start_by start_reason start_size compacted_before compacted_after)

  @doc """
  The twenty-five column names, in the order the ledger has always had them: the nineteen it began
  with, then how the attempt began (`start`, who chose it, why, and the size it read) and the
  context a compaction took from and to (the job's largest, where more than one run compacted).
  Null where nothing was recorded.
  """
  @spec columns() :: [String.t()]
  def columns, do: @columns

  @doc """
  The jobs of `project_id` (of one ticket when `ticket_id` is given), oldest first, as maps of
  `columns/0` to values with nil where a figure was not recorded: `%{rows: [...], total: n}`.
  `offset` and `limit` page them; `total` is how many there are.
  """
  @spec jobs(String.t(), String.t() | nil, keyword()) :: %{
          rows: [%{String.t() => term()}],
          total: non_neg_integer()
        }
  def jobs(project_id, ticket_id \\ nil, opts \\ []) do
    rows = query(project_id, ticket_id)
    offset = Keyword.get(opts, :offset, 0)
    limit = Keyword.get(opts, :limit)

    page = rows |> Enum.drop(offset) |> then(&if(limit, do: Enum.take(&1, limit), else: &1))
    %{rows: Enum.map(page, &entry/1), total: length(rows)}
  end

  defp entry(row), do: @columns |> Enum.zip(Enum.map(row, &value/1)) |> Map.new()

  defp value(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp value(%Decimal{} = number), do: Decimal.to_string(number, :normal)

  defp value(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp value(value) when is_binary(value), do: cell(value)
  defp value(value), do: value

  # A title or a state is one cell: no tab or line break may open another.
  defp cell(text), do: String.replace(text, ~r/[\s|]+/, " ")

  defp query(project_id, ticket_id) do
    # Only this project's runs: unfiltered, every listing and every refresh of one aggregated the
    # whole node's. Dropping the filter is an equivalent mutant — the join on `job_id` below pairs
    # each job with its own runs either way — so nothing observable tells the two apart.
    runs =
      from r in Run,
        join: rj in Job,
        on: rj.id == r.job_id,
        where: rj.project_id == ^project_id,
        group_by: r.job_id,
        select: %{
          job_id: r.job_id,
          n: count(r.id),
          before: max(r.compacted_before),
          after: max(r.compacted_after)
        }

    # What a person gave each job (`Forge.Jobs.Extension`): how many times, how many tokens and how
    # many seconds, and not who or why — the ledger names no person (`docs/design/archive.md` § The ledger).
    #
    # The `project_id` filter below is an equivalent mutant: the outer query keeps only this
    # project's jobs and joins on `job_id`, so another project's rows never reach the result. It
    # narrows what the aggregate reads, as `runs` above does.
    extensions =
      from e in Forge.Jobs.Extension,
        join: ej in Job,
        on: ej.id == e.job_id,
        where: ej.project_id == ^project_id,
        group_by: e.job_id,
        select: %{
          job_id: e.job_id,
          n: count(e.id),
          tokens: type(coalesce(sum(e.tokens), 0), :integer),
          # Whole seconds, as every integer column of the ledger is, summed per extension rather
          # than rounded from a sum.
          seconds: type(fragment("coalesce(sum(? / 1000), 0)", e.timeout_ms), :integer)
        }

    query =
      from j in Job,
        left_join: t in Ticket,
        on: t.id == j.ticket_id,
        left_join: r in subquery(runs),
        on: r.job_id == j.id,
        left_join: x in subquery(extensions),
        on: x.job_id == j.id,
        where: j.project_id == ^project_id,
        order_by: [j.inserted_at, j.id],
        select: [
          t.number,
          j.state,
          j.attempt,
          j.kind,
          j.outcome,
          j.status,
          j.started_at,
          j.finished_at,
          j.turns,
          j.usage,
          fragment("coalesce(?, ?->>'model')", j.model, j.spec),
          fragment("coalesce(?, ?->>'effort')", j.effort, j.spec),
          j.memory_max,
          j.cores,
          coalesce(r.n, 0),
          coalesce(x.n, 0),
          coalesce(x.tokens, 0),
          not is_nil(j.restart_id),
          coalesce(x.seconds, 0),
          j.start,
          j.start_by,
          j.start_reason,
          j.start_size,
          r.before,
          r.after
        ]

    query = if ticket_id, do: from([j] in query, where: j.ticket_id == ^ticket_id), else: query
    Repo.all(query)
  end
end
