defmodule ForgeWeb.Transcript do
  @moduledoc """
  A conversation's transcript: each turn in the order it happened (`docs/design/ui.md` § Talk).

  Every text block is its own box, full width on both sides — the person's on `surface-2`, the
  agent's on `surface-1`, without a border, since nothing in it is tapped — and a micro label
  heads each speaker's run. What the agent did sits between its boxes as action lines
  (`ForgeWeb.Actions`): every line while the turn is open, and each run folded into one line once
  it has ended, with a failure kept visible beneath the fold.

  **A notice is the platform's own line**, standing where the turn it is about stands and wearing
  neither side's label: a turn whose work did not reach the branch
  (`docs/design/ui.md` § Talk).

  **A message keeps the line breaks it was written with.** The body is Markdown, which joins
  single newlines into one paragraph; the `msg` class restores them (`doc.css`). That is a rule of
  the transcript's styles and nothing else — a document is rendered as a document.
  """

  use Phoenix.Component

  import ForgeWeb.Actions, only: [run: 1]

  alias ForgeWeb.{Actions, Format, Markdown}

  attr :messages, :list, required: true
  attr :live, :boolean, required: true, doc: "whether the conversation is live"
  attr :now, :any, required: true, doc: "the moment ages are measured from"

  attr :refs, :map,
    default: %{},
    doc: "`resolve/3`'s answer: what each text's images and links mean, by `{index, position}`"

  attr :interrupt, :string,
    default: nil,
    doc:
      "the id of the queued message that carries *Interrupt to send now*: the oldest still queued, " <>
        "and only while a turn is in flight (`Forge.Conversations.oldest_queued/1`)"

  attr :banded, :boolean,
    default: false,
    doc: "whether the dock's plan band is drawn: the open turn's checklist is then the band's"

  attr :attached, :map,
    default: %{},
    doc:
      "what came with each person's message, by the message's id (`Forge.Attachments.entries_for_events/1`)"

  attr :attach_path, :any,
    default: nil,
    doc: "a file entry's address (`ForgeWeb.UI.Attach.names/1`)"

  attr :attach_where, :map,
    default: nil,
    doc:
      "the pool's scope, which a text file is read from in place (`ForgeWeb.UI.Attach.names/1`)"

  attr :transcripts, :list,
    default: [],
    doc: "`ForgeWeb.WorkScreen.transcript_links/3`: what the swept line links"

  attr :credentials, :map,
    default: %{},
    doc: "the viewer's own credentials' names by id: a swap's line names only one of these"

  def transcript(assigns) do
    assigns = assign(assigns, entries: entries(assigns.messages))

    ~H"""
    <li
      :for={{message, index, labelled?} <- @entries}
      class="flex flex-col gap-2"
      id={"said-#{index}"}
    >
      <div
        :if={labelled? and message.role not in [:notice, :swept, :continued]}
        class="flex items-baseline gap-2 font-mono text-[11px] tracking-[.14em] uppercase opacity-50"
      >
        <%= if message.role == :user do %>
          <span>you</span>
          <span :if={not message.delivered} class="opacity-80" data-queued>· queued</span>
        <% else %>
          <span>agent</span>
          <span :if={message[:turn]}>· turn {message.turn}</span>
        <% end %>
        <span>· {Format.ago(message.at, @now)}</span>
      </div>

      <div :if={message.role == :user} class="rounded-card bg-surface-2 px-4 py-3" data-said="you">
        <%!-- A message may be files alone: then its bubble holds only the *Attached* line. --%>
        <div :if={String.trim(message.text) != ""} class="doc msg text-sm/[1.6] break-words">
          {Markdown.to_html(message.text, Map.get(@refs, {index, :user}, %{}))}
        </div>
        <ForgeWeb.UI.Attach.names
          :if={@attach_path}
          files={Map.get(@attached, String.to_integer(message.id), [])}
          path={@attach_path}
          where={@attach_where}
          id={"msg-#{message.id}-attached"}
          class={String.trim(message.text) == "" && "ui-attached--alone"}
        />
        <%!-- One button, on the oldest queued message only, and only while a turn is in flight:
              it stops the agent's turn so this message is taken now. It acts on a message still
              queued and on nothing else (`Forge.Conversations.interrupt/2`). --%>
        <div :if={@interrupt == message.id} class="chat-interrupt-row">
          <button
            type="button"
            class="chat-interrupt"
            phx-click="interrupt"
            phx-value-id={message.id}
            data-interrupt
          >
            Interrupt to send now
          </button>
          <span class="chat-interrupt-note">Stops the agent's turn.</span>
        </div>
      </div>

      <.turn
        :if={message.role == :assistant}
        message={message}
        refs={@refs}
        index={index}
        folded={message.turn != nil or not @live}
        banded={@banded}
      />

      <%!-- Neither side's: the platform saying this turn's work is not on the branch, which
            otherwise only the machine's log says (`docs/design/conversations.md` § Commits).
            `chat-uncommitted` carries no styling — it is how a test names this line. --%>
      <p :if={message.role == :notice} class="chat-uncommitted text-sm/[1.55] text-warning">
        {message.text}
      </p>

      <%!-- Where a usage limit cut the turn off and the work went on, on the credential the pool
            gave next: named for the person whose it is, else "another credential" — a name is its
            owner's (`docs/design/credentials.md` § Swapping a credential in place). --%>
      <p :if={message.role == :continued} class="chat-continued text-sm/[1.55] text-warning">
        <span class="[overflow-wrap:anywhere]" title={continued_title(message, @credentials)}>
          {continued_words(message, @credentials)}
        </span>
      </p>

      <%!-- Where the sweep stands among what was kept, once it took the tool calls (`docs/design/storage.md`
            § Retention and archiving): neither side's words. --%>
      <ForgeWeb.WorkScreen.swept_line
        :if={message.role == :swept}
        event={message.event}
        transcripts={@transcripts}
      />
    </li>
    """
  end

  @doc """
  The words of a swap's line: `usage limit · continued on {name}` or `… on another credential`.
  The △ before them is drawn by the stylesheet for every warning-coloured word (`.text-warning`), so
  it is not in the text.
  """
  @spec continued_words(map(), %{String.t() => String.t()}) :: String.t()
  def continued_words(%{to: to}, credentials) do
    case Map.fetch(credentials, to) do
      {:ok, name} -> "usage limit · continued on #{truncate(name)}"
      :error -> "usage limit · continued on another credential"
    end
  end

  @doc """
  The whole of the credential's name for the line's `title`, when `continued_words/2` cut it short:
  the name is given in full where the line shortens it (criterion: a cut name is never lost). Nil
  when the line says all there is.
  """
  @spec continued_title(map(), %{String.t() => String.t()}) :: String.t() | nil
  def continued_title(%{to: to}, credentials) do
    case Map.fetch(credentials, to) do
      {:ok, name} -> if truncate(name) == name, do: nil, else: name
      :error -> nil
    end
  end

  # A name is the owner's own text: kept short so a line stays one line on a phone, the whole of
  # it in the credential fact and on the settings row.
  defp truncate(name) do
    if String.length(name) > 40, do: String.slice(name, 0, 39) <> "…", else: name
  end

  @doc """
  What the images and links in the messages mean, by `{index, position}` — `:user` for a person's
  message and the segment's position for an agent's — resolved together, in the number of queries
  one text would cost, against the moment each message stands in for (`docs/design/conversations.md`
  § References in messages): a person's message the versions recorded before it was sent, a reply
  whose turn is recorded up to and including that record, and a reply still streaming what exists
  now. Called by the page when the log changes, never by a template.
  """
  @spec resolve([map()], Forge.References.scope(), String.t()) :: map()
  def resolve(messages, scope, chat_id) do
    texts =
      for {message, index} <- Enum.with_index(messages), {position, text} <- texts(message) do
        {{index, position}, moment(message, chat_id), Markdown.references(Markdown.parse(text))}
      end

    Forge.References.resolve(scope, texts)
  end

  defp texts(%{role: :user, text: text}), do: [{:user, text}]

  defp texts(%{role: :assistant, items: items}),
    do: items |> segments() |> Enum.with_index() |> then(&for({{:text, t}, i} <- &1, do: {i, t}))

  defp texts(_notice), do: []

  defp moment(%{role: :user, id: id, at: at}, chat_id),
    do: %{at: at, job: chat_id, turn_seq: String.to_integer(id)}

  defp moment(%{recorded: %{at: at, seq: seq}}, chat_id),
    do: %{at: at, job: chat_id, turn_seq: seq}

  defp moment(_streaming, _chat_id), do: %{at: :now, job: nil, turn_seq: nil}

  # Each message with its place and whether it starts a speaker's run.
  #
  # **Every queued message is labelled**, not only the one that starts a run: *queued* is said of
  # each bubble that is, or the second of two never says it.
  defp entries(messages) do
    messages
    |> Enum.with_index()
    |> Enum.map_reduce(nil, fn {message, index}, previous ->
      {{message, index, message.role != previous or queued?(message)}, message.role}
    end)
    |> elem(0)
  end

  defp queued?(%{role: :user, delivered: false}), do: true
  defp queued?(_message), do: false

  attr :message, :map, required: true
  attr :index, :integer, required: true
  attr :folded, :boolean, required: true
  attr :refs, :map, required: true
  attr :banded, :boolean, default: false

  defp turn(assigns) do
    todos = assigns.message.items |> actions() |> latest_todo()

    assigns =
      assign(assigns,
        segments: segments(assigns.message.items),
        todo: todos,
        # While the turn is open and the dock draws its plan band, the band is the plan: the
        # checklist drawn here as well made the plan three times on one screen (UX pass, B16). A
        # `todo_at` no call has draws no checklist; an ended turn keeps its own.
        todo_at:
          if(assigns.banded and not assigns.folded,
            do: :in_band,
            else: first_todo_id(assigns.message.items)
          )
      )

    ~H"""
    <%= for {segment, position} <- Enum.with_index(@segments) do %>
      <div
        :if={match?({:text, _}, segment)}
        class="rounded-card bg-surface-1 px-4 py-3"
        data-said="agent"
      >
        <div class="doc msg text-sm/[1.6] break-words">
          {Markdown.to_html(asked(elem(segment, 1)), Map.get(@refs, {@index, position}, %{}))}
        </div>
      </div>
      <.run
        :if={match?({:actions, _}, segment)}
        id={"run-#{@index}-#{position}"}
        actions={elem(segment, 1)}
        folded={@folded}
        todo={@todo}
        todo_at={@todo_at}
      />
    <% end %>
    """
  end

  @doc """
  An agent's text with each ```question block it asked in drawn as what it asks — the question and
  its options, quoted — rather than as the block's YAML: the answer is the card in the dock, and
  the bubble only says what was asked. The blocks replaced are the ones `ForgeCore.Document`
  reads as questions, cut at the lines its own scan found them on
  (`ForgeCore.Document.question_spans/1`), so a fence the parser does not read as a question — one
  inside another code block — stays as written, and no question's words land on another block.
  Left as it stands when the questions do not parse.
  """
  @spec asked(String.t()) :: String.t()
  def asked(text) do
    # No fence without three backticks: most of what an agent says is not parsed at all. Dropping
    # the check is an equivalent mutant — the parser finds no question there either.
    with true <- String.contains?(text, "```"),
         {:ok, %{questions: [_ | _] = questions}} <-
           ForgeCore.Document.parse(text, blocking: :always) do
      at = Map.new(questions, &{&1.line, &1})
      spans = Map.new(ForgeCore.Document.question_spans(text))

      text
      |> String.replace_prefix("\uFEFF", "")
      |> String.split(~r/\r?\n/)
      |> Enum.with_index(1)
      |> Enum.reduce({[], 0}, &replace_line(&1, &2, at, spans))
      |> elem(0)
      |> Enum.reverse()
      |> Enum.join("\n")
    else
      _none -> text
    end
  end

  # A question's opening line becomes what it asks, and the rest of its span is dropped.
  defp replace_line({line, number}, {out, skip_to}, at, spans) do
    cond do
      number <= skip_to -> {out, skip_to}
      Map.has_key?(at, number) -> {[said(at[number]) | out], Map.fetch!(spans, number)}
      true -> {[line | out], skip_to}
    end
  end

  defp said(%{text: text, options: options}) do
    labels = Enum.map_join(options, " · ", & &1.label)
    if labels == "", do: "> **Asked:** #{text}", else: "> **Asked:** #{text}\n>\n> #{labels}"
  end

  # Text blocks one by one, and the calls between two of them as one run.
  defp segments(items) do
    items
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts ->
        for {:text, text} <- texts, String.trim(text) != "", do: {:text, text}

      actions ->
        [{:actions, Enum.map(actions, &elem(&1, 1))}]
    end)
  end

  defp actions(items), do: for({:action, action} <- items, do: action)

  # A turn's plan is drawn once, at its first `TodoWrite`, as its latest version: the plan
  # redrawn in place rather than repeated every time the agent ticks an item.
  defp latest_todo(actions) do
    case actions |> Enum.filter(&(Actions.kind(&1) == :todo)) |> List.last() do
      nil -> []
      action -> Actions.todos(action)
    end
  end

  defp first_todo_id(items) do
    Enum.find_value(items, fn
      {:action, %{name: "TodoWrite", id: id}} -> id
      _other -> nil
    end)
  end

  @doc """
  The agent's latest plan anywhere in the conversation, for the line above the now line: where
  it is in its own plan, visible without scrolling.
  """
  @spec plan([map()]) :: [map()]
  def plan(messages) do
    messages
    |> Enum.flat_map(fn
      %{role: :assistant, items: items} -> actions(items)
      _user -> []
    end)
    |> latest_todo()
  end
end
