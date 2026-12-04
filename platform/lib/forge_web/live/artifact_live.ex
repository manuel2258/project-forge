defmodule ForgeWeb.ArtifactLive do
  @moduledoc """
  One artifact version read in forge's frame (`docs/design/ui.md` § Reading an artifact):
  `…/artifacts/:name/:version/read`, under a ticket or a conversation. It is where a link to a
  document in prose goes — a reference in a document, a presentation or a reply — since a link in
  a sentence cannot open in place the way a row does (`ForgeWeb.Peek`). The version is drawn as
  Docs draws it (`ForgeWeb.ArtifactRead`), under its name and version, with **Raw**, its bytes at
  its address, as a button; the way back is the ticket or the conversation.

  Guarded as the page it is under is: a member of its project, and a miss for anyone else. The
  name is looked for in the one scope the address names.
  """

  use ForgeWeb, :live_view

  alias Forge.{Artifacts, Conversations, Tickets}
  alias ForgeWeb.{ArtifactRead, FileType}

  @impl true
  def mount(%{"project" => name, "number" => number} = params, _session, socket) do
    {ticket, project} = Tickets.fetch!(name, number)
    ForgeWeb.Access.project_scope!(socket.assigns.current_scope, project)

    socket
    |> assign(
      back: {"#{project.name}##{ticket.number}", ~p"/tickets/#{project.name}/#{ticket.number}"},
      title: ticket.title
    )
    |> open(project, ArtifactRead.ticket(project.name, ticket), params)
  end

  def mount(%{"id" => id} = params, _session, socket) do
    chat = Conversations.get!(id)
    %{project: project} = Conversations.context(chat)
    ForgeWeb.Access.project_scope!(socket.assigns.current_scope, project)

    socket
    |> assign(back: {"chat", ~p"/chats/#{chat.id}"}, title: "Chat · #{project.name}")
    |> open(project, ArtifactRead.chat(project, chat.id), params)
  end

  defp open(socket, project, where, %{"name" => name, "version" => version}) do
    number =
      case Integer.parse(version) do
        {n, ""} when n > 0 -> n
        _other -> raise Ecto.NoResultsError, queryable: Artifacts.Version
      end

    read = ArtifactRead.read(where, name, number)
    if read == {:error, :not_found}, do: raise(Ecto.NoResultsError, queryable: Artifacts.Version)

    {:ok,
     socket
     |> assign(
       page_title: "#{name} v#{number}",
       name: name,
       version: number,
       read: read,
       raw: ArtifactRead.raw_href(where, name, number)
     )
     |> ForgeWeb.Capacity.project(project)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title={@title}
      subline={"#{@name} v#{@version}"}
      context={@back}
      back={@back}
      measure="48rem"
    >
      <article id="artifact-read" class="artifact-read">
        <header class="artifact-read-head">
          <FileType.file_icon artifact={%{name: @name, kind: kind(@read)}} />
          <span class="artifact-read-name">{@name}</span>
          <span class="artifact-read-version">v{@version}</span>
          <.link
            :if={@read != {:error, :withdrawn}}
            id="artifact-raw"
            href={@raw}
            class="ui-btn ui-btn--outline ui-btn--md"
          >
            Raw
          </.link>
        </header>
        <FileType.document_body :if={match?({:ok, _}, @read)} body={elem(@read, 1)} />
        <p :if={!match?({:ok, _}, @read)} class="peek-note">{why(@read)}</p>
      </article>
    </Layouts.app>
    """
  end

  # The tile's type is the name's; a document named without an extension is Markdown, as Docs
  # draws it, and anything not read here is a file.
  defp kind({:ok, _body}), do: :document
  defp kind(_other), do: :blob

  defp why({:error, :withdrawn}), do: "This file was withdrawn: its bytes are gone."
  defp why({:error, :not_text}), do: "This is not text: Raw is the file itself."
  defp why({:error, :changeset}), do: "A changeset is read in Changes."
  defp why({:error, _reason}), do: "This version could not be read just now. Raw may still be."
end
