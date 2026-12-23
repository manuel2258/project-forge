defmodule ForgeWeb.Operator.Decision do
  @moduledoc """
  **Every approve, accept and merge in the product**, and nowhere else — a ticket's approval of
  its changeset or a document, a chat step's Accept, a chat's merge. The approval and the Accept
  are drawn by the way forward's bar and sheet (`ForgeWeb.WayForward`, `docs/design/ui.md` § The
  way forward), which presses the `decision:decide` and `decision:accept` events here; a chat's
  merge is still the row and the panel it drops (`row/1`, § The way forward).

  A page builds the decision it has with `approval/3`, `step/3` or `merge/2` and hands every
  `decision:` event here. What the sheet or the panel
  holds — open or folded, the note, the outcome picked — is the page's, in the assigns `init/1`
  makes; the sheet's form carries all of it with its `way:change` (`ForgeWeb.WayForward.state/3`),
  so a rejoin gives it back (`docs/design/ui.md` § A reconnect is not a reload). A refusal is drawn inside the panel, never
  as a flash (§ Errors stay where you acted), and what succeeded is a toast.

  **A reject needs a note**, and that rule is `Forge.Engine.decide/4`'s: Reject is disabled here
  while the note is blank, and a press that arrives anyway is refused by the operation and said
  inside the panel.

  **What the panel holds belongs to the decision it was opened on.** A page assigns its decision
  with `put/2` on every load, and when the decision is no longer the same one — another person
  decided it, the ticket moved on and came back to a new version, a later visit of the step, new
  commits on the chat's branch — the panel folds and forgets its note and its pick. Without that, a
  new approval arrived already open, under a finger, holding a note written about the version
  before it.

  **A press names what it was pressed on.** Approve and Reject send the approval the panel drew
  (`shown`), and a press on one that is no longer what waits does nothing and says so where the
  person acted: in the panel of what waits now, or, when nothing does, where the page says it
  (`gone/1` on a chat's page; the bar's `#way-refusal`, or the queue's, where the item stood).
  """

  use ForgeWeb, :html

  alias Forge.{Artifacts, Engine, Merge, Operator, Steps, Tickets}
  alias ForgeCore.Workflow
  alias ForgeWeb.Components.StepAccept
  alias ForgeWeb.{Format, Toast, WorkScreen}
  alias ForgeWeb.Operator.Actions
  alias Phoenix.Component

  # -- the page's state ----------------------------------------------------------------------

  @doc "The assigns a page starts with: folded, no note, nothing picked, nothing refused."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> Component.assign(decision: nil, decision_key: nil)
    |> decided()
  end

  @doc """
  Assigns the page's decision, `approval/3`, `step/3`, `merge/2` or nil. When it is not the
  decision the panel was opened on, the panel is folded and its note, pick and refusal dropped.
  """
  @spec put(Phoenix.LiveView.Socket.t(), map() | nil) :: Phoenix.LiveView.Socket.t()
  def put(socket, decision) do
    key = key(decision)

    if key == socket.assigns.decision_key,
      do: Component.assign(socket, decision: decision),
      else: socket |> Component.assign(decision: decision, decision_key: key) |> decided()
  end

  # Which decision it is: an approval by the edge and the versions it pins, a step by its
  # conversation — each visit of a chat step is a conversation of its own — and a merge by the
  # commits it would merge.
  defp key(nil), do: nil
  defp key(%{kind: :approval, shown: shown}), do: {:approval, shown}
  defp key(%{kind: :step, step: step}), do: {:step, step.chat.id}
  defp key(%{kind: :merge, chat: chat, head: head}), do: {:merge, chat.id, head}

  # -- what the decision is ------------------------------------------------------------------

  @doc """
  The approval `ticket` waits on, or nil: the versions it pins, where it goes, and — when the
  approval merges — the commit message, the documents the change was built from, the questions
  answered and what it cost (`docs/design/decisions.md`). `diff` is the page's diff of the
  branch, for the row's size, or nil.
  """
  @spec approval(map(), map(), map() | nil) :: map() | nil
  def approval(_project, %{pending_transition: nil}, _diff), do: nil

  def approval(project, ticket, diff) do
    pending = ticket.pending_transition
    commit = commit(ticket)
    merges = commit != nil

    pins =
      for name <- Engine.awaiting_approval(ticket),
          version = Artifacts.latest(ticket.id, name),
          do: pin(project, ticket, name, version)

    %{
      kind: :approval,
      shown: shown(pending, Enum.map(pins, &{&1.name, &1.version})),
      project: project,
      ticket: ticket,
      # Where the pins and the documents are read from in place (`ForgeWeb.Peek`).
      where: ForgeWeb.ArtifactRead.ticket(project.name, ticket),
      from: pending["from"],
      to: pending["to"],
      pins: pins,
      # The ticket's pages, which are not pinned and are named beside what is: a link each
      # (`docs/design/ui.md` § The queue).
      pages: ForgeWeb.PageViews.links(%{project: project, ticket: ticket, chat: nil}),
      diff: size(diff),
      merges: merges,
      commit: commit,
      commit_message: commit && commit.version,
      legacy: merges and commit.legacy,
      built_from: if(merges, do: built_from(project, ticket), else: []),
      answered: if(merges, do: length(Artifacts.answered(ticket.id)), else: 0),
      # Why a rebase that ended `done` did not merge on its own, or nil: the engine's own reading
      # of the record (`Forge.Engine.rebase_decision_reason/1`), so the sentence and the refusal
      # cannot disagree (`workflow-grammar-v1.md` § Merging, *What follows the rebase*).
      rebase_reason: Engine.rebase_decision_reason(ticket),
      # Left out when nothing was spent: `spent 0 windows` is a figure about nothing.
      spent: Format.spent(ticket.usage)
    }
  end

  @doc """
  What a merge of `ticket` will say, read the one way every place that decides it draws it — the
  approval's panel and the queue's approval item (`docs/design/ui.md` § Changes): nil when its
  approval does not merge; else the `commit-message` version, or nil and `legacy` when the ticket
  was pinned before merges carried a written message. `commit/1` draws it.
  """
  @spec commit(map()) :: %{ticket: map(), version: map() | nil, legacy: boolean()} | nil
  def commit(ticket), do: if(Engine.approval_merges?(ticket), do: commit_of(ticket))

  @doc """
  `commit/1`'s map for a caller that already knows the decision merges — a ticket resting in a
  human state, whose way forward merges, has no pending approval for `approval_merges?/1` to read
  (`Forge.Engine.merge_decision?/2` asks that of the workflow).
  """
  @spec commit_of(map()) :: %{ticket: map(), version: map() | nil, legacy: boolean()}
  def commit_of(ticket) do
    version = Merge.commit_message(ticket)

    %{
      ticket: ticket,
      version: version,
      legacy: is_nil(version) and Merge.legacy_message?(ticket)
    }
  end

  @doc """
  What `commit/1` read, drawn: the message read-only through `WorkScreen.commit_message/1`, or for
  a legacy pin the sentence that says what the merge will write instead.
  """
  attr :commit, :map, required: true
  attr :id, :string, required: true

  def commit_block(%{commit: %{legacy: true}} = assigns) do
    ~H"""
    <section id={@id}>
      <h2 class="font-mono text-[11px] tracking-[.14em] uppercase text-ink-3">
        The commit it will make
      </h2>
      <p class="mt-2 text-sm/[1.55] text-ink-2">
        This ticket was pinned before merges carried a written message, so its merge says
        what earlier releases wrote.
      </p>
      <p class="mt-1 min-w-0 break-words font-mono text-[12.5px]/[1.55]">
        Merge {@commit.ticket.branch}: {@commit.ticket.title}
      </p>
    </section>
    """
  end

  def commit_block(assigns) do
    ~H"""
    <WorkScreen.commit_message version={@commit.version} id={@id} />
    """
  end

  # The approval as a press names it: its edge and the versions it pins. What the panel drew is
  # sent with Approve and Reject, and what waits when they arrive is read the same way.
  defp shown(pending, pins) do
    "#{pending["from"]}>#{pending["to"]}:" <>
      Enum.map_join(pins, ",", fn {name, version} -> "#{name}@#{version}" end)
  end

  # What waits now, as `shown` names it, with the versions that name was made from: one read,
  # so that the versions a press is checked against are the ones it then decides.
  defp waiting_now(%{pending_transition: nil}), do: nil

  defp waiting_now(ticket) do
    pins = pins_now(ticket)
    {shown(ticket.pending_transition, pins), Map.new(pins)}
  end

  defp pins_now(ticket) do
    for name <- Engine.awaiting_approval(ticket),
        version = Artifacts.latest(ticket.id, name),
        do: {name, version.version}
  end

  # A diff that could not be built has no size to draw.
  defp size(%{added: added, removed: removed}), do: %{added: added, removed: removed}
  defp size(_none), do: nil

  defp pin(project, ticket, name, version) do
    changeset? = name == Workflow.changeset_artifact()

    %{
      name: name,
      version: version.version,
      kind: Artifacts.find(ticket.id, name).kind,
      changeset: changeset?,
      at: version.inserted_at,
      href:
        if(not changeset?,
          do: ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/#{name}/#{version.version}"
        )
    }
  end

  # What the change was built from: every document on the ticket, at its latest version, but the
  # message the merge itself will carry, which is drawn whole below.
  defp built_from(project, ticket) do
    for artifact <- Artifacts.list(ticket.id),
        artifact.kind == :document,
        artifact.name != Workflow.commit_message_artifact(),
        version = Artifacts.latest(ticket.id, artifact.name),
        do: %{
          name: artifact.name,
          version: version.version,
          kind: artifact.kind,
          href:
            ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/#{artifact.name}/#{version.version}"
        }
  end

  @doc """
  A chat step's Accept, or nil while it has nothing to accept (`ui.md` § The Accept area).
  `questions` are the ones the conversation's last reply left open; `answer` is where *Answer
  first* goes — nil on the conversation's own page, where folding the panel shows the question
  card.
  """
  @spec step(map() | nil, list(), String.t() | nil) :: map() | nil
  def step(step, questions, answer \\ nil) do
    if StepAccept.row?(step),
      do: %{kind: :step, step: step, questions: questions, answer: answer}
  end

  @doc """
  A chat's merge, or nil when there is nothing on its branch to merge: what the branch holds, its
  commits, the message the merge would carry, and whether it merges cleanly
  (`Forge.Merge.check_chat/1`, asked as the page loads).
  """
  @spec merge(map(), map()) :: map() | nil
  def merge(%{merged: true}, _chat), do: nil
  def merge(%{diff: %{files: [_ | _]}} = page, chat), do: merge_of(page, chat)
  def merge(_page, _chat), do: nil

  defp merge_of(page, chat) do
    # Read again: the switch is a person's to turn while this page is open.
    into_ticket = into_ticket(page[:ticket] && Tickets.get!(page.ticket.id), chat)

    conflict =
      case Merge.check_chat(chat) do
        {:conflict, paths} -> paths
        _clean_or_unknown -> nil
      end

    %{
      kind: :merge,
      chat: chat,
      project: page.project,
      diff: page.diff,
      commits: length(page.commits),
      head: Enum.map(page.commits, & &1.sha),
      commit_message: page.commit_message,
      conflict: conflict,
      into_ticket: into_ticket
    }
  end

  # The second merge, into the chat's ticket's own branch, offered while the ticket's switch is on
  # (`docs/design/own-workflow.md` § A chat merges into the ticket): the ticket, why it is refused
  # now (`Forge.Conversations.ticket_merge_refusal/2`, the function the act asks too) and the
  # paths that clash. Nil for a chat of no ticket and for a ticket whose switch is off.
  defp into_ticket(%{workflow_edits: true} = ticket, chat) do
    refusal = Forge.Conversations.ticket_merge_refusal(chat, ticket)

    conflict =
      with nil <- refusal,
           {:conflict, paths} <- Merge.check_chat_into_ticket(chat, ticket) do
        paths
      else
        _clean_refused_or_unknown -> nil
      end

    %{ticket: ticket, refusal: refusal && elem(refusal, 1), conflict: conflict}
  end

  defp into_ticket(_ticket, _chat), do: nil

  # -- events --------------------------------------------------------------------------------

  @doc """
  Handles a `decision:` event and returns `{:noreply, socket}` for the page to return. `reload`
  is the page's own, called after a decision and after every refusal of one, so the page draws
  what is true now.
  """
  @spec handle_event(
          String.t(),
          map(),
          Phoenix.LiveView.Socket.t(),
          (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(event, params, socket, reload),
    do: {:noreply, dispatch(event, params, socket, reload)}

  defp dispatch("decision:open", _params, socket, _reload),
    do: Component.assign(socket, decision_open: true, decision_error: nil)

  defp dispatch("decision:close", _params, socket, _reload),
    do: Component.assign(socket, decision_open: false, decision_error: nil)

  # Approve or Reject. The ticket is read again rather than taken from the page, and what waits on
  # it now must be what the panel drew (`shown`): a press that arrives after someone else decided,
  # or after a newer version replaced what was read, decides nothing. Without the check, such a
  # press approved whatever was pending by then.
  @changed "What waits changed before your press arrived: it is now what is drawn here. " <>
             "Nothing was done."

  defp dispatch("decision:decide", params, socket, reload) do
    ticket = Tickets.get!(socket.assigns.ticket.id)
    pressed = params["shown"]

    case waiting_now(ticket) do
      # The versions the press was checked against go with it, from the same read, so the
      # operation decides those and only those: a version recorded after that read is refused
      # there, as stale. Passing nil instead is an equivalent mutant as far as a page test can
      # tell — it cannot record a version between the read and the decision — so the refusal is
      # tested on `Forge.Engine.decide/5` itself. Reading the pins a second time for `seen` is
      # the same kind of mutant, which no test can tell apart: what rules it out is that
      # `waiting_now/1` returns both from one read.
      {^pressed, seen} when pressed != nil ->
        decide(ticket, seen, params, socket, reload)

      nil ->
        socket
        |> reload.()
        |> refuse("Someone decided this before your press arrived. Nothing was done.")

      _other ->
        socket |> reload.() |> refuse(@changed)
    end
  end

  # No step on the page: the ticket left it before this press arrived, or the page is a plain
  # conversation's and the event was sent by hand. The page redraws; nothing is accepted.
  defp dispatch("decision:accept", _params, %{assigns: %{step: nil}} = socket, reload),
    do: socket |> decided() |> reload.()

  defp dispatch("decision:accept", params, socket, reload) do
    chat = socket.assigns.step.chat
    user = socket.assigns.current_scope.user
    # `|| decision_pick` is an equivalent mutant: the panel's form always carries `outcome`, as
    # a checked radio or the hidden input holding the pick (`ForgeWeb.Components.StepAccept`),
    # and a radio group with none checked leaves `decision_pick` nil too, since
    # `way:change` read it from the same form. Dropping it changes nothing a form sends.
    outcome = blank_to_nil(params["outcome"]) || socket.assigns.decision_pick

    case Operator.accept_step(chat, user, outcome, seen(params["seen"])) do
      {:ok, ticket} ->
        socket
        |> decided()
        |> Toast.put("Accepted step #{chat.state}", Toast.started(ticket))
        |> reload.()

      {:error, reason} ->
        socket |> reload.() |> refuse(Steps.refusal(reason))
    end
  end

  # The second route into the default branch (`Forge.Operator.merge_chat/2`): a person pressing
  # Merge on a diff they can see.
  defp dispatch("decision:merge", %{"into" => "ticket"}, socket, reload) do
    %{chat: chat, current_scope: %{user: user}} = socket.assigns

    case Operator.merge_chat_into_ticket(chat, user) do
      {:ok, _result} ->
        socket
        |> decided()
        |> Toast.put("Merged #{branch(chat)}", "into #{socket.assigns.ticket.branch}")
        |> reload.()

      {:error, {:conflict, paths}} ->
        socket
        |> reload.()
        |> refuse("It does not merge cleanly: #{Enum.join(paths, ", ")}.")

      {:error, {:refused, _code, words}} ->
        socket |> reload.() |> refuse("Could not merge: #{words}.")

      {:error, reason} ->
        socket |> reload.() |> refuse("Could not merge: #{Actions.describe(reason)}.")
    end
  end

  defp dispatch("decision:merge", _params, socket, reload) do
    %{chat: chat, project: project, current_scope: %{user: user}} = socket.assigns

    case Operator.merge_chat(chat, user) do
      {:ok, _result} ->
        socket
        |> decided()
        |> Toast.put("Merged #{branch(chat)}", "into #{project.default_branch}")
        |> reload.()

      {:conflict, paths} ->
        socket
        |> reload.()
        |> refuse("It does not merge cleanly: #{Enum.join(paths, ", ")}.")

      {:error, reason} ->
        socket |> reload.() |> refuse("Could not merge: #{Actions.describe(reason)}.")
    end
  end

  defp decide(ticket, seen, params, socket, reload) do
    decision = if params["decision"] == "rejected", do: :rejected, else: :approved
    user = socket.assigns.current_scope.user
    pinned = pinned_words(ticket)

    case Operator.decide(
           ticket,
           user,
           decision,
           params["note"],
           seen,
           ForgeWeb.Attaching.opts(params)
         ) do
      {:ok, moved} ->
        socket
        |> decided()
        |> ForgeWeb.Attaching.sent()
        |> Toast.put(decided_title(decision, pinned), decided_detail(decision, moved))
        |> reload.()

      {:error, {:stale, _names}} ->
        socket
        |> Component.assign(decision_note: to_text(params["note"]))
        |> reload.()
        |> refuse(@changed)

      {:error, reason} ->
        socket
        |> Component.assign(decision_note: to_text(params["note"]))
        |> reload.()
        |> refuse(Actions.describe(reason))
    end
  end

  @doc "The sheet folded, with no note, nothing picked, the other states folded and nothing refused."
  @spec reset(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset(socket), do: decided(socket)

  @doc """
  The sheet belongs to what it was opened on (`ForgeWeb.WayForward.key/1`): when `key` is not the
  one the page last drew, it folds and drops its note and its pick. The one fold of every page that
  draws a bar (a ticket's, a job's, the queue's).
  """
  # Never folding at all is close to an equivalent mutant on the job and queue pages: after a way is
  # taken the ticket's key has usually changed too, and an approval's sheet is folded by `put/2`'s
  # own key. No test claims otherwise, and none should be invented for it.
  @spec fold(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def fold(socket, key) do
    if key == Map.get(socket.assigns, :way_key),
      do: socket,
      else: socket |> Component.assign(way_key: key) |> reset()
  end

  @doc """
  After a way taken through one of the ticket's operations: the sheet folds when it was done, and
  stays, with what was typed in it, when it was refused, so that the refusal is drawn where it was
  acted (`docs/design/ui.md` § Errors stay where you acted).
  """
  # Never resetting is close to an equivalent mutant for the same reason as `fold/2`'s: a way that
  # was taken changes what waits, and the next load folds the sheet by its key.
  @spec settle(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def settle(%{assigns: %{refusal: nil}} = socket), do: reset(socket)
  def settle(socket), do: socket

  defp decided(socket) do
    Component.assign(socket,
      decision_open: false,
      decision_other: false,
      decision_note: "",
      decision_pick: nil,
      decision_error: nil
    )
  end

  # A refusal, drawn after the page has reloaded — a reload that finds another decision drops what
  # the panel held (`put/2`), and the refusal must outlive it. In the panel of what waits now, or,
  # when nothing does, in place of the row (`gone/1`).
  defp refuse(%{assigns: %{decision: nil}} = socket, words),
    do: Component.assign(socket, decision_open: false, decision_error: words)

  defp refuse(socket, words),
    do: Component.assign(socket, decision_open: true, decision_error: words)

  defp pinned_words(ticket) do
    for name <- Engine.awaiting_approval(ticket),
        version = Artifacts.latest(ticket.id, name),
        do: "#{name} v#{version.version}"
  end

  defp decided_title(:approved, [one]), do: "Approved #{one}"
  defp decided_title(:approved, pins), do: "Approved #{length(pins)} versions"
  defp decided_title(:rejected, [one]), do: "Rejected #{one}"
  defp decided_title(:rejected, pins), do: "Rejected #{length(pins)} versions"

  defp decided_detail(:approved, ticket), do: Toast.started(ticket)
  defp decided_detail(:rejected, _ticket), do: "the note goes to the next job"

  # `%{"refinement.md" => "3"}` off the wire; a document the page drew as not written sends "".
  defp seen(%{} = fields) do
    for {name, value} <- fields, {version, ""} <- [Integer.parse(to_string(value))], into: %{} do
      {name, version}
    end
  end

  defp seen(_none), do: %{}

  defp to_text(text) when is_binary(text), do: text
  defp to_text(_none), do: ""

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp branch(chat), do: "chat/" <> String.slice(chat.id, 0, 8)

  # -- drawing -------------------------------------------------------------------------------

  attr :decision, :map, required: true, doc: "`approval/3`, `step/3` or `merge/2`"
  attr :open, :boolean, default: false
  attr :note, :string, default: ""
  attr :pick, :string, default: nil
  attr :error, :string, default: nil

  attr :tab, :string,
    default: nil,
    doc:
      "the view the page is on: a conflicting merge's Resolve is not drawn on Changes, its target"

  @doc """
  The row, pinned under the top bar on every view of the object, and while `open` the panel it
  drops: what happens and where the ticket goes, what it pins or commits, any warning, then the
  secondary act and the primary.
  """
  def row(%{decision: %{kind: :merge} = decision} = assigns) do
    assigns = assign(assigns, :resolve, resolve?(decision))

    ~H"""
    <%!-- With no message written there is nothing to merge yet, and the row says so with no
          button to press: the merge would be refused (`conversations.md` § Commits). --%>
    <%!-- A conflict turns the button into Resolve, which goes straight to the two ways out on
          Changes (`15c`): a panel with a disabled Merge and a link to them was two taps more,
          named after an act that would be refused (UX pass, B7). --%>
    <%!-- On Changes itself it would lead where it stands, above the ways out it points at: there
          the row states the conflict and draws no button (UX re-check #11). --%>
    <.frame_row
      open={@open and not @resolve}
      kind="branch"
      action={merge_action(@resolve, @tab)}
      tone="neutral"
      disabled={is_nil(@decision.commit_message) and is_nil(@decision.into_ticket)}
      patch={if @resolve, do: ~p"/chats/#{@decision.chat.id}?tab=changes"}
    >
      <:title>
        {branch(@decision.chat)}
        <.diff_stat added={@decision.diff.added} removed={@decision.diff.removed} />
      </:title>
      <:meta>
        <%!-- With two targets the facts come first: the line is cut at a phone's width, and what is
              cut is then the count of commits, not where the merge goes. --%>
        <span :if={is_nil(@decision.into_ticket)}>{commits(@decision.commits)} ·</span>
        <span
          :for={{{id, tone, text}, at} <- Enum.with_index(merge_facts(@decision))}
          id={id}
          class={tone}
        >
          {if at > 0, do: "· "}{text}
        </span>
        <span :if={@decision.into_ticket}>· {commits(@decision.commits)}</span>
      </:meta>
      <.drop_panel
        id="decision-panel"
        title={"Merge #{branch(@decision.chat)} into #{@decision.project.default_branch}"}
        body="Commits what the branch holds to the default branch, under the message below. Nobody is waiting on this."
        on_close="decision:close"
      >
        <form id="decision-form" phx-submit="decision:merge">
          <div class="flex flex-col gap-3">
            <%!-- Read-only, above the control that merges (`conversations.md` § Commits). --%>
            <WorkScreen.commit_message
              version={@decision.commit_message}
              id="chat-commit-message"
            />

            <.refusal error={@error} />

            <%!-- While the ticket's switch is on, the same row offers the second merge, into the
                  ticket's own branch (`own-workflow.md` § A chat merges into the ticket): **Into
                  main** secondary, **Into ticket/N** the row's colour. Where the second is refused,
                  or the first has no message to carry, a line says why and that button is disabled;
                  the other still works. --%>
            <p
              :if={@decision.into_ticket && @decision.into_ticket.refusal}
              id="decision-into-ticket-refusal"
              class="text-[12.5px] text-ink-2"
            >
              Not into {@decision.into_ticket.ticket.branch}: {@decision.into_ticket.refusal}.
            </p>
            <p
              :if={@decision.into_ticket && @decision.into_ticket.conflict}
              id="decision-into-ticket-conflict"
              class="text-[12.5px] text-danger"
            >
              It does not merge cleanly into {@decision.into_ticket.ticket.branch}: {Enum.join(
                @decision.into_ticket.conflict,
                ", "
              )}.
            </p>
            <p
              :if={@decision.into_ticket && @decision.conflict}
              id="decision-main-conflict"
              class="text-[12.5px] text-danger"
            >
              It does not merge cleanly into {@decision.project.default_branch}: {Enum.join(
                @decision.conflict,
                ", "
              )}.
            </p>
            <p
              :if={@decision.into_ticket && is_nil(@decision.commit_message)}
              id="decision-main-refusal"
              class="text-[12.5px] text-ink-2"
            >
              Not into {@decision.project.default_branch}: no commit message is written.
            </p>

            <div class="ui-drop-actions">
              <.button type="button" variant="quiet" phx-click="decision:close">Cancel</.button>
              <.button
                :if={is_nil(@decision.into_ticket) and @decision.commit_message}
                type="submit"
                variant="neutral"
                fill
                phx-disable-with="Merging…"
              >
                Merge
              </.button>
              <.button
                :if={@decision.into_ticket}
                type="submit"
                name="into"
                value="main"
                variant="outline"
                disabled={is_nil(@decision.commit_message) or @decision.conflict != nil}
                phx-disable-with="Merging…"
              >
                Into {@decision.project.default_branch}
              </.button>
              <.button
                :if={@decision.into_ticket}
                type="submit"
                name="into"
                value="ticket"
                variant="neutral"
                disabled={
                  @decision.into_ticket.refusal != nil or @decision.into_ticket.conflict != nil
                }
                phx-disable-with="Merging…"
              >
                Into {@decision.into_ticket.ticket.branch}
              </.button>
            </div>
          </div>
        </form>
        <.fold />
      </.drop_panel>
    </.frame_row>
    """
  end

  # What the merge row's meta says of where the merge would go: the facts that hold, in order, as
  # `{id, tone, text}`. Without the second merge, only `main`; with it (`own-workflow.md` § A chat
  # merges into the ticket), also whether it merges cleanly into `ticket/<n>` — or which of the two
  # it does not, so the row says what the panel's two buttons will find.
  defp merge_facts(%{into_ticket: ticket} = decision) do
    main = decision.project.default_branch

    [
      if(is_nil(decision.commit_message) and is_nil(ticket),
        do: {"decision-unwritten", nil, "nothing to merge yet: no commit message is written"}
      ),
      if(decision.conflict,
        do:
          {"decision-conflict", "text-danger",
           "conflicts with #{main} in #{Enum.join(decision.conflict, ", ")}"}
      ),
      if(ticket && ticket.conflict,
        do:
          {"decision-ticket-conflict", "text-danger",
           "conflicts with #{ticket.ticket.branch} in #{Enum.join(ticket.conflict, ", ")}"}
      ),
      if(ticket && ticket.refusal,
        do: {"decision-ticket-refused", nil, "not into #{ticket.ticket.branch} now"}
      ),
      clean_fact(decision)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp clean_fact(%{into_ticket: ticket} = decision) do
    clean =
      Enum.reject(
        [
          if(ticket != nil and is_nil(ticket.refusal) and is_nil(ticket.conflict),
            do: ticket.ticket.branch
          ),
          if(decision.commit_message && !decision.conflict, do: decision.project.default_branch)
        ],
        &is_nil/1
      )

    case clean do
      [] -> nil
      [one] -> {"decision-clean", nil, "merges cleanly into #{one}"}
      # Both, in fewer words than "into … and …", which a phone cuts before the second.
      both -> {"decision-clean", nil, "merges cleanly: #{Enum.join(both, ", ")}"}
    end
  end

  attr :error, :string, required: true

  @doc """
  A refusal with no decision left to draw it in: a press that arrived after the decision went.
  Drawn where the row was, until it is dismissed or another decision takes its place
  (`docs/design/ui.md` § Errors stay where you acted).
  """
  def gone(assigns) do
    ~H"""
    <div id="decision-gone" class="flex items-center gap-3 px-4 py-2">
      <.error_note class="flex-1">{@error}</.error_note>
      <.button type="button" variant="quiet" phx-click="decision:close">Dismiss</.button>
    </div>
    """
  end

  # Resolve stands for the merge only when neither target is clean: while the merge into the ticket
  # can be made, the panel stays, whatever main says (`ui.md` § A chat).
  defp resolve?(%{conflict: nil}), do: false
  defp resolve?(%{into_ticket: %{refusal: nil, conflict: nil}}), do: false
  defp resolve?(_decision), do: true

  defp merge_action(false, _tab), do: "Merge"
  defp merge_action(true, "changes"), do: nil
  defp merge_action(true, _tab), do: "Resolve"

  attr :open, :boolean, required: true
  attr :kind, :string, required: true
  attr :action, :string, required: true, doc: "the button's word, or nil for no button"
  attr :tone, :string, default: "accent"
  attr :disabled, :boolean, default: false
  attr :patch, :string, default: nil
  attr :rest, :global
  slot :title, required: true
  slot :meta
  slot :inner_block

  # The row, with Escape folding its panel while it is open.
  defp frame_row(assigns) do
    ~H"""
    <.decision_row
      id="decision-row"
      kind={@kind}
      action={@action}
      tone={@tone}
      open={@open}
      patch={@patch}
      disabled={@disabled}
      on_toggle={if @open, do: "decision:close", else: "decision:open"}
      phx-window-keydown={@open && "decision:close"}
      phx-key={@open && "Escape"}
    >
      <:title>{render_slot(@title)}</:title>
      <:meta>{render_slot(@meta)}</:meta>
      {render_slot(@inner_block)}
    </.decision_row>
    """
  end

  attr :error, :string, default: nil

  # A refusal, where the person acted (`ui.md` § Errors stay where you acted).
  defp refusal(assigns) do
    ~H"""
    <.error_note :if={@error} id="decision-error">
      {@error}
    </.error_note>
    """
  end

  defp fold(assigns) do
    ~H"""
    <button type="button" class="frame-handle" phx-click="decision:close" aria-label="Fold">
      <span aria-hidden="true" />
    </button>
    """
  end

  # Why the rebase did not merge on its own, in the words a person acts on: the three readings of
  # `Forge.Artifacts.changeset_decision/1` that are not a standing approval.
  @doc "Why a rebase that ended `done` did not merge on its own, in the words a person acts on."
  @spec rebase_reason_sentence(atom()) :: String.t()
  def rebase_reason_sentence(:none),
    do: "The rebase finished, but nobody has approved this changeset, so it has not been merged."

  def rebase_reason_sentence(:rejected),
    do:
      "The rebase finished, but the last decision on this changeset was a rejection, so it has not been merged."

  def rebase_reason_sentence(:withdrawn),
    do:
      "The rebase finished, but this changeset's approval was withdrawn when it was taken out of the queue, so it has not been merged."

  @doc "Whether an approval can be taken: a merge needs the message it will carry."
  @spec approvable?(map()) :: boolean()
  def approvable?(d), do: not (d.merges and is_nil(d.commit_message) and not d.legacy)

  @doc false
  def answered_words(0), do: "no questions"
  def answered_words(1), do: "1 question"
  def answered_words(n), do: "#{n} questions"

  defp commits(1), do: "1 commit"
  defp commits(n), do: "#{n} commits"

  @doc "The panel's warning when a step is accepted with its questions open."
  @spec unanswered(pos_integer()) :: String.t()
  def unanswered(1), do: "1 open question will stay unanswered"
  def unanswered(n), do: "#{n} open questions will stay unanswered"
end
