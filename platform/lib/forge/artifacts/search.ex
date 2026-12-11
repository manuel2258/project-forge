defmodule Forge.Artifacts.Search do
  @moduledoc """
  Text search over the documents a caller may read (`search_documents`, `docs/design/api-and-ui.md`
  § MCP): a case-insensitive substring over the inline text of document versions, scoped by the
  projects the caller passes and by nothing else.

  **The caller scopes it** — the projects (and, for a ticket token, the tickets) come from
  `Forge.Tokens.Guard`, so what is searched is what the token reaches, and a project out of reach is
  never queried. What counts as a document here is a version with text in the database: a file in
  the blob store, a commit, a proposal (`proposal-*`, which `tickets/` has) and a transcript are not.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Artifacts.{Artifact, Version}
  alias Forge.Projects.Project
  alias Forge.Repo
  alias Forge.Tickets.Ticket

  @line_max 300
  @default_limit 50
  @max_limit 200

  @type match :: %{
          project: String.t(),
          number: pos_integer(),
          document: String.t(),
          version: pos_integer(),
          line: pos_integer(),
          text: String.t()
        }

  @doc "The most matches a search returns, and how many it returns when not told."
  @spec limits() :: %{default: pos_integer(), max: pos_integer()}
  def limits, do: %{default: @default_limit, max: @max_limit}

  @doc """
  The matches of `query` in the documents of `project_ids`, newest ticket first and, within a
  document, its newest version first. Options: `:ticket_ids` (only these tickets), `:number` (only
  this ticket number), `:all_versions` (default false: each document's latest version only) and
  `:limit` (default #{@default_limit}, at most #{@max_limit}). `:truncated` says there were more.
  """
  @spec run([String.t()], String.t(), keyword()) :: %{matches: [match()], truncated: boolean()}
  def run(project_ids, query, opts \\ []) when is_binary(query) do
    # `min(@max_limit)` is not reached through the one caller (`Tools` refuses a limit above it
    # with a 400 before asking), so no test through the door can fail on it, and none is written
    # here: a direct call with more than 200 matches would be the only way.
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)
    needle = String.downcase(query)

    rows =
      project_ids
      |> base(Keyword.put(opts, :needle, needle))
      |> Repo.all()
      |> Enum.flat_map(&match(&1, needle))

    %{matches: Enum.take(rows, limit), truncated: length(rows) > limit}
  end

  defp base(project_ids, opts) do
    needle = Keyword.fetch!(opts, :needle)

    query =
      from a in Artifact,
        join: v in Version,
        on: v.artifact_id == a.id,
        join: t in Ticket,
        on: t.id == a.ticket_id,
        join: p in Project,
        on: p.id == t.project_id,
        where:
          t.project_id in ^project_ids and not is_nil(v.content) and a.name != "changeset" and
            not like(a.name, "proposal-%") and not like(a.name, "transcript-%") and
            fragment("strpos(lower(?), ?) > 0", v.content, ^needle),
        order_by: [desc: t.number, asc: a.name, desc: v.version],
        # Bounded: the lines are read out of each, and no search needs more than a few hundred.
        limit: ^(@max_limit * 4),
        select: %{
          project: p.name,
          number: t.number,
          document: a.name,
          version: v.version,
          content: v.content
        }

    query
    |> only_tickets(opts[:ticket_ids])
    |> only_number(opts[:number])
    |> latest_only(opts[:all_versions])
  end

  defp only_tickets(query, nil), do: query
  defp only_tickets(query, ids), do: from([a, v, t] in query, where: t.id in ^ids)

  defp only_number(query, nil), do: query
  defp only_number(query, number), do: from([a, v, t] in query, where: t.number == ^number)

  defp latest_only(query, true), do: query

  defp latest_only(query, _latest) do
    from([a, v] in query,
      where:
        v.version ==
          fragment(
            "(select max(av.version) from artifact_versions av where av.artifact_id = ?)",
            a.id
          )
    )
  end

  defp match(%{content: content} = row, needle) do
    found =
      content
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.find(fn {line, _n} -> String.contains?(String.downcase(line), needle) end)

    case found do
      {line, n} -> [row |> Map.delete(:content) |> Map.merge(%{line: n, text: cut(line)})]
      nil -> []
    end
  end

  defp cut(line) do
    line = String.trim(line)
    if String.length(line) > @line_max, do: String.slice(line, 0, @line_max) <> "…", else: line
  end
end
