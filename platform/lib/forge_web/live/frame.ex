defmodule ForgeWeb.Frame do
  @moduledoc """
  What the frame draws on every signed-in page, and keeping it current (`docs/design/ui.md`
  § The frame): the queue button's count, the usage lines, and which of the frame's drop panels is
  open — the title menu, the object's details, the usage panel.

  Mounted by every signed-in `live_session` after `ForgeWeb.UserAuth`, so a page renders
  `Layouts.app` with `frame={@frame}` and `capacity={@capacity}` and reads nothing itself.

  **The count is kept current from one topic.** `Forge.Events` broadcasts `{:queue_changed,
  project_id}` on `"queue"` whenever a ticket changes or a conversation changes in a way that can
  move a queue — not for each block of a streaming reply (`Forge.Events.notify_chat/2`). Every
  open page on the node hears every one, so the handler matches the project against the viewer's
  own **before it reads anything** (`CLAUDE.md` § Rules), and then recounts at most once a
  second: the first change is counted at once, and any more within the second are one recount at
  its end. The set
  of the viewer's projects, and a node admin's waiting accounts — which no ticket event announces
  — are read again on the minute tick that redraws the usage lines.

  **A person's snooze, or bringing one back, on another device** is announced on their own topic
  (`Forge.Queue.Snoozes.subscribe/1`), which only they hear, so there is nothing to filter: it is
  counted at once, and a page that draws what is snoozed and asked to (`hear_snoozes/1`) is handed
  the message too. Every other page is not: it has no clause for it, and a message it does not
  match would stop it.

  **The title menu's figures are read when it opens**, not on mount: they cost a read only for the
  person who asked to see them (`docs/design/ui.md` § The title menu).

  Its events are `frame:*`, handled here for every page by a hook; they change nothing on the
  server but which panel this page draws.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Forge.{Conversations, Events, Projects, Queue, Workers}
  alias Forge.Queue.Snoozes
  alias ForgeWeb.Capacity

  @refresh :timer.minutes(1)
  @recount :timer.seconds(1)

  def on_mount(:signed_in, _params, _session, socket) do
    if connected?(socket) do
      Events.subscribe_queue()
      Snoozes.subscribe(socket.assigns.current_scope.user)
      Process.send_after(self(), :capacity_tick, @refresh)
    end

    user = socket.assigns.current_scope.user

    {:cont,
     socket
     |> Capacity.own()
     |> assign(:frame, %{
       count: Queue.count(user),
       projects: projects(user),
       open: nil,
       menu: nil,
       throttled: false,
       dirty: false,
       # The second the throttle keeps; `{:frame_interval, ms}` changes it, for a test that sends
       # `:frame_recount` itself and must not have the page's own timer send it too.
       interval: @recount,
       follow: nil,
       hears: false,
       queue_of: nil
     })
     |> attach_hook(:frame, :handle_info, &info/2)
     |> attach_hook(:frame, :handle_event, &event/3)}
  end

  defp projects(user), do: user |> Projects.list() |> MapSet.new(& &1.id)

  # Before any read: a change in a project the viewer is not in is dropped here, on the message
  # alone. The membership set is the one the tick last read. A page that draws one project's
  # tickets is handed that project's afterwards (`hear_queue/2`).
  defp info({:queue_changed, project_id}, socket) do
    if MapSet.member?(socket.assigns.frame.projects, project_id),
      do: {pass_on(socket.assigns.frame, project_id), changed(socket)},
      else: {:halt, socket}
  end

  # Their own, so no project to check. Counted at once and not throttled: it is one person acting.
  # A page that drew something of what is snoozed is handed it after (`{:cont, …}`) and reads what
  # it draws itself; every other page has no clause for it, so it stops here.
  defp info({:snoozes_changed, _user_id}, socket) do
    socket = recount(socket)
    if socket.assigns.frame.hears, do: {:cont, socket}, else: {:halt, socket}
  end

  defp info(:frame_recount, socket) do
    frame = socket.assigns.frame

    if frame.dirty do
      Process.send_after(self(), :frame_recount, frame.interval)
      {:halt, socket |> put(dirty: false) |> recount()}
    else
      {:halt, put(socket, throttled: false)}
    end
  end

  defp info({:frame_interval, ms}, socket) when is_integer(ms) and ms > 0,
    do: {:halt, put(socket, interval: ms)}

  defp info(:capacity_tick, socket) do
    Process.send_after(self(), :capacity_tick, @refresh)
    user = socket.assigns.current_scope.user

    {:halt,
     socket
     |> Capacity.redraw()
     |> put(projects: projects(user))
     |> recount()}
  end

  defp info(_message, socket), do: {:cont, socket}

  defp pass_on(%{queue_of: project_id}, project_id), do: :cont
  defp pass_on(_frame, _project_id), do: :halt

  # Leading edge: the first change in a second is counted at once, the rest of that second are one
  # recount at its end.
  defp changed(%{assigns: %{frame: %{throttled: true}}} = socket), do: put(socket, dirty: true)

  defp changed(socket) do
    Process.send_after(self(), :frame_recount, socket.assigns.frame.interval)
    socket |> put(throttled: true) |> recount()
  end

  @doc """
  Has `reload` run over the page's socket each time the frame recounts the queue — on a change in
  one of the viewer's projects, and on the minute tick that reads a node admin's waiting accounts
  again — so that a page drawing the queue's count itself reads it again on the same signals as
  the queue button, and the two never disagree (`docs/design/ui.md` § What the queue counts). The
  frame's hook halts those messages, so the page would not otherwise hear them.

  **The button's count is then the page's** — `count` over the reloaded socket — rather than a
  second read of the queue: the page has just read it to draw it.
  """
  @spec follow(
          Phoenix.LiveView.Socket.t(),
          (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t()),
          (Phoenix.LiveView.Socket.t() -> non_neg_integer())
        ) :: Phoenix.LiveView.Socket.t()
  def follow(socket, reload, count) when is_function(reload, 1) and is_function(count, 1),
    do: put(socket, follow: {reload, count})

  @doc """
  Opens the frame's `panel` (`:details`, `:usage`) from the page, for a page that has just rejoined
  and must show what a form it holds was typed into (`docs/design/ui.md` § A reconnect is not a
  reload). The panel's own button is how a person folds it.
  """
  @spec show(Phoenix.LiveView.Socket.t(), :details | :usage) :: Phoenix.LiveView.Socket.t()
  def show(socket, panel) when panel in [:details, :usage],
    do: put(socket, open: panel, menu: nil)

  @doc """
  Asks to be handed `{:queue_changed, project_id}` for that one project, after the frame has counted
  it: every change of one of its tickets sends it, so a page that draws them reads again on it and
  on nothing from another project.
  """
  @spec hear_queue(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def hear_queue(socket, project_id), do: put(socket, queue_of: project_id)

  @doc """
  Asks to be handed `{:snoozes_changed, user_id}` after the frame has counted it, by a page that
  draws what the viewer snoozed and has a `handle_info/2` clause for it.
  """
  @spec hear_snoozes(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def hear_snoozes(socket), do: put(socket, hears: true)

  defp recount(%{assigns: %{frame: %{follow: nil}}} = socket),
    do: put(socket, count: count(socket))

  defp recount(%{assigns: %{frame: %{follow: {reload, count}}}} = socket) do
    socket = reload.(socket)
    put(socket, count: count.(socket))
  end

  defp count(socket), do: Queue.count(socket.assigns.current_scope.user)

  defp event("frame:" <> _ = event, params, socket), do: {:halt, dispatch(event, params, socket)}
  defp event(_event, _params, socket), do: {:cont, socket}

  # The menu's figures are read here and only here, when somebody asked to see them.
  defp dispatch("frame:menu", _params, socket) do
    if socket.assigns.frame.open == :menu,
      do: put(socket, open: nil, menu: nil),
      else: put(socket, open: :menu, menu: menu(socket.assigns.current_scope.user))
  end

  defp dispatch("frame:details", _params, socket), do: toggle(socket, :details)
  defp dispatch("frame:usage", _params, socket), do: toggle(socket, :usage)
  defp dispatch("frame:close", _params, socket), do: put(socket, open: nil, menu: nil)

  defp dispatch(_unknown, _params, socket), do: socket

  defp toggle(socket, panel) do
    open = if socket.assigns.frame.open == panel, do: nil, else: panel
    put(socket, open: open, menu: nil)
  end

  defp put(socket, changes),
    do: assign(socket, :frame, Map.merge(socket.assigns.frame, Map.new(changes)))

  # Each destination's state, scoped as the page it leads to is: the viewer's projects, the
  # viewer's conversations, the viewer's machines.
  defp menu(user) do
    projects = Projects.list(user)

    waiting =
      user
      |> Queue.items()
      |> Enum.filter(&Queue.waiting?/1)
      |> Enum.uniq_by(& &1.project.id)
      |> length()

    # A destroyed machine is neither, and counted by neither.
    machines = Workers.list(user)

    %{
      projects: length(projects),
      waiting: waiting,
      chats: Conversations.counts(user),
      busy: Enum.count(machines, &(&1.status == :busy)),
      idle: Enum.count(machines, &(&1.status in [:ready, :idle])),
      accounts: if(user.node_admin, do: Queue.waiting_accounts(user))
    }
  end
end
