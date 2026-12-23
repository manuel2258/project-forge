defmodule ForgeWeb.ChatViews do
  @moduledoc """
  What a conversation's page draws inside the frame (`docs/design/ui.md` § A chat, § Talk): its
  details, Talk and its dock, Changes with a conflict's two ways out, and the wide screen's right
  column. `ForgeWeb.ChatLive` holds the data and the events; this only draws.

  Every name that reaches it — a branch, a path, a secret's name, a machine's id — is text, drawn
  escaped by the template.
  """

  use Phoenix.Component
  use ForgeWeb, :verified_routes

  import ForgeWeb.CoreComponents, only: [button: 1]
  import ForgeWeb.Operator.Components, only: [copyable: 1, scroll_pane: 1]
  import ForgeWeb.Operator.QuestionForm, only: [question_form: 1, split_pane: 1]
  import ForgeWeb.UI.Data, only: [eyebrow: 1, fact_list: 1]
  import ForgeWeb.UI.Forms, only: [composer: 1]
  import ForgeWeb.UI.Feedback, only: [error_note: 1, notice: 1]
  import ForgeWeb.UI.Decisions, only: [confirm: 1]

  alias Forge.{Events, Jobs}
  alias ForgeCore.Workflow.Resources
  alias ForgeWeb.{AccessWords, Actions, Diff, FileType, Format, Transcript, WholeFile, WorkScreen}
  alias ForgeWeb.Components.{Access, StepAccept}
  alias ForgeWeb.Operator.Actions, as: OperatorActions

  # -- the details -----------------------------------------------------------------------------

  @doc """
  The details, dropped from the title (`15e`): what it is about, its facts, the machine it holds,
  the usage lines written out, what it holds by name, and End it with its confirm.

  **The machine is drawn for every member; its link only for its owner**, because the machines'
  pages are their owner's (`docs/design/identity.md` § Workers) and a link a member cannot follow
  is a door drawn on a wall.
  """
  def details(assigns) do
    ~H"""
    <div id="chat-details" class="chat-details">
      <div>
        <p class="chat-details-title">{@title}</p>
        <p class="chat-details-sub">{about(@project, @ticket)}</p>
      </div>

      <.fact_list id="chat-facts">
        <:fact label="project">{@project.name}</:fact>
        <:fact :if={@ticket} label="ticket">#{@ticket.number} {@ticket.title}</:fact>
        <:fact label="harness">
          <span id="chat-harness">{Forge.Jobs.harness_line(@chat, @project)}</span>
        </:fact>
        <:fact label="model">{@model || "the platform's"}</:fact>
        <:fact label="effort">{@effort || "the platform's"}</:fact>
        <:fact label="turns">{@chat.turns}</:fact>
        <:fact label="spent">
          <span title={Format.exact(@chat.usage)}>{Format.windows(@chat.usage) || "—"}</span>
        </:fact>
        <:fact :if={Map.has_key?(@credentials, @chat.credential_id)} label="credential">
          <span
            id="chat-credential"
            class="block max-w-full truncate"
            title={@credentials[@chat.credential_id]}
          >
            {@credentials[@chat.credential_id]}
          </span>
        </:fact>
        <:fact label="branch">{Jobs.chat_branch(@chat)}</:fact>
        <:fact label="machine">
          <.machine machine={@machine} viewer={@viewer} />
        </:fact>
        <%!-- The usage lines written out, as facts on the facts' edge; with nothing reported, one
              row in the title menu's words rather than `5h —` and `week —` (UX re-check #7). --%>
        <:fact :if={not reported?(@capacity)} label="usage">no figures yet</:fact>
        <:fact :if={reported?(@capacity)} label="5h">
          <.usage_window window={@capacity["five_hour"]} now={@now} />
        </:fact>
        <:fact :if={reported?(@capacity)} label="week">
          <.usage_window window={@capacity["seven_day"]} now={@now} />
        </:fact>
      </.fact_list>

      <.access_section :if={@access} {assigns} />

      <%!-- Only when memory was the trouble (`docs/design/capacity.md` § Memory, which a job
            holds rather than spends). --%>
      <p :if={@memory} id="chat-memory" class="text-sm/[1.5] text-warning">
        {Forge.Jobs.Memory.words(@memory)}
      </p>
      <%!-- What it was opened with, less what has gone since: the names, never a value. --%>
      <p
        :if={@chat.secret_names -- @secrets_gone != []}
        id="chat-secrets"
        class="font-mono text-[12.5px] text-ink-2 [overflow-wrap:anywhere]"
      >
        holds {Enum.join(@chat.secret_names -- @secrets_gone, ", ")}
      </p>
      <p
        :for={name <- @secrets_gone}
        class="chat-secret-gone text-sm/[1.5] text-warning [overflow-wrap:anywhere]"
      >
        {name} was deleted and this conversation no longer holds it
      </p>

      <%!-- End refused: drawn where it was pressed, which outlives the button it replaces. --%>
      <.error_note :if={!@step && match?({:details, _}, @chat_error)} id="chat-ending-error">
        {elem(@chat_error, 1)}
      </.error_note>

      <section :if={@can_end} id="chat-ending">
        <.confirm
          id="chat-end"
          label="End it"
          act="End it"
          sentence={ForgeWeb.Conversations.ending_confirm()}
          size="md"
          fill
          phx-click="close"
        />
        <p id="ending-copy" class="mt-2 text-[12.5px]/[1.5] text-ink-2">
          {if @live, do: "It holds a worker until it ends or goes idle. "}If you end it, {ForgeWeb.Conversations.ending_rule()}; going idle does not. Ending is final: it takes no more messages.
        </p>
      </section>
    </div>
    """
  end

  # What the conversation reaches in forge: the same section the job page draws, with the same
  # sheet (`docs/design/ui.md` § Access › A chat).
  defp access_section(assigns) do
    ~H"""
    <Access.section
      id="chat-access"
      job={@chat}
      project={@project.name}
      grant={@access.grant}
      request={@access.request}
      me={@viewer.id}
      admin={@access.admin}
      words={@access.words}
      error={@access_error}
      now={@at}
    />
    """
  end

  @doc """
  A workflow step's conversation has no facts of its own, the ticket's being its details
  (`docs/design/ui.md` § The details): its panel holds what it reaches in forge, so that a phone can
  reach *Withdraw*, and the way to the ticket's details.
  """
  def step_details(assigns) do
    ~H"""
    <div id="step-details" class="chat-details">
      <div>
        <p class="chat-details-title">{@title}</p>
        <p class="chat-details-sub">{about(@project, @ticket)}</p>
      </div>

      <.access_section :if={@access} {assigns} />

      <.link
        id="step-ticket-details"
        navigate={~p"/tickets/#{@project.name}/#{@ticket.number}?details=1"}
        class="queue-link"
      >
        The ticket's details ›
      </.link>
    </div>
    """
  end

  attr :machine, :map, default: nil
  attr :viewer, :map, required: true

  @doc "The machine a conversation holds, in one line; linked only for its owner."
  def machine(assigns) do
    ~H"""
    <span :if={is_nil(@machine)} id="chat-machine" class="text-ink-3">none held</span>
    <span :if={@machine} id="chat-machine"><.link
      :if={@machine.owner_id == @viewer.id}
      id="chat-machine-link"
      navigate={~p"/workers/#{@machine.id}"}
      class="text-link"
    >{machine_name(@machine)}</.link><span :if={@machine.owner_id != @viewer.id}>{machine_name(@machine)}</span>{machine_shape(
      @machine
    )}</span>
    """
  end

  # The provider's own name for it when it has one, else the provider: what a person would find
  # it by in their provider's console.
  defp machine_name(%{provider_id: id}) when is_binary(id) and id != "", do: id
  defp machine_name(%{provider: provider}) when is_binary(provider), do: provider
  defp machine_name(_machine), do: "a machine"

  defp machine_shape(machine) do
    [
      (is_integer(machine.memory) and machine.memory > 0) && memory(machine.memory),
      is_integer(machine.cores) &&
        "#{machine.cores} #{if machine.cores == 1, do: "core", else: "cores"}"
    ]
    |> Enum.filter(& &1)
    |> Enum.map_join("", &(" · " <> &1))
  end

  # Whole gibibytes as `8 GiB`, the way a machine is sized; anything else to one decimal.
  @gib 1024 * 1024 * 1024
  defp memory(bytes) when rem(bytes, @gib) == 0, do: "#{div(bytes, @gib)} GiB"
  defp memory(bytes), do: Resources.gib(bytes)

  attr :window, :map, default: nil
  attr :now, :any, required: true

  defp usage_window(assigns) do
    ~H"""
    {if ForgeWeb.Capacity.percent(@window),
      do: ForgeWeb.Capacity.shown(@window),
      else: "no figure yet"}<span
      :if={@window && @window[:soonest]}
      class="text-ink-3"
    > · resets {Format.until_phrase(@window.soonest, @now)}</span>
    """
  end

  defp reported?(capacity),
    do: Enum.any?(~w(five_hour seven_day), &ForgeWeb.Capacity.percent(capacity[&1]))

  defp about(project, nil), do: "A conversation about #{project.name}, not tied to a ticket."
  defp about(_project, _ticket), do: "About this ticket, from its branch as it stood."

  # -- Talk ------------------------------------------------------------------------------------

  @doc """
  The transcript, pinned to the bottom. A conversation whose machine was released is drawn as one
  holding a machine — nothing says it stopped (`15d`, `docs/design/ui.md` § Talk) — and one that
  lost its reply says so once, quietly, after the last thing said.
  """
  def talk(assigns) do
    ~H"""
    <.scroll_pane id="messages-pane" height={nil} class="py-4">
      <%!-- Ten turns are read at a time: reaching the top loads the ten before them on its own, under
            a quiet *Loading earlier…*, and this is the same press for when that does not
            (`docs/design/ui.md` § Talk). Nothing at the first turn. --%>
      <ForgeWeb.WorkScreen.load_older
        :if={@talk.more}
        id="talk-earlier"
        event="talk:more"
        class="ui-btn ui-btn--quiet ui-btn--md mb-3"
      >
        ▸ Earlier turns
      </ForgeWeb.WorkScreen.load_older>
      <ol
        class="chat-messages"
        id="messages"
        data-scroll-items
      >
        <Transcript.transcript
          messages={@messages}
          live={@live}
          now={@at}
          refs={@refs}
          banded={@responding && @plan != []}
          interrupt={if @responding, do: Forge.Conversations.oldest_queued(@messages)}
          attached={@attached}
          attach_path={@attach_path}
          attach_where={@attach_where}
          transcripts={@transcripts}
          credentials={@credentials}
        />
      </ol>

      <p :if={@messages == []} class="text-sm text-ink-3">Nothing said yet.</p>

      <%!-- A request for access is drawn at the end of the turn that made it: the agent's reason,
            what it asks for, and the two ways to decide it (`docs/design/ui.md` § Access). --%>
      <section
        :if={@access && @access.request}
        id="talk-access"
        class="mt-4 flex flex-col gap-3 border-t border-line pt-4"
      >
        <.eyebrow tone="accent">{AccessWords.chat_sentence(@access.request)}</.eyebrow>
        <Access.request
          id="talk-access-card"
          request={@access.request}
          project={@project.name}
          grant={@access.grant}
        />
        <div class="access-acts">
          <.button
            id="talk-access-refuse"
            type="button"
            variant="outline"
            phx-click="access:refuse"
            phx-value-job={@chat_id}
            phx-value-request={@access.request.id}
            phx-disable-with="Refusing…"
          >
            Refuse
          </.button>
          <.button
            id="talk-access-review"
            type="button"
            variant="decision"
            phx-click="grant:open"
            phx-value-job={@chat_id}
            phx-value-from="request"
          >
            Review and grant
          </.button>
        </div>
        <.error_note :if={@access_error} id="talk-access-error">{@access_error}</.error_note>
      </section>

      <%!-- The person's message was the last word, or the agent's reply was cut off before its turn
            ended, and its machine went before a reply came. Quiet:
            the composer is still there, and sending carries it on (`conversations.md` § Lifetime). --%>
      <p :if={@lost} id="chat-lost" class="mt-4 text-sm/[1.55] text-ink-2">
        The reply was lost with its machine; send again to carry on.
      </p>

      <%!-- A conversation that has not started yet says why, where the reply will appear: the
            scheduler's sentence, the latest since it last started (docs/design/ui.md § A job
            waiting for a machine). A chat sticks nothing, so this and — for a chat step — the
            ticket's own page are the only surfaces that say a template is missing. --%>
      <p :if={@waiting} id="chat-waiting" class="mt-4 text-sm/[1.55] text-ink-2">
        {Events.summary(@waiting)}
      </p>

      <%!-- What the archive did to an ended project chat, and the way to put it back for a week:
            the same notice and dialog as a ticket's details (`ForgeWeb.ArchiveViews`). Any member
            may unpack it, so the button is drawn for whoever reads the page. --%>
      <section :if={@archive} class="chat-archive mt-4">
        <ForgeWeb.ArchiveViews.archive_notice
          id="chat-archive"
          summary={@archive}
          by={@archive_by}
          subject={:chat}
          can_unpack={true}
          values={%{"chat" => @chat_id}}
          refusal={@refusal}
          now={@at}
        />
      </section>
    </.scroll_pane>
    """
  end

  @doc """
  What sits under the content (`15a`), from the top down: the last reply's question card in the
  split pane, the plan band, the now line with Stop, the step's status, then the composer — or,
  on an ended conversation, the line saying so in its place (`15d`).
  """
  def dock(assigns) do
    ~H"""
    <div class="chat-dock">
      <%!-- A send refused: under the conversation it belongs to, above what to do. --%>
      <.error_note :if={match?({:dock, _}, @chat_error)} id="chat-error">
        {elem(@chat_error, 1)}
      </.error_note>
      <%!-- A card's Send refused whose card has gone — the conversation ended, or the questions
            were answered elsewhere: drawn where the card stood. --%>
      <OperatorActions.refused
        :if={not (@questions != [] && @sendable && @tab == "talk")}
        id="questions-refusal"
        refusal={@refusal}
        at={[:questions]}
      />
      <%!-- Gone when sending is refused, for the same reason the box is: the card's Send is a send
            button, and one offered where the context refuses takes a tap and loses it. What it
            asked stays legible in the transcript. --%>
      <section :if={@questions != [] && @sendable && @tab == "talk"} id="answer-rows">
        <.split_pane id="chat-pane">
          <.question_form
            id={"chat-#{@chat_id}-#{@reply}"}
            questions={@questions}
            forms={@forms}
            refusal={@refusal}
            submit="chat:questions:send"
            hidden={[{"chat", @chat_id}, {"reply", @reply}]}
          />
        </.split_pane>
      </section>

      <.plan_band :if={@responding && @plan != []} plan={@plan} />

      <%!-- Static text: ui.md § Motion and structure says nothing pulses, and a conversation you
            are waiting on is exactly where a decorative animation would be most tempting and
            least honest. --%>
      <div :if={@responding} id="now-line" class="chat-now">
        <%!-- A swap in progress is a warning, so its words lead with the warning icon the stylesheet
              draws for `.text-warning` (they carried a literal △ of their own). --%>
        <span class={["chat-now-words", @now == {:switching} && "text-warning"]}>
          {Actions.now_words(@now) || "…"}
        </span>
        <.button type="button" size="sm" phx-click="stop">Stop</.button>
      </div>

      <%!-- A step's conversation has no details of its own (its title opens its ticket's), so an
            End refused there is said here, where the page is. --%>
      <.error_note :if={@step && match?({:details, _}, @chat_error)} id="chat-ending-error">
        {elem(@chat_error, 1)}
      </.error_note>

      <StepAccept.status :if={@step} step={@step} dock />

      <%!-- A conversation on a packed ticket takes no message until it is unpacked, and says so where
            the box would be: it is handed its ticket's earlier transcripts, so a message must not
            unpack silently (`docs/design/storage.md` § Retention and archiving). --%>
      <p
        :if={!@sendable && @ticket_packed && !@ending}
        id="chat-packed"
        class="chat-packed text-sm/[1.55] text-ink-2"
      >
        packed ·
        <.link
          patch={~p"/tickets/#{@project.name}/#{@ticket.number}?details=archive"}
          class="text-link hover:underline"
        >
          unpack the ticket
        </.link>
        to carry on
      </p>

      <%!-- Send is only ever Send: a message sent while the agent works waits for its turn, and
            interrupting is a button on the queued message (`docs/design/conversations.md` §
            Turns). The one way to attach in the dock is the paperclip in this field — the question
            card above draws none (`docs/design/ui.md` § Attaching files). --%>
      <form :if={@sendable} id="say" phx-change="draft" phx-submit="send" class="chat-say">
        <ForgeWeb.UI.Attach.field id="say-attach" project={@project.name} room={@attach_room}>
          <.composer
            id="draft"
            name="text"
            value={@draft}
            placeholder="Reply to the agent"
            phx-debounce="200"
          >
            <:lead><ForgeWeb.UI.Attach.clip /></:lead>
          </.composer>
        </ForgeWeb.UI.Attach.field>
        <%!-- The gesture that sends, named only where it is true: a fine pointer's Enter. On a
              coarse one Enter is a new line and only the button sends (§ Talk), and the query is
              the same one the field's hook reads, written as CSS. --%>
        <p class="chat-hint pointer-coarse:hidden" data-hint>
          Enter sends · shift-enter for a new line
        </p>
      </form>

      <%!-- Ended by a person: read-only for good, and the line says what became of the branch.
            Where it was kept, Merge is the decision row's, as for any branch. --%>
      <section :if={@ending} id="chat-ended" class="chat-ended">
        <p class="text-sm/[1.55] text-ink-2">
          Ended {Format.ago_phrase(@ending.at, @at)} by {who(@ending.by, @viewer.id)}. It takes no
          more messages. {branch_words(@ending, @branch_exists, @merged)}
        </p>
      </section>
    </div>
    """
  end

  defp who(%{"kind" => "user", "id" => me}, me), do: "you"
  defp who(%{"kind" => "user"}, _me), do: "someone"
  defp who(%{"kind" => "job"}, _me), do: "the agent"
  defp who(_actor, _me), do: "forge"

  # What became of the branch, from the events the ending wrote (`Conversations.ending/1`).
  defp branch_words(%{branch: :deleted}, _exists, _merged), do: "Its branch was deleted."

  defp branch_words(%{branch: :kept}, true, true),
    do: "Its branch was kept, and what it holds is already on the default branch."

  defp branch_words(%{branch: :kept}, true, _merged),
    do: "Its branch was kept, because it would not merge cleanly."

  defp branch_words(%{branch: :kept}, false, _merged), do: "Its branch was kept, and is gone now."
  defp branch_words(%{branch: :gone}, _exists, _merged), do: "Its branch was already gone."

  attr :plan, :list, required: true

  # The agent's own plan, folded to its current item with a track of how far it is; it opens to
  # the whole checklist (`15a`).
  defp plan_band(assigns) do
    assigns =
      assign(assigns,
        done: Enum.count(assigns.plan, &(&1["status"] == "completed")),
        current: Actions.current_todo(assigns.plan)
      )

    ~H"""
    <details id="plan" class="chat-plan" phx-mounted={Actions.keep_open()}>
      <summary class="chat-plan-summary">
        <span class="chat-plan-count">{@done}/{length(@plan)}</span>
        <span class="chat-plan-now">{(@current && Actions.todo_text(@current)) || "done"}</span>
        <span class="chat-plan-fold" aria-hidden="true">▾</span>
      </summary>
      <div class="chat-plan-track" aria-hidden="true">
        <span :for={todo <- @plan} data-status={todo["status"]} />
      </div>
      <div class="chat-plan-list"><Actions.checklist todos={@plan} /></div>
    </details>
    """
  end

  # -- Changes ---------------------------------------------------------------------------------

  @doc """
  What the branch holds against the default branch, and when it does not merge cleanly the
  conflict with its two ways out as rows (`15c`): asking the agent to rebase fills the composer,
  so what is sent can still be edited; taking it by hand is the fetch command to copy.
  """
  def changes(assigns) do
    ~H"""
    <section :if={@conflict} id="chat-conflict" class="chat-conflict">
      <.notice tone="danger" title="Does not merge cleanly">
        {@project.default_branch} moved since this branch started. These files changed on both
        sides:
        <span :for={path <- @conflict} class="mt-1 block font-mono text-[12.5px] break-all">
          {path}
        </span>
      </.notice>

      <.ways_out live={@sendable} fetch={@fetch} />

      <p class="text-sm text-ink-3">The files and commits are below, unchanged.</p>
    </section>

    <section :if={!whole?(assigns)} class={@conflict && "mt-8"}>
      <.eyebrow>What it changed</.eyebrow>
      <div class="mt-3">
        <Diff.file_table
          :if={@diff}
          repo={Forge.Projects.repo_path(@project)}
          diff={@diff}
          ask="ask"
          whole_href={whole_href(@chat_id, @diff)}
        />
        <p :if={!@diff} class="text-sm/[1.55] text-ink-2">
          There is no branch to compare: a merge deletes it, and so does ending.
        </p>
      </div>
    </section>

    <section :if={whole?(assigns)} id="chat-whole-file" class={["changes-file", @conflict && "mt-8"]}>
      <.whole_file {assigns} />
    </section>

    <WorkScreen.commits commits={@commits} now={@at} />

    <%!-- Merging is the decision row's, on every view (`docs/design/ui.md` § The way forward). --%>
    <p :if={@diff && @merged} id="chat-merged" class="mt-8 text-sm/[1.55] text-ink-2">
      Already on {@project.default_branch}.
    </p>
    """
  end

  # A file opened whole, when the address names one and there is a branch to read it from.
  defp whole?(%{whole: %{file: file}, diff: %{base: _base}}), do: file != nil
  defp whole?(_assigns), do: false

  @doc """
  Where a path's whole-file view is, on its diff side, from the conversation's list: at the pair
  the list was read at (`ForgeWeb.Changes.whole_href/2` is the ticket's).
  """
  @spec whole_href(String.t(), map()) :: (String.t() -> String.t())
  def whole_href(chat_id, diff) do
    fn path ->
      ~p"/chats/#{chat_id}" <>
        "?" <>
        URI.encode_query(
          tab: "changes",
          file: path,
          side: "diff",
          base: diff.base,
          head: diff.head
        )
    end
  end

  defp whole_file(assigns) do
    whole = assigns.whole
    {base, head} = whole.pair || {assigns.diff.base, assigns.diff.head}
    chat = ~p"/chats/#{assigns.chat_id}"

    assigns =
      assign(assigns,
        base: base,
        head: head,
        stat:
          case Enum.find(assigns.diff.files, &(elem(&1, 0) == whole.file)) do
            {_path, added, removed} when is_integer(added) -> {added, removed}
            _binary_or_none -> nil
          end,
        address: fn extra ->
          chat <>
            "?" <>
            URI.encode_query(
              [tab: "changes", file: whole.file] ++ extra ++ [base: base, head: head]
            )
        end,
        back: chat <> "?tab=changes"
      )

    ~H"""
    <WholeFile.page
      id="chat-file-view"
      repo={Forge.Projects.repo_path(@project)}
      base={@base}
      head={@head}
      path={@whole.file}
      side={@whole.side}
      at={@whole.at}
      off={@whole.off}
      back_label="Files"
      back_href={@back}
      stat={@stat}
      address={@address}
    />
    """
  end

  attr :live, :boolean, required: true
  attr :fetch, :string, required: true
  attr :prefix, :string, default: "", doc: "for the ids, where Changes and the aside both draw it"

  # A conflict's two ways out (`15c`): asking the agent to rebase, which fills the composer, and
  # the fetch command to take it by hand.
  defp ways_out(assigns) do
    ~H"""
    <button
      :if={@live}
      type="button"
      id={"#{@prefix}ask-rebase"}
      phx-click="rebase:ask"
      class="chat-way"
    >
      <span class="chat-way-text">
        <span class="chat-way-title">Ask it to rebase</span>
        <span class="chat-way-detail">Puts the request in the composer, with the paths.</span>
      </span>
      <span aria-hidden="true">›</span>
    </button>

    <div id={"#{@prefix}take-by-hand"} class="chat-way chat-way--static">
      <span class="chat-way-text">
        <span class="chat-way-title">Take the change by hand</span>
        <span class="chat-way-detail">Fetch the branch, merge it yourself, and push.</span>
        <.copyable id={"#{@prefix}chat-fetch"} value={@fetch} />
      </span>
    </div>
    """
  end

  @doc "What *Ask it to rebase* puts in the composer: the request, with the paths."
  @spec rebase_request(String.t(), [String.t()]) :: String.t()
  def rebase_request(branch, paths) do
    "Rebase onto #{branch}: " <>
      Enum.map_join(paths, ", ", &Path.basename/1) <>
      " conflict. Resolve them, keep both sides' intent, and say what you chose."
  end

  # -- the wide screen's right column ----------------------------------------------------------

  @doc """
  A conversation's right column on a wide screen (`15f`): what the branch holds, the commit its
  merge would make, Merge, the facts and End it — so Changes stops being a view. Drawn at every
  width and shown only from 1440px, by CSS (`areas/chat.css`), which also hides the Changes tab and
  the merge row there.
  """
  def aside(assigns) do
    ~H"""
    <div id="chat-aside-branch" class="chat-aside">
      <section>
        <div class="flex items-baseline justify-between gap-3">
          <.eyebrow>What it changed</.eyebrow>
          <Diff.stat diff={@diff} />
        </div>
        <Diff.file_table
          :if={@diff}
          repo={Forge.Projects.repo_path(@project)}
          diff={@diff}
          id="aside-files"
          whole_href={whole_href(@chat_id, @diff)}
        />
        <p :if={!@diff} class="mt-2 text-sm/[1.55] text-ink-2">
          There is no branch to compare: a merge deletes it, and so does ending.
        </p>
        <p :if={@diff} class="mt-2 font-mono text-[12px] text-ink-3">
          {length(@commits)} {if length(@commits) == 1, do: "commit", else: "commits"} on {Jobs.chat_branch(
            @chat
          )} · against {@project.default_branch}
        </p>
      </section>

      <section :if={@merge} id="aside-merge" class="flex flex-col gap-3">
        <WorkScreen.commit_message version={@merge.commit_message} id="aside-commit-message" />
        <%!-- A conflict puts its two ways out where Merge would be: a disabled Merge and a link to
              them elsewhere was a button for an act that would be refused (UX pass, B7). --%>
        <div :if={@merge.conflict} id="aside-conflict" class="flex flex-col gap-3">
          <p class="text-sm/[1.55] text-danger">
            It does not merge cleanly: {Enum.join(@merge.conflict, ", ")}.
          </p>
          <.ways_out live={@sendable} fetch={@fetch} prefix="aside-" />
        </div>
        <.error_note :if={@error} id="aside-merge-error">
          {@error}
        </.error_note>
        <form
          :if={@merge.commit_message && !@merge.conflict}
          id="aside-merge-form"
          phx-submit="decision:merge"
        >
          <.button
            type="submit"
            variant="neutral"
            size="md"
            class="w-full"
            phx-disable-with="Merging…"
          >
            Merge into {@project.default_branch}
          </.button>
        </form>
        <%!-- The second merge, into the ticket's own branch, while the ticket's switch is on
              (`own-workflow.md` § A chat merges into the ticket): under Merge into main, a line
              saying why when it is refused. --%>
        <form
          :if={@merge.into_ticket}
          id="aside-merge-ticket-form"
          phx-submit="decision:merge"
          class="flex flex-col gap-2"
        >
          <input type="hidden" name="into" value="ticket" />
          <p
            :if={@merge.into_ticket.refusal}
            id="aside-merge-ticket-refusal"
            class="text-[12.5px] text-ink-2"
          >
            Not into {@merge.into_ticket.ticket.branch}: {@merge.into_ticket.refusal}.
          </p>
          <p
            :if={@merge.into_ticket.conflict}
            id="aside-merge-ticket-conflict"
            class="text-[12.5px] text-danger"
          >
            It does not merge cleanly into {@merge.into_ticket.ticket.branch}: {Enum.join(
              @merge.into_ticket.conflict,
              ", "
            )}.
          </p>
          <.button
            type="submit"
            variant="neutral"
            size="md"
            class="w-full"
            disabled={@merge.into_ticket.refusal != nil or @merge.into_ticket.conflict != nil}
            phx-disable-with="Merging…"
          >
            Merge into {@merge.into_ticket.ticket.branch}
          </.button>
        </form>
      </section>

      <.fact_list id="aside-facts" dense>
        <:fact label="model">{@model || "the platform's"}</:fact>
        <:fact label="effort">{@effort || "the platform's"}</:fact>
        <:fact label="turns">{@chat.turns}</:fact>
        <:fact label="spent">
          <span title={Format.exact(@chat.usage)}>{Format.windows(@chat.usage) || "—"}</span>
        </:fact>
        <%!-- The same row as the details' (the viewer's own credentials only), here on a wide screen
              where the details are not opened to be read. --%>
        <:fact :if={Map.has_key?(@credentials, @chat.credential_id)} label="credential">
          <span
            id="aside-credential"
            class="block max-w-full truncate"
            title={@credentials[@chat.credential_id]}
          >
            {@credentials[@chat.credential_id]}
          </span>
        </:fact>
      </.fact_list>
    </div>
    """
  end

  @doc """
  A chat step's right column on a wide screen (`16i`): the step's document beside the
  conversation, rendered, so it is read while it is talked about.
  """
  def step_aside(assigns) do
    ~H"""
    <article id="aside-document" class="chat-aside">
      <header class="flex items-baseline justify-between gap-3 font-mono text-[12.5px]">
        <span class="min-w-0 truncate">{@doc.name} v{@doc.latest.version}</span>
        <.link href={@doc.latest.href} class="shrink-0 text-link">Open ›</.link>
      </header>
      <FileType.document_body body={@doc.latest.body} />
    </article>
    """
  end
end
