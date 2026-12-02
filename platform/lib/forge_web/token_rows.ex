defmodule ForgeWeb.TokenRows do
  @moduledoc """
  What a page needs from the database to draw tokens, so that `ForgeWeb.TokenWords` and the
  components can stay pure: the names of the projects a token mentions, the numbers of the tickets
  it names, which projects the viewer is in now, and the open tickets a form may offer for a
  *write one ticket's branch* token (`docs/design/ui.md` § Project settings › Tokens).

  Both pages — project settings and You — build their rows here.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Git.Token
  alias Forge.Projects
  alias Forge.Projects.Project
  alias Forge.Repo
  alias Forge.Tickets.Ticket
  alias ForgeWeb.TokenWords

  @doc """
  The rows of `tokens` as a page draws them. Options: `:viewer` (the `%User{}` looking, on You: a
  person's token is judged against *their* memberships now) or `:project` (project settings: its
  default branch is named, and every project a token names is reachable).
  """
  @spec rows([Token.t()], keyword(), DateTime.t()) :: [map()]
  def rows(tokens, opts, now \\ DateTime.utc_now()) do
    ctx = context(tokens, opts)
    Enum.map(tokens, &TokenWords.row(&1, ctx, now))
  end

  @doc "The context `ForgeWeb.TokenWords` reads, loaded for `tokens`."
  @spec context([Token.t()], keyword()) :: map()
  def context(tokens, opts) do
    viewer = opts[:viewer]
    project = opts[:project]

    branch_ticket_ids =
      for %Token{git_access: :branch, ticket_id: id} <- tokens, is_binary(id), do: id

    tickets = tickets(branch_ticket_ids)

    project_ids =
      Enum.uniq(
        for(%{project_id: id} <- Map.values(tickets), do: id) ++
          for(
            token <- tokens,
            id <- named_projects(token),
            is_binary(id),
            do: id
          ) ++ if(project, do: [project.id], else: [])
      )

    %{
      viewer_id: viewer && viewer.id,
      member_ids: viewer && MapSet.new(Projects.list(viewer), & &1.id),
      project_names: names(project_ids),
      tickets: tickets,
      default_branch: project && project.default_branch,
      show_project: not is_nil(viewer)
    }
  end

  defp named_projects(%Token{} = token) do
    [token.project_id] ++
      Enum.map(loaded(token.chosen_projects), & &1.project_id) ++
      for(%{ticket: %Ticket{project_id: id}} <- loaded(token.chosen_tickets), do: id)
  end

  defp loaded(%Ecto.Association.NotLoaded{}), do: []
  defp loaded(list) when is_list(list), do: list

  defp tickets([]), do: %{}

  defp tickets(ids) do
    Repo.all(
      from t in Ticket,
        where: t.id in ^ids,
        select: {t.id, %{number: t.number, project_id: t.project_id}}
    )
    |> Map.new()
  end

  defp names([]), do: %{}

  defp names(ids),
    do: Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.name}) |> Map.new()

  @doc """
  The open tickets of `projects`, each with its project's name, by project and number: what a
  *write one ticket's branch* choice may name.
  """
  @spec offerable_tickets([Project.t()]) :: [map()]
  def offerable_tickets([]), do: []

  def offerable_tickets(projects) do
    ids = Enum.map(projects, & &1.id)

    Repo.all(
      from t in Ticket,
        join: p in Project,
        on: p.id == t.project_id,
        where: t.project_id in ^ids and t.status in ^Ticket.open_statuses(),
        order_by: [asc: p.name, asc: t.number],
        select: %{
          id: t.id,
          number: t.number,
          title: t.title,
          branch: t.branch,
          project_id: t.project_id,
          project_name: p.name
        }
    )
  end

  @doc "The count of live tokens among `rows`, which a heading says."
  @spec live_count([map()]) :: non_neg_integer()
  def live_count(rows), do: Enum.count(rows, & &1.live)

  @doc "The tokens in `rows` that end soon or never, which the index row says in warning."
  @spec lapsing_count([map()]) :: non_neg_integer()
  def lapsing_count(rows),
    do: Enum.count(rows, &(&1.live and &1.warn and &1.expiry_kind == :live))
end
