defmodule ForgeWeb.BacklogEvents do
  @moduledoc """
  The events behind the backlog and a milestone's page (`docs/design/ui.md` § The backlog page, § A
  milestone's page), shared by `ForgeWeb.BacklogLive` and `ForgeWeb.MilestoneLive` so that the two
  pages order, place, prioritise and release a ticket in the same way and say a refusal in the
  same place.

  Every one is `Forge.Operator`'s, as the signed-in member: the page decides nothing, so a crafted
  event naming another project's milestone or ticket is refused there, as `:not_found`. A refusal is
  said where the person acted — the page's head, a milestone's card or the ticket's own row — and
  leaves what they saw as it was.

  The page hands in its socket (assigns `project`, `overview`, `menu` and `refusal`) and the function that
  reloads it; the answer is `{:noreply, socket}`, `{:reply, map, socket}` for a drag, or `:unknown`.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Operator
  alias Forge.Tickets.Ticket
  alias ForgeWeb.BacklogViews
  alias ForgeWeb.Operator.{Actions, Drafts}

  @row_events ~w(set-priority add-dependency remove-dependency)

  @type reload :: (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())

  @doc """
  `overview` with what waits on a person for each of its tickets, in the queue's words: `waiting`
  (ticket id → what is an item in `user`'s queue, snoozed or not) and `held_waiting` (what waits on
  a ticket on hold, which is no item). A page that draws a row draws from these.
  """
  @spec with_waiting(map(), Forge.Accounts.User.t(), Forge.Projects.Project.t()) :: map()
  def with_waiting(overview, user, project) do
    read = Forge.Queue.read(user)

    waiting =
      (read.items ++ Enum.map(read.snoozed, &Map.delete(&1, :snooze)))
      |> Enum.filter(
        &(&1.project.id == project.id and &1.ticket != nil and Forge.Queue.waiting?(&1))
      )
      |> Enum.group_by(& &1.ticket.id)

    held =
      for ticket <- Enum.flat_map(overview.milestones, & &1.open) ++ overview.unplaced,
          Ticket.held?(ticket),
          do: ticket.id

    # Whole rows, where the overview's carry only what a row draws: what a ticket waits on is read
    # off its pinned workflow too.
    held = Forge.Queue.held_items(Forge.Repo.all(from t in Ticket, where: t.id in ^held))

    Map.merge(overview, %{waiting: words(waiting), held_waiting: words(held)})
  end

  defp words(by_ticket),
    do: Map.new(by_ticket, fn {id, items} -> {id, ForgeWeb.QueueItems.waits(items)} end)

  @doc "Handles one event; `:unknown` when it is not one of the backlog's."
  @spec handle(String.t(), map(), Phoenix.LiveView.Socket.t(), reload()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
          | {:reply, map(), Phoenix.LiveView.Socket.t()}
          | :unknown
  def handle(event, params, socket, reload), do: dispatch(event, params, socket, reload)

  @doc """
  What the two pages do with a message: their project's own topic (a milestone's writes) and the
  queue's `{:queue_changed, project_id}` of that project — every change of one of its tickets, which
  the frame hands on to a page that asked (`ForgeWeb.Frame.hear_queue/2`) — read the page again, and
  anything else is nothing. Never the tickets' topic, which is every project's.
  """
  @spec info(term(), Phoenix.LiveView.Socket.t(), reload()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def info({message, id}, %{assigns: %{project: %{id: id}}} = socket, reload)
      when message in [:project_changed, :queue_changed],
      do: {:noreply, reload.(socket)}

  def info(_message, socket, _reload), do: {:noreply, socket}

  # Split from `handle/4` so that `authorization_inventory_test.exs` can see each event: it scans
  # source for `def handle_event`, `defp act` and `defp dispatch` heads under `live/`.
  defp dispatch("milestones:create", %{"name" => name}, socket, reload) when is_binary(name) do
    case Operator.create_milestone(socket.assigns.project, user(socket), %{name: name}) do
      {:ok, _milestone} -> {:noreply, socket |> Drafts.forget("milestone-create") |> reload.()}
      {:error, reason} -> {:noreply, refuse(socket, "milestones", reason)}
    end
  end

  defp dispatch("milestones:update", %{"milestone" => id} = params, socket, reload)
       when is_binary(id) do
    attrs = %{name: params["name"], description: params["description"]}

    case Operator.update_milestone(socket.assigns.project, user(socket), id, attrs) do
      {:ok, _milestone} -> {:noreply, socket |> Drafts.forget("ms-edit-" <> id) |> reload.()}
      {:error, reason} -> {:noreply, refuse(socket, {:milestone, id}, reason)}
    end
  end

  # An empty id unmarks whichever is current.
  defp dispatch("milestones:current", %{"id" => id}, socket, reload) when is_binary(id) do
    target = blank_to_nil(id)

    socket.assigns.project
    |> Operator.set_current_milestone(user(socket), target)
    |> result(socket, {:milestone, target}, reload)
  end

  defp dispatch("milestones:close", %{"id" => id}, socket, reload) when is_binary(id) do
    socket.assigns.project
    |> Operator.close_milestone(user(socket), id)
    |> result(socket, {:milestone, id}, reload)
  end

  defp dispatch("milestones:reopen", %{"id" => id}, socket, reload) when is_binary(id) do
    socket.assigns.project
    |> Operator.reopen_milestone(user(socket), id)
    |> result(socket, "milestones", reload)
  end

  defp dispatch("milestones:move", %{"id" => id, "to" => to}, socket, reload)
       when is_binary(id) and to in ~w(up down top bottom) do
    {_outcome, socket} = move_milestone(socket, id, String.to_existing_atom(to), reload)
    {:noreply, socket}
  end

  # A milestone dragged: the card and the card it now sits before, nothing meaning the bottom.
  # The reply says whether the browser keeps the order it drew under the finger.
  defp dispatch("milestones:drag_milestone", %{"milestone" => id} = params, socket, reload)
       when is_binary(id) do
    socket |> move_milestone(id, drop_target(params), reload) |> drag_reply()
  end

  # A ticket's place in its order, by the buttons: relative to the order under the lock.
  defp dispatch("milestones:ticket_move", %{"ticket" => id, "to" => to}, socket, reload)
       when is_binary(id) and to in ~w(top up down bottom) do
    {_outcome, socket} = move_ticket(socket, id, String.to_existing_atom(to), reload)
    {:noreply, socket}
  end

  # A drag, which ends in one event: the row and the row it now sits before, nothing meaning the
  # bottom. The same operation as the buttons.
  defp dispatch("milestones:drag", %{"ticket" => id} = params, socket, reload)
       when is_binary(id) do
    socket |> move_ticket(id, drop_target(params), reload) |> drag_reply()
  end

  # The select on a row: into a milestone, or into none.
  defp dispatch("milestones:place", %{"ticket" => id, "milestone" => milestone}, socket, reload)
       when is_binary(id) and is_binary(milestone) do
    with_ticket(
      socket,
      id,
      reload,
      &Operator.set_milestone(&1, user(socket), blank_to_nil(milestone))
    )
  end

  # Release from the row: what releasing from the ticket does, refused the same way, and said on
  # the row.
  defp dispatch("milestones:release", %{"ticket" => id}, socket, reload) when is_binary(id),
    do: with_ticket(socket, id, reload, &Operator.release(&1, user(socket)))

  defp dispatch("milestones:" <> _other, _params, socket, _reload), do: {:noreply, socket}

  # Priority and dependencies are the ticket's own acts, the ones its details have; a refusal is
  # said on the row they were pressed on.
  defp dispatch(event, params, socket, reload) when event in @row_events do
    case Actions.handle(event, params, socket) do
      {:handled, socket} -> {:noreply, row_refusal(socket, params) |> reload.()}
      {:state, socket} -> {:noreply, socket}
      :unknown -> :unknown
    end
  end

  # A row's ⋯ menu, opened or folded: the page's own state, which writes nothing.
  defp dispatch("backlog:menu", %{"ticket" => id}, socket, _reload) when is_binary(id) do
    open = if socket.assigns.menu == id, do: nil, else: id
    {:noreply, Phoenix.Component.assign(socket, :menu, open)}
  end

  defp dispatch("draft:change", params, socket, _reload) do
    case Drafts.handle("draft:change", params, socket) do
      {:state, socket} -> {:noreply, socket}
      :unknown -> {:noreply, socket}
    end
  end

  defp dispatch(_event, _params, _socket, _reload), do: :unknown

  defp row_refusal(%{assigns: %{refusal: %{text: text}}} = socket, %{"ticket" => id}),
    do: Actions.refuse(socket, {:row, id}, text)

  defp row_refusal(socket, _params), do: socket

  defp with_ticket(socket, id, reload, act) do
    case ticket_of(socket, id) do
      {:ok, ticket} -> result(act.(ticket), socket, {:row, id}, reload)
      {:error, reason} -> result({:error, reason}, socket, {:row, id}, reload)
    end
  end

  defp user(socket), do: socket.assigns.current_scope.user

  defp refuse(socket, at, reason),
    do: Actions.refuse(socket, at, "Failed: " <> Actions.describe(reason))

  defp result({:ok, _value}, socket, _at, reload), do: {:noreply, reload.(socket)}

  defp result({:error, reason}, socket, at, reload),
    do: {:noreply, socket |> refuse(at, reason) |> reload.()}

  defp drop_target(params) do
    case params["before"] do
      before when is_binary(before) -> {:before, before}
      _bottom -> :bottom
    end
  end

  # `{:moved | :refused, socket}`: the buttons draw what the server says either way, and a drag
  # also needs to know whether the order it drew under the finger stands. A move that changed
  # nothing is `:refused` here for that reason — the order the browser drew is not the stored one.
  # It is read off the orders themselves, before and after: `Operator.move_ticket/3` answers the
  # ticket either way, and a ticket's own `position` is no sign, since positions are not dense
  # (a merged ticket's place is kept) and a real move can rewrite one to the value it had.
  defp move_ticket(socket, id, to, reload) do
    before = placed(socket)

    with {:ok, ticket} <- ticket_of(socket, id),
         {:ok, _moved} <- Operator.move_ticket(ticket, user(socket), to) do
      outcome = if placed(socket) == before, do: :refused, else: :moved
      {outcome, reload.(socket)}
    else
      {:error, reason} -> {:refused, socket |> refuse({:row, id}, reason) |> reload.()}
    end
  end

  # Every list of open tickets in the order it is stored in: each priority group of the tickets in
  # no milestone, then of each open milestone.
  defp placed(socket) do
    overview = Forge.Milestones.overview(socket.assigns.project.id)

    [overview.unplaced_groups | Enum.map(overview.milestones, & &1.groups)]
    |> Enum.map(fn groups -> Enum.map(groups, fn g -> Enum.map(g.tickets, & &1.id) end) end)
  end

  # The order a milestone is moved in is the one the view draws: the current one is pinned first
  # and is not moved by anything (`ForgeWeb.BacklogViews.target/3`), so a move is worked out
  # against the others and the stored order is only what they share.
  defp move_milestone(socket, id, to, reload) do
    case BacklogViews.target(socket.assigns.overview, id, to) do
      :same ->
        {:refused, socket}

      {:ok, target} ->
        case Operator.move_milestone(socket.assigns.project, user(socket), id, target) do
          {:ok, _moved} -> {:moved, reload.(socket)}
          {:error, reason} -> {:refused, socket |> refuse({:milestone, id}, reason) |> reload.()}
        end
    end
  end

  # The reply a drag waits for: `restore` puts the order the browser drew back, where the server
  # kept the old one — a refusal, or a move that changes nothing.
  defp drag_reply({outcome, socket}), do: {:reply, %{restore: outcome == :refused}, socket}

  # The ticket a row event names, **in this project**: an id off the wire that is another project's,
  # or not an id at all, is a ticket that does not exist here.
  defp ticket_of(socket, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Ticket{project_id: project_id} = ticket <- Forge.Repo.get(Ticket, uuid),
         true <- project_id == socket.assigns.project.id do
      {:ok, ticket}
    else
      _other -> {:error, :not_found}
    end
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value
end
