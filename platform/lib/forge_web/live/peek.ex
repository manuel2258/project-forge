defmodule ForgeWeb.Peek do
  @moduledoc """
  A text artifact, expanded where it is named (`docs/design/ui.md` § Reading an artifact): a tap
  on its row, chip or link opens its version underneath, rendered as Docs renders it
  (`ForgeWeb.ArtifactRead`), with **Raw** — the version's bytes at its address — as a button at
  the foot. A second tap, or *Close*, folds it. Anything that is not read here (an image, a
  package, a file of no known type) keeps its link to its address: `peek/1` decides, from the
  name and kind alone.

  A component with state of its own rather than a `<details>`: what is drawn is read when it is
  opened and not before, so a list of forty rows reads nothing until one is tapped, and the open
  body is the server's, which a patch of the page around it keeps (a body put in by a script was
  discarded by the next patch). The version is read once, on opening, and again only if the row
  now names another one: another name, another number or another ticket's or conversation's
  (`where`), since the same name and number under another scope is another text.
  """

  use ForgeWeb, :live_component

  alias ForgeWeb.{ArtifactRead, FileType}

  attr :id, :string, required: true, doc: "unique on the page: the component's id"
  attr :where, :map, required: true, doc: "`ForgeWeb.ArtifactRead.ticket/2` or `chat/2`"
  attr :name, :string, required: true
  attr :version, :integer, required: true
  attr :kind, :atom, required: true, doc: "the artifact's kind: with the name, whether it is read"
  attr :class, :any, default: nil, doc: "the row's or the link's own class"
  attr :rest, :global
  slot :inner_block, required: true

  @doc """
  The artifact's row, chip or link: one that expands the version in place when it is read here,
  or a link to its address when it is not.
  """
  def peek(assigns) do
    if ArtifactRead.readable?(%{name: assigns.name, kind: assigns.kind}) do
      ~H"""
      <.live_component
        module={__MODULE__}
        id={@id}
        where={@where}
        name={@name}
        version={@version}
        class={@class}
        rest={@rest}
      >
        {render_slot(@inner_block)}
      </.live_component>
      """
    else
      ~H"""
      <.link href={ArtifactRead.raw_href(@where, @name, @version)} class={@class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    end
  end

  @doc """
  An id for a peek of `name` (at `version`, when one list holds several versions of a name)
  under `prefix`.

  The name is kept readable, with what an id may not hold replaced by `-`; and when that changed
  it, a short hash of the name as it was is added, because `a.md` and `a-md` would otherwise be
  one id, and LiveView raises on two components with one. A name that needed no replacing is
  its own id. Rows that are listed (several versions or names of one list) take their id from here, so that
  two of them cannot share one; a peek that is alone on its page names itself.
  """
  @spec id(String.t(), String.t(), integer() | nil) :: String.t()
  def id(prefix, name, version \\ nil) do
    safe = String.replace(name, ~r/[^A-Za-z0-9_-]/, "-")

    tag =
      if safe == name, do: "", else: "-" <> (name |> :erlang.phash2() |> Integer.to_string(36))

    prefix <> "-" <> safe <> tag <> if(version, do: "-v#{version}", else: "")
  end

  @impl true
  def mount(socket), do: {:ok, assign(socket, open: false, read: nil, read_of: nil, rest: %{})}

  @impl true
  def update(assigns, socket) do
    socket =
      assign(
        socket,
        Map.take(assigns, [:id, :where, :name, :version, :class, :rest, :inner_block])
      )

    # An open body follows the row: a newer version named by it is read in its place.
    if socket.assigns.open and socket.assigns.read_of != shown(socket),
      do: {:ok, load(socket)},
      else: {:ok, socket}
  end

  @impl true
  def handle_event("toggle", _params, %{assigns: %{open: true}} = socket),
    do: {:noreply, assign(socket, open: false)}

  def handle_event("toggle", _params, socket) do
    socket = if socket.assigns.read_of == shown(socket), do: socket, else: load(socket)
    {:noreply, assign(socket, open: true)}
  end

  # What is drawn is the version of a name *in a scope*: the same name and number under another
  # ticket is another text, so the scope is part of what the row names.
  defp shown(socket),
    do: {socket.assigns.where, socket.assigns.name, socket.assigns.version}

  defp load(%{assigns: %{where: where, name: name, version: version}} = socket),
    do:
      assign(socket,
        read: ArtifactRead.read(where, name, version),
        read_of: {where, name, version}
      )

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, raw: ArtifactRead.raw_href(assigns.where, assigns.name, assigns.version))

    ~H"""
    <div id={@id} class="peek" data-open={to_string(@open)}>
      <button
        type="button"
        phx-click="toggle"
        phx-target={@myself}
        aria-expanded={to_string(@open)}
        aria-controls={"#{@id}-body"}
        class={["peek-head", @class]}
        {@rest}
      >
        {render_slot(@inner_block)}
      </button>
      <div :if={@open} id={"#{@id}-body"} class="peek-body">
        <FileType.document_body :if={match?({:ok, _}, @read)} body={elem(@read, 1)} />
        <p :if={!match?({:ok, _}, @read)} class="peek-note">{why(@read)}</p>
        <div class="peek-foot">
          <.link
            :if={@read != {:error, :withdrawn}}
            href={@raw}
            class="ui-btn ui-btn--outline ui-btn--md"
          >
            Raw
          </.link>
          <button
            type="button"
            phx-click="toggle"
            phx-target={@myself}
            class="ui-btn ui-btn--quiet ui-btn--md"
          >
            Close
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp why({:error, :withdrawn}), do: "This file was withdrawn: its bytes are gone."
  defp why({:error, :not_found}), do: "This version is not here."
  defp why({:error, :not_text}), do: "This is not text: Raw is the file itself."
  defp why({:error, :changeset}), do: "A changeset is read in Changes."
  defp why({:error, _reason}), do: "This version could not be read just now. Raw may still be."
end
