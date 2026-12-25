defmodule ForgeWeb.BacklogLive do
  @moduledoc """
  A project's backlog (`docs/design/ui.md` § The backlog page): every open ticket in the order it
  will be started, by milestone and by priority, with what each waits on. It is the page the project's
  *Backlog* tab leads to and replaces the Milestones view of the project page.

  Its events are `ForgeWeb.BacklogEvents`, shared with `ForgeWeb.MilestoneLive`, and so is what it
  hears (`BacklogEvents.info/3`): its project's topic, and the queue topic's changes of its own
  project, which the frame hands on — so a change of another project's ticket reads nothing.
  """

  use ForgeWeb, :live_view

  alias Forge.{Events, Milestones}
  alias ForgeWeb.{BacklogEvents, BacklogViews}
  alias ForgeWeb.Operator.Drafts

  @impl true
  def mount(%{"name" => name}, _session, socket) do
    {project, _scope} = ForgeWeb.Access.project_by_name!(socket.assigns.current_scope, name)

    if connected?(socket), do: Events.subscribe_project(project.id)

    {:ok,
     socket
     |> assign(
       project: project,
       page_title: "#{project.name} backlog",
       drafts: Drafts.init(),
       refusal: nil,
       menu: nil
     )
     |> ForgeWeb.Capacity.project(project)
     |> ForgeWeb.Frame.hear_queue(project.id)
     |> load()}
  end

  defp load(%{assigns: %{project: project}} = socket) do
    user = socket.assigns.current_scope.user

    assign(socket,
      overview: BacklogEvents.with_waiting(Milestones.overview(project.id), user, project),
      options: Forge.Tickets.Dependencies.options(project.id)
    )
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
      title="Backlog"
      subline={subline(@overview)}
      context={{@project.name, ~p"/projects/#{@project.name}"}}
      back={{@project.name, ~p"/projects/#{@project.name}"}}
      views={ForgeWeb.ProjectLive.strip(@project, %{}, :navigate)}
      view="backlog"
      measure="52rem"
    >
      <BacklogViews.backlog
        overview={@overview}
        project={@project}
        drafts={@drafts}
        refusal={@refusal}
        options={@options}
        menu={@menu}
      />
    </Layouts.app>
    """
  end

  defp subline(overview) do
    open =
      length(overview.unplaced) + Enum.sum(Enum.map(overview.milestones, &length(&1.open)))

    "#{open} open"
  end
end
