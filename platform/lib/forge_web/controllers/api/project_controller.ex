defmodule ForgeWeb.Api.ProjectController do
  use ForgeWeb, :controller

  alias Forge.Operator
  alias Forge.Tickets
  alias ForgeWeb.Api.{Reach, Render}

  action_fallback ForgeWeb.Api.FallbackController

  # The baseline every token has, and the one thing a person's token holds apart from its areas:
  # registering a project (`docs/design/tokens.md`). A project's token is for one that exists.
  plug ForgeWeb.Plugs.ApiAccess,
    needs: %{index: :baseline, show: :baseline, create: {:person, :register_projects}}

  def index(conn, _params),
    do: json(conn, %{projects: conn |> Reach.projects() |> Enum.map(&Render.project/1)})

  # One project the token reaches, with where its repository is and the ticket types it admits:
  # what an agent needs before it can open a ticket (`docs/design/outside-work.md`). Another
  # project's is the 404 of one that is not there; the types are read from the repository, so the
  # answer is a moment and not a guarantee, as the ticket form's is.
  def show(conn, %{"project" => name}) do
    case Reach.find_project(conn, name) do
      nil -> {:error, :not_found}
      project -> json(conn, Render.project_detail(project, Tickets.types(project)))
    end
  end

  # The API names the project; the repository is created under the platform's repos
  # directory. Registering an arbitrary path is a command-line operation.
  def create(conn, params) do
    with {:ok, project} <-
           Operator.register_project(
             Reach.actor(conn),
             params["name"],
             params["default_branch"] || "main"
           ) do
      conn |> put_status(:created) |> json(Render.project(project))
    end
  end
end
