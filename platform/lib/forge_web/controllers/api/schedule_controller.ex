defmodule ForgeWeb.Api.ScheduleController do
  @moduledoc """
  A project's schedules over the API (`docs/design/schedules.md`): what the project page's Workflow
  view draws, as data, and the three things a person does about one.

  - `GET /projects/:project/schedules` — every schedule its files declare, with whether it is on,
    who by, when it fires next, the ticket it last admitted and its problem. The project's members
    and the tokens that reach it with Schedules *read*: a project the token does not reach as a whole
    is a 404.
  - `POST …/schedules/on` and `…/schedules/off`, `{type, name}` — **a project admin's, through a
    person's token with Schedules *write*, and no project token's whatever it holds**: the plug
    says so, and `Forge.Operator` refuses a member in any case.
  - `POST …/schedules/dismiss` — any member's token with Schedules *write*, a project's included.

  `type` is the ticket type whose file declares the schedule, absent for the single
  `.forge/workflow.yml`.
  """

  use ForgeWeb, :controller

  alias Forge.{Operator, Schedules}
  alias ForgeWeb.Api.{Reach, Render}

  action_fallback ForgeWeb.Api.FallbackController

  # Refuses a token without the area before the project is looked up, so the refusal says nothing of
  # whether the project it names exists. Switching one on or off is a person's token only, and the
  # operation still asks that the person be a project admin.
  plug ForgeWeb.Plugs.ApiAccess,
    needs: %{
      index: {:schedules, :read},
      on: {:person, {:schedules, :write}},
      off: {:person, {:schedules, :write}},
      dismiss: {:schedules, :write}
    }

  plug ForgeWeb.Api.Reach, :project

  def index(conn, _params) do
    project = conn.assigns.project

    rows = Schedules.rows(project)

    declared =
      case Forge.Tickets.types(project) do
        {:ok, types} -> Schedules.declared(types, rows)
        # No workflow to read: what is on is still known, by name, with why.
        {:error, reason} -> Schedules.unreadable(rows, reason)
      end

    json(conn, %{schedules: Enum.flat_map(declared, &Render.schedules/1)})
  end

  def on(conn, params) do
    with {:ok, type, name} <- address(params),
         {:ok, row} <-
           Operator.switch_schedule_on(
             conn.assigns.project,
             Reach.actor(conn),
             type,
             name
           ) do
      json(conn, %{schedule: Render.schedule(type, nil, row)})
    end
  end

  def off(conn, params) do
    with {:ok, type, name} <- address(params),
         {:ok, row} <-
           Operator.switch_schedule_off(
             conn.assigns.project,
             Reach.actor(conn),
             type,
             name
           ) do
      json(conn, %{schedule: Render.schedule(type, nil, row)})
    end
  end

  def dismiss(conn, params) do
    with {:ok, type, name} <- address(params),
         {:ok, row} <-
           Operator.dismiss_schedule(conn.assigns.project, Reach.actor(conn), type, name) do
      json(conn, %{schedule: Render.schedule(type, nil, row)})
    end
  end

  # Which schedule a request is about: a name, and the type whose file declares it when it has one.
  defp address(%{"name" => name} = params) when is_binary(name) and name != "" do
    case params["type"] do
      nil -> {:ok, nil, name}
      type when is_binary(type) and type != "" -> {:ok, type, name}
      _ -> {:error, {:bad_request, "type is the name of a ticket type, or absent"}}
    end
  end

  defp address(_params), do: {:error, {:bad_request, "name is the schedule's name"}}
end
