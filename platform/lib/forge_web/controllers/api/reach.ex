defmodule ForgeWeb.Api.Reach do
  @moduledoc """
  What a token reaches, at the JSON API and MCP doors: `Forge.Tokens.Guard`'s reach questions asked
  of a request's scope, and the plug that loads what a route names (`docs/design/tokens.md`
  § Reach). It replaces the copies of `member?`, `scoped_projects` and `find_project` every
  controller used to carry.

  **Outside the reach is a 404 with the body of a thing that does not exist**, and a list leaves it
  out. Nothing here is cached: each question reads the owner's memberships and the chosen projects
  and tickets from the database, so a member removed from a project loses it at the next request.
  The operation behind a route asks again (`Forge.Operator`), so this is the first answer and not the
  only one.

  As a plug (`plug ForgeWeb.Api.Reach, :ticket` or `:project`) it assigns `:ticket` and `:project`,
  or `:project` alone for a route about a project as a whole (a ticket token does not reach one: it
  is a 404, as for a project that is not there).
  """

  import Plug.Conn

  alias Forge.Accounts.Scope
  alias Forge.Git.Token
  alias Forge.Projects.Project
  alias Forge.Tickets
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.Guard

  @type scoped :: Scope.t() | Plug.Conn.t()

  @doc "The token a request came with: the actor every operation takes."
  @spec actor(scoped()) :: Token.t()
  def actor(%Plug.Conn{assigns: %{current_scope: scope}}), do: actor(scope)
  def actor(%Scope{token: %Token{} = token}), do: token

  @doc "The projects the token reaches, by name (the baseline's list)."
  @spec projects(scoped()) :: [Project.t()]
  def projects(scoped), do: scoped |> actor() |> Guard.projects()

  @doc "The reached project called `name`, or nil: one outside the reach is one that is not there."
  @spec find_project(scoped(), String.t()) :: Project.t() | nil
  def find_project(scoped, name), do: Enum.find(projects(scoped), &(&1.name == name))

  @doc "As `find_project/2`, for something about the project as a whole: not for a ticket token."
  @spec find_whole_project(scoped(), String.t()) :: Project.t() | nil
  def find_whole_project(scoped, name) do
    with %Project{} = project <- find_project(scoped, name),
         true <- Guard.whole_project?(actor(scoped), project) do
      project
    else
      _other -> nil
    end
  end

  @doc "Whether the token reaches `ticket`."
  @spec ticket?(scoped(), Ticket.t()) :: boolean()
  def ticket?(scoped, %Ticket{} = ticket), do: scoped |> actor() |> Guard.ticket?(ticket)

  @doc "`tickets` less the ones the token does not reach."
  @spec visible([Ticket.t()], scoped()) :: [Ticket.t()]
  def visible(tickets, scoped) do
    token = actor(scoped)

    case token.reach do
      :tickets ->
        chosen = MapSet.new(Guard.chosen_ticket_ids(token))
        Enum.filter(tickets, &MapSet.member?(chosen, &1.id))

      _whole ->
        tickets
    end
  end

  def init(kind) when kind in [:ticket, :project], do: kind

  def call(%{params: %{"project" => name, "number" => number}} = conn, :ticket) do
    case Tickets.fetch(name, number) do
      {:ok, ticket, project} ->
        if ticket?(conn, ticket),
          do: conn |> assign(:project, project) |> assign(:ticket, ticket),
          else: missing_ticket(conn, name, number)

      :error ->
        missing_ticket(conn, name, number)
    end
  end

  def call(%{params: %{"project" => name}} = conn, :project) do
    case find_whole_project(conn, name) do
      %Project{} = project ->
        assign(conn, :project, project)

      nil ->
        conn
        |> put_status(:not_found)
        |> Phoenix.Controller.json(%{error: %{reason: "not_found", detail: nil}})
        |> halt()
    end
  end

  defp missing_ticket(conn, name, number) do
    conn
    |> put_status(:not_found)
    |> Phoenix.Controller.json(%{
      error: %{reason: "not_found", detail: "no ticket #{name}##{number}"}
    })
    |> halt()
  end
end
