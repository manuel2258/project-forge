defmodule ForgeWeb.Snoozing do
  @moduledoc """
  The page's side of snoozing (`docs/design/ui.md` § Snoozing), shared by `ForgeWeb.QueueLive` and
  `ForgeWeb.TicketLive`: the open menu, what has been picked in it and not sent, and what a press
  of it asks of `Forge.Operator`.

  The menu is `socket.assigns.snooze_menu`: nil while folded, else `%{scope, picking, at, refusal}`
  with `scope` `{:item, ref}` — the queue's, one item — or `:ticket`, the ticket page's, every item
  of the ticket that waits on the viewer. **A press names its item by reference, and the operation
  resolves it against the viewer's own queue** (`Forge.Operator.snooze/4`): nothing here decides
  that an item exists or belongs to the person.

  A reconnect replays the open form's `phx-change` into a page that mounted with the menu folded
  (`docs/design/ui.md` § A reconnect is not a reload): `change/2` then opens it again with what was
  typed, which a reload — a fresh page, no form to replay — never does.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Forge.Operator
  alias Forge.Queue.Snoozes

  @doc "The folded menu: the page's initial assign."
  @spec init() :: nil
  def init, do: nil

  @doc "Opens the menu for `scope`, or folds it when it is already open for it."
  @spec toggle(Phoenix.LiveView.Socket.t(), {:item, String.t()} | :ticket) ::
          Phoenix.LiveView.Socket.t()
  def toggle(socket, scope) do
    case socket.assigns.snooze_menu do
      %{scope: ^scope} -> assign(socket, :snooze_menu, nil)
      _folded_or_other -> assign(socket, :snooze_menu, menu(scope))
    end
  end

  @doc "Folds the menu; nothing is changed by it."
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket), do: assign(socket, :snooze_menu, nil)

  @doc "Opens or closes *Pick a time…*'s field."
  @spec pick(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def pick(%{assigns: %{snooze_menu: %{} = menu}} = socket),
    do: assign(socket, :snooze_menu, %{menu | picking: not menu.picking, refusal: nil})

  def pick(socket), do: socket

  @doc """
  What the form holds now, kept by the page: the date and time typed, and whether *Pick a time…* is
  open. A menu that is folded — a page that has just rejoined — is opened again for the item or
  ticket the form names, with what it held.
  """
  @spec change(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def change(socket, params) do
    at = if is_binary(params["at"]), do: String.slice(params["at"], 0, 40), else: ""
    picking = params["picking"] == "true" or is_binary(params["at"])

    scope =
      case params do
        %{"item" => ref} when is_binary(ref) and ref != "" -> {:item, ref}
        _ticket -> :ticket
      end

    menu =
      case socket.assigns.snooze_menu do
        %{scope: ^scope} = open -> %{open | at: at, picking: picking, refusal: nil}
        _folded -> %{menu(scope) | at: at, picking: picking}
      end

    assign(socket, :snooze_menu, menu)
  end

  @doc """
  What pressing a row asks for. `{:skip, socket}` for *Skip for this pass*, which is the page's own
  and saves nothing; `{:snoozed, n, socket}` once saved, the menu folded; `{:refused, socket}` with
  the words in the menu and nothing saved. `ticket` is the ticket page's, nil on the queue.
  """
  @spec choose(Phoenix.LiveView.Socket.t(), map(), Forge.Tickets.Ticket.t() | nil) ::
          {:skip, Phoenix.LiveView.Socket.t()}
          | {:snoozed, pos_integer(), Phoenix.LiveView.Socket.t()}
          | {:refused, Phoenix.LiveView.Socket.t()}
  def choose(socket, %{"choice" => "skip"}, _ticket), do: {:skip, close(socket)}

  def choose(socket, params, ticket) do
    user = socket.assigns.current_scope.user
    choice = params["choice"]
    until = params["until"]

    result =
      case {params["item"], ticket} do
        {ref, _ticket} when is_binary(ref) and ref != "" ->
          Operator.snooze(user, ref, choice, until)

        {_none, %{} = ticket} ->
          Operator.snooze_ticket(user, ticket, choice, until)

        {_none, nil} ->
          {:error, :not_waiting}
      end

    case result do
      {:ok, n} -> {:snoozed, n, close(socket)}
      {:error, reason} -> {:refused, refuse(socket, reason)}
    end
  end

  @doc """
  What pressing one of a proposal's *all N proposals* rows asks for: `choice` for every item `refs`
  names, as `Forge.Operator.snooze_proposals/4` snoozes them. The answers are `choose/3`'s.
  """
  @spec choose_all(Phoenix.LiveView.Socket.t(), [String.t()], String.t(), String.t() | nil) ::
          {:snoozed, pos_integer(), Phoenix.LiveView.Socket.t()}
          | {:refused, Phoenix.LiveView.Socket.t()}
  def choose_all(socket, refs, choice, until) do
    case Operator.snooze_proposals(socket.assigns.current_scope.user, refs, choice, until) do
      {:ok, n} -> {:snoozed, n, close(socket)}
      {:error, reason} -> {:refused, refuse(socket, reason)}
    end
  end

  @doc "Brings back one item (`ref`), or every item of `ticket` when there is no `ref`."
  @spec bring_back(Phoenix.LiveView.Socket.t(), String.t() | nil, Forge.Tickets.Ticket.t() | nil) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:refused, Phoenix.LiveView.Socket.t(), String.t()}
  def bring_back(socket, ref, ticket) do
    user = socket.assigns.current_scope.user

    result =
      cond do
        is_binary(ref) and ref != "" -> Operator.bring_back(user, ref)
        ticket -> Operator.bring_back_ticket(user, ticket)
        true -> {:error, :not_snoozed}
      end

    case result do
      {:ok, _n} -> {:ok, socket}
      {:error, reason} -> {:refused, socket, Snoozes.explain(reason)}
    end
  end

  defp refuse(%{assigns: %{snooze_menu: %{} = menu}} = socket, reason),
    do: assign(socket, :snooze_menu, %{menu | refusal: Snoozes.explain(reason)})

  # A refusal with no menu open to say it in cannot happen from the page; a crafted event reaches
  # nothing it could draw, and nothing was saved.
  defp refuse(socket, _reason), do: socket

  defp menu(scope), do: %{scope: scope, picking: false, at: "", refusal: nil}
end
