defmodule ForgeWeb.ArchiveViews do
  @moduledoc """
  What a screen says of an archive (`docs/design/ui.md` § The details, `docs/design/storage.md`
  § Retention and archiving): the ticket's `storage` fact, the *Archived on* notice with its
  **Unpack…**, the dialog that button opens, and the words a packed or removed file's row carries.

  One place, so a ticket's details, a chat's page, a restore's confirmation and a Docs row say the
  same figures in the same words. Every figure comes from `Forge.Archiving.summary/1` and the
  `blob_bytes` counter the ticket keeps: **nothing here walks the store**.

  A subject is a ticket or a project chat, `:ticket` or `:chat` where a word differs (a chat has
  no API, so what an unpack makes readable is said without one).
  """
  use Phoenix.Component

  import ForgeWeb.CoreComponents, only: [button: 1]

  import ForgeWeb.UI.Feedback,
    only: [close_dialog: 1, close_dialog: 2, dialog: 1, notice: 1, open_dialog: 1]

  alias ForgeWeb.{Blob, Format}
  alias ForgeWeb.Operator.Actions
  alias Phoenix.LiveView.JS

  @typedoc "What `Forge.Archiving.summary/1` answers."
  @type summary :: map()

  # -- the figures -------------------------------------------------------------------------

  @doc """
  The details' `storage` fact: what the subject's blobs weigh (`670 MB`), `archived · 3.1 MB` once
  archived, `archived · unpacked until 27 Jan · 248 MB` while unpacked. **Nil while the counter has
  not been counted** (`blob_bytes` is nil): a figure that is not there is not drawn as zero.
  """
  @spec storage(non_neg_integer() | nil, summary() | nil) :: String.t() | nil
  def storage(nil, _summary), do: nil
  def storage(bytes, nil), do: Blob.size_label(bytes)
  def storage(bytes, %{state: :packed}), do: "archived · " <> Blob.size_label(bytes)

  def storage(bytes, %{state: :unpacked, unpacked_until: until}),
    do: "archived · unpacked until #{short(until)} · " <> Blob.size_label(bytes)

  @doc "A date the way the fact says one: `27 Jan`."
  @spec short(DateTime.t()) :: String.t()
  def short(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b")

  @doc "A date with its year, for the day something happened: `14 Dec 2026`."
  @spec long(DateTime.t()) :: String.t()
  def long(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %Y")

  @doc """
  What the archive did, in one sentence per kind and only the kinds it did: *12 files packed,
  670 MB → 3.1 MB*, *4 files removed, 210 MB*, *2 files kept, 18 MB*.
  """
  @spec did(summary()) :: [String.t()]
  def did(%{packed: packed, removed: removed, kept: kept, pack_bytes: pack_bytes}) do
    packed_words = "#{files(packed.count)} packed, #{size(packed.bytes)} → #{size(pack_bytes)}"
    removed_words = "#{files(removed.count)} removed, #{size(removed.bytes)}"
    kept_words = "#{files(kept.count)} kept, #{size(kept.bytes)}"

    counts = [packed.count, removed.count, kept.count]
    words = [packed_words, removed_words, kept_words]
    for {count, text} <- Enum.zip(counts, words), count > 0, do: text
  end

  defp size(bytes), do: Blob.size_label(bytes)

  defp files(1), do: "1 file"
  defp files(n), do: "#{n} files"

  @doc """
  What an unpack does, in the order the dialog says it (`docs/design/ui.md` § The details): how much goes
  back on the disk, who may read it until the date 7 days on, that it is removed again then and
  the pack stays, and that the removed files do not come back. **The restore's and the jump's
  confirmations say the same sentences** (`restore_sentence/2`), so what they unpack is told the
  same way wherever it is asked.
  """
  @spec unpack_facts(summary(), :ticket | :chat, DateTime.t()) :: [String.t()]
  def unpack_facts(summary, subject, now) do
    until = DateTime.add(now, Forge.Archiving.unpack_days() * 86_400)

    [
      back_on_disk(summary.packed),
      "It is readable by #{readers(subject)} until #{short(until)}.",
      "Then it is removed again and the pack stays.",
      not_back(summary.removed)
    ]
  end

  defp back_on_disk(%{count: 0}), do: "No file was packed, so nothing goes back on the disk."

  defp back_on_disk(%{bytes: bytes}),
    do: "Unpacking puts #{Blob.size_label(bytes)} back on the disk."

  defp readers(:ticket), do: "the ticket's pages, its jobs and the API"
  defp readers(:chat), do: "the conversation's pages and its jobs"

  defp not_back(%{count: 0}), do: "No file was removed when it was archived, so none is missing."
  defp not_back(%{count: 1}), do: "The 1 removed file does not come back."
  defp not_back(%{count: n}), do: "The #{n} removed files do not come back."

  @doc """
  What a confirmation says when it unpacks as a side effect — a cancelled ticket's *Restore*, the
  jump that reopens a done one — after its own `lead`: that the ticket was archived on a date and
  so this unpacks it first, then the facts of the dialog (`unpack_facts/3`), so what is unpacked is
  told the same way wherever it is asked.
  """
  @spec restore_sentence(String.t(), summary(), DateTime.t()) :: String.t()
  def restore_sentence(lead, summary, now), do: lead <> " " <> unpack_note(summary, now)

  @doc "`restore_sentence/3` without a lead: the part a way's detail appends."
  @spec unpack_note(summary(), DateTime.t()) :: String.t()
  def unpack_note(summary, now) do
    Enum.join(
      ["It was archived on #{long(summary.archived_at)}, so this unpacks it first."] ++
        unpack_facts(summary, :ticket, now),
      " "
    )
  end

  @doc "What the toast says once an unpack is done: `Unpacked 248 MB; readable until 21 Dec`."
  @spec unpacked(Forge.Archiving.unpacked()) :: String.t()
  def unpacked(%{bytes: bytes, until: until}),
    do: "Unpacked #{size(bytes)}; readable until #{short(until)}"

  @doc "Who unpacked it last in words, from the addresses the page read; nil when nobody is known."
  @spec by(summary() | nil, %{String.t() => String.t()}) :: String.t() | nil
  def by(%{unpacked_by: actor}, addresses) when is_map(actor), do: Format.author(actor, addresses)
  def by(_summary, _addresses), do: nil

  @doc "The ids of the people an archive's `unpacked_by` names, for `Forge.Accounts.addresses/1`."
  @spec user_ids(summary() | nil) :: [String.t()]
  def user_ids(%{unpacked_by: %{"kind" => "user", "id" => id}}) when is_binary(id), do: [id]
  def user_ids(_summary), do: []

  # -- the notice ----------------------------------------------------------------------------

  @doc """
  The *Archived on <date>* notice (`#ticket-archive` or `#chat-archive`): what was packed, removed
  and kept, and — while it is unpacked — *Archived on <date>, unpacked until <date>*, who did it
  and **Unpack again…**. The button is drawn only where `can_unpack` says the viewer may restore
  the ticket; **the server refuses anyone else whatever was drawn** (`Forge.Operator.unpack/2`).

  **Unpack…** opens the dialog and nothing else; the dialog's **Unpack** sends `event` with
  `values`, and a refusal is drawn under the button in the server's words (`refusal`, from
  `ForgeWeb.Operator.Actions`).
  """
  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :by, :string, default: nil, doc: "who unpacked it last, in words"
  attr :subject, :atom, default: :ticket, values: [:ticket, :chat]
  attr :can_unpack, :boolean, required: true
  attr :event, :string, default: "unpack", doc: "the LiveView event the dialog's Unpack sends"
  attr :values, :map, default: %{}, doc: "its values"
  attr :refusal, :map, default: nil, doc: "the page's `:refusal`"
  attr :now, :any, required: true

  def archive_notice(assigns) do
    assigns =
      assign(assigns,
        title: title(assigns.summary),
        did: did(assigns.summary),
        dialog: assigns.id <> "-dialog",
        again: assigns.summary.state == :unpacked
      )

    ~H"""
    <.notice id={@id} tone="neutral" title={@title}>
      <p :for={sentence <- @did} class="archive-did">{sentence}.</p>
      <p :if={@again} class="archive-unpacked">
        Unpacked {long(@summary.unpacked_at)}{if @by, do: " by " <> @by}. It is removed again on {long(
          @summary.unpacked_until
        )}, and the pack stays.
      </p>
      <div :if={@can_unpack} class="archive-act">
        <.button
          id={@id <> "-unpack"}
          type="button"
          variant="outline"
          size="md"
          aria-haspopup="dialog"
          phx-click={open_dialog(@dialog)}
        >
          {if @again, do: "Unpack again…", else: "Unpack…"}
        </.button>
      </div>
      <Actions.refused id={@id <> "-refusal"} refusal={@refusal} at={[@event]} />
      <.unpack_dialog
        :if={@can_unpack}
        id={@dialog}
        summary={@summary}
        subject={@subject}
        event={@event}
        values={@values}
        now={@now}
        again={@again}
      />
    </.notice>
    """
  end

  defp title(%{state: :packed, archived_at: at}), do: "Archived on #{long(at)}"

  defp title(%{state: :unpacked, archived_at: at, unpacked_until: until}),
    do: "Archived on #{long(at)}, unpacked until #{short(until)}"

  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :subject, :atom, required: true
  attr :event, :string, required: true
  attr :values, :map, required: true
  attr :now, :any, required: true
  attr :again, :boolean, required: true

  # **A centred box over the page, not the confirm's panel in place** (`ForgeWeb.UI.Feedback.dialog/1`):
  # four sentences a person has to read before pressing. Keep it packed closes it and does nothing.
  defp unpack_dialog(assigns) do
    assigns = assign(assigns, :facts, unpack_facts(assigns.summary, assigns.subject, assigns.now))

    ~H"""
    <.dialog id={@id} title={if @again, do: "Unpack again?", else: "Unpack this #{@subject}?"}>
      <p :for={fact <- @facts}>{fact}</p>
      <:actions>
        <.button
          id={@id <> "-keep"}
          type="button"
          variant="secondary"
          size="lg"
          phx-click={close_dialog(@id)}
        >
          Keep it packed
        </.button>
        <.button
          id={@id <> "-go"}
          type="button"
          variant="outline"
          size="lg"
          phx-click={@event |> JS.push(value: @values) |> close_dialog(@id)}
        >
          Unpack
        </.button>
      </:actions>
    </.dialog>
    """
  end

  # -- a file's row ----------------------------------------------------------------------------

  @doc """
  What a row says of a file the archive took: *packed · unpack the ticket to read it*, whose
  *unpack the ticket* opens the notice that has the button (`href`), or *removed when the ticket was
  archived on <date>*. Nothing for a file it left alone.
  """
  attr :archived, :map, required: true, doc: "`%{state, at, href, noun}` from `mark/3`"

  def row_words(%{archived: %{state: :packed}} = assigns) do
    ~H"""
    <span class="work-doc-archived">
      packed ·
      <.link patch={@archived.href} class="work-doc-unpack">unpack the {@archived.noun}</.link>
      to read it
    </span>
    """
  end

  def row_words(%{archived: %{state: :removed}} = assigns) do
    ~H"""
    <span class="work-doc-archived">
      removed when the {@archived.noun} was archived on {long(@archived.at)}
    </span>
    """
  end

  @doc """
  Marks each Docs row whose latest file the archive touched, **with one query for the whole list**:
  `row.latest.key` is the store key of what the row opens, nil for a document (which the archive
  never touches), and `href` is where the notice with the button is.
  """
  @spec mark([map()], String.t(), String.t()) :: [map()]
  def mark(rows, href, noun) do
    keys = for row <- rows, key = get_in(row, [:latest, :key]), do: key
    states = Forge.Archiving.states(keys)

    Enum.map(rows, fn row ->
      case states[get_in(row, [:latest, :key])] do
        {state, at} -> Map.put(row, :archived, %{state: state, at: at, href: href, noun: noun})
        nil -> row
      end
    end)
  end

  @doc """
  `mark/3` for one file: `%{state, at, href, noun}` when the archive took the version's bytes, else
  nil. One indexed lookup (`Forge.Archiving.states/1`, which is what is true *now*: an unpacked
  archive's packed files are back), for a page that draws a file or two — a job's log, a transcript —
  and not a list.
  """
  @spec archived(map(), String.t(), String.t()) :: map() | nil
  def archived(version, href, noun) do
    with key when is_binary(key) <- key_of(version),
         {state, at} <- Forge.Archiving.states([key])[key] do
      %{state: state, at: at, href: href, noun: noun}
    else
      _untouched -> nil
    end
  end

  @doc "The store key a version's bytes are under, or nil for a version that has none."
  @spec key_of(map()) :: String.t() | nil
  def key_of(%{blob_uri: "store:" <> _rest = uri}) do
    case Forge.Storage.key_from_uri(uri) do
      {:ok, key} -> key
      :error -> nil
    end
  end

  def key_of(_version), do: nil
end
