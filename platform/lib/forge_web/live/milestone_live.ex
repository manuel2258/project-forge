defmodule ForgeWeb.MilestoneLive do
  @moduledoc """
  One milestone of a project, on a page of its own (`docs/design/ui.md` § A milestone's page): its
  progress and the tokens its tickets have spent, its open tickets in their priority groups, **Release
  the top ticket**, and what a milestone can be told — rename, describe, make current, close,
  reopen. A milestone of another project, or none, is not found.

  Its events are `ForgeWeb.BacklogEvents`, shared with `ForgeWeb.BacklogLive`, and it hears what
  that page hears and nothing more.
  """

  use ForgeWeb, :live_view

  alias Forge.{Events, Milestones}
  alias ForgeWeb.{BacklogEvents, BacklogViews}
  alias ForgeWeb.Operator.Drafts

  @impl true
  def mount(%{"name" => name, "id" => id}, _session, socket) do
    {project, _scope} = ForgeWeb.Access.project_by_name!(socket.assigns.current_scope, name)

    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = page <- Milestones.page(project.id, uuid) do
      if connected?(socket), do: Events.subscribe_project(project.id)

      {:ok,
       socket
       |> assign(
         project: project,
         milestone_id: uuid,
         page_title: "#{page.entry.milestone.name} · #{project.name}",
         drafts: Drafts.init(),
         refusal: nil,
         menu: nil
       )
       |> ForgeWeb.Capacity.project(project)
       |> ForgeWeb.Frame.hear_queue(project.id)
       |> load()}
    else
      _none -> raise Ecto.NoResultsError, queryable: Forge.Milestones.Milestone
    end
  end

  # The page's own `overview` is what `BacklogEvents` reads to place a move.
  defp load(%{assigns: %{project: project, milestone_id: id}} = socket) do
    case Milestones.page(project.id, id) do
      nil ->
        push_navigate(socket, to: ~p"/projects/#{project.name}/backlog")

      page ->
        page = BacklogEvents.with_waiting(page, socket.assigns.current_scope.user, project)

        assign(socket,
          page: page,
          overview: page,
          options: Forge.Tickets.Dependencies.options(project.id)
        )
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    case BacklogEvents.handle(event, params, socket, &load/1) do
      :unknown -> {:noreply, socket}
      answer -> answer
    end
  end

  @impl true
  def handle_info(message, socket), do: BacklogEvents.info(message, socket, &load/1)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title={@page.entry.milestone.name}
      subline={@project.name}
      context={{"Backlog", ~p"/projects/#{@project.name}/backlog"}}
      back={{"Backlog", ~p"/projects/#{@project.name}/backlog"}}
      views={ForgeWeb.ProjectLive.strip(@project, %{}, :navigate)}
      view="backlog"
      measure="44rem"
    >
      <BacklogViews.milestone
        page={@page}
        project={@project}
        drafts={@drafts}
        refusal={@refusal}
        options={@options}
        menu={@menu}
      />
    </Layouts.app>
    """
  end
end
