defmodule ForgeWeb.ArtifactRead do
  @moduledoc """
  One artifact version as a person reads it, rather than as its bytes (`docs/design/ui.md`
  § Reading an artifact): what a tap on a text artifact expands in place (`ForgeWeb.Peek`) and what
  a link in prose opens (`ForgeWeb.ArtifactLive`). Both draw the same thing, so a version reads the
  same wherever it was reached, and the raw bytes are one button further, at the version's address.

  **Whether a version is read here is decided from its name and kind, never from its bytes**, as
  its tile is (`ForgeWeb.FileType`, § Artifact types): Markdown, text, a log and code are read;
  an image, an archive, an app, a changeset and a file of no known type are not, and their address
  is where they go. A text that is larger than a document may be is drawn as its head and its
  tail, with how much was left out said between them (`Forge.Artifacts.excerpt/3`), since a build
  log says what it was doing at the top and why it stopped at the bottom; its whole is the raw.
  """

  use ForgeWeb, :verified_routes

  alias Forge.{Artifacts, References}
  alias ForgeWeb.FileType

  @read [:markdown, :text, :log, :code]

  # Half of what a document may be, at each end: the two ends together are a document's size, which
  # is what the page already draws whole. The line saying how much was cut, and an invalid byte
  # drawn as U+FFFD (three bytes), make the result a little longer than that.
  @head div(ForgeCore.Document.max_bytes(), 2)
  @tail div(ForgeCore.Document.max_bytes(), 2)

  @typedoc "Where the version lives: a ticket's or a conversation's `Forge.References` scope."
  @type where :: References.scope()

  @typedoc """
  What `read/3` found: the version's body as `ForgeWeb.FileType.document_body/1` draws it, or why
  it is not drawn.
  """
  @type read ::
          {:ok, term()}
          | {:error, :not_found | :withdrawn | :not_text | :changeset | term()}

  @doc """
  Whether an artifact is read here (a tap expands it) rather than opened at its address, from its
  name and kind alone (`%{name, kind}`, as `ForgeWeb.FileType.of/1` takes).
  """
  @spec readable?(%{name: String.t(), kind: atom()}) :: boolean()
  def readable?(artifact), do: FileType.of(artifact) in @read

  @doc "The ticket's scope for `read/3`: `project` is its name."
  @spec ticket(String.t(), %{id: String.t(), number: pos_integer(), project_id: String.t()}) ::
          where()
  def ticket(project, ticket), do: References.ticket_scope(project, ticket)

  @doc "A conversation's own scope for `read/3`: `project` is the project, `chat_id` the chat."
  @spec chat(%{id: String.t(), name: String.t()}, String.t()) :: where()
  def chat(project, chat_id), do: References.chat_scope(project, chat_id)

  @doc """
  What to say where a version is not drawn: the one sentence both places say it with. **A file the
  archive packed or removed says so**, in `ForgeWeb.Archived`'s words, and not that it "could not be
  read just now" (`docs/design/storage.md` § Retention and archiving).
  """
  @spec why({:error, term()}) :: String.t()
  def why({:error, :withdrawn}), do: "This file was withdrawn: its bytes are gone."
  def why({:error, :not_found}), do: "This version is not here."
  def why({:error, :not_text}), do: "This is not text: Raw is the file itself."
  def why({:error, :changeset}), do: "A changeset is read in Changes."

  def why({:error, {state, %DateTime{}} = gone}) when state in [:packed, :removed],
    do: ForgeWeb.Archived.page_words(gone)

  def why({:error, _reason}), do: "This version could not be read just now. Raw may still be."

  @doc """
  Whether *Raw* is offered beside a version that was not drawn: not for a file whose bytes are gone
  (withdrawn, packed or removed), where it would lead to a refusal.
  """
  @spec raw?(read()) :: boolean()
  def raw?({:error, :withdrawn}), do: false
  def raw?({:error, {state, %DateTime{}}}) when state in [:packed, :removed], do: false
  def raw?(_read), do: true

  @doc "The version's address: its raw bytes (`ui.md` § Addressable artifact versions)."
  @spec raw_href(where(), String.t(), pos_integer()) :: String.t()
  def raw_href(%{ticket: {_id, number}, project: project}, name, version),
    do: ~p"/tickets/#{project}/#{number}/artifacts/#{name}/#{version}"

  def raw_href(%{chat: chat}, name, version) when is_binary(chat),
    do: ~p"/chats/#{chat}/artifacts/#{name}/#{version}"

  @doc "The version read in forge's frame (`ForgeWeb.ArtifactLive`)."
  @spec read_href(where(), String.t(), pos_integer()) :: String.t()
  def read_href(where, name, version), do: raw_href(where, name, version) <> "/read"

  @doc """
  The version `version` of `name` in `where`, read. Nothing is fetched for a version that is not
  read here, and a person's withdrawn file says so before its store is asked.
  """
  @spec read(where(), String.t(), pos_integer()) :: read()
  def read(where, name, version) do
    with %{} = artifact <- Artifacts.find(scope(where), name),
         %{} = found <-
           Enum.find(Artifacts.versions(scope(where), name), &(&1.version == version)) do
      cond do
        Artifacts.commit(found) -> {:error, :changeset}
        not readable?(artifact) -> {:error, :not_text}
        withdrawn?(name, found) -> {:error, :withdrawn}
        true -> body(where, name, found)
      end
    else
      _none -> {:error, :not_found}
    end
  end

  # A document's text is the row's own; a blob's is read from the store, at most its two ends.
  defp body(where, name, %{content: content} = version) when is_binary(content),
    do: {:ok, FileType.render_document(name, version, where)}

  defp body(where, name, version) do
    with {:ok, text} <- Artifacts.excerpt(version, @head, @tail),
         do: {:ok, FileType.render_document(name, %{version | content: text}, where)}
  end

  defp scope(%{ticket: {id, _number}}), do: id
  defp scope(%{chat: chat}) when is_binary(chat), do: {:job, chat}

  defp withdrawn?(name, version) do
    ForgeCore.Workflow.attachment?(name) and
      match?(%{withdrawn_at: %DateTime{}}, Forge.Attachments.for_version(version.id))
  end
end
