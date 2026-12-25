defmodule ForgeWeb.TicketViews do
  @moduledoc """
  What `ForgeWeb.TicketLive` draws inside the frame (`docs/design/ui.md` § The ticket): Steps,
  Activity, the details dropped from the title, the release band, the dock above the strip and,
  on a wide screen, the document a decision waits on beside the view.

  **Where the Decide tab's contents went** (`ui.md` § Steps): a document's questions to the
  question pane in the dock, on every view; the transition card and *Run again* to the way
  forward's bar and sheet at the foot (`ForgeWeb.WayForward`), on every view;
  a human state's editors and the merge queue to the current step; assumptions under Steps,
  unaccented; the not-buildable page to Steps' whole content. The approval is the bar's.

  Every control here sends an event `TicketLive` handles; nothing in this module handles one.
  """

  use ForgeWeb, :html

  import ForgeWeb.Actions, only: [keep_open: 0]
  import ForgeWeb.Indicators

  import ForgeWeb.Operator.Components,
    only: [merge_queue_card: 1, document_editor: 1, merge_queue_place: 1]

  import ForgeWeb.Operator.QuestionForm, only: [question_form: 1]

  alias Forge.{Artifacts, Conversations, Git, Jobs, Projects}
  alias ForgeCore.Workflow
  alias ForgeWeb.{ArchiveViews, Diff, FileType, Format, WorkScreen}
  alias ForgeWeb.Components.StepAccept
  alias ForgeWeb.Operator.{Actions, QuestionForm}
  alias ForgeWeb.WayForward

  # The events whose type alone does not say what happened: which outcome a batch decided, why the
  # ticket stuck, where it went, why a conversation's request to move it moved nothing, the note a
  # decision was made with — a rejection always has one (`ui.md` § The way forward). Activity's
  # *On the ticket* lists these with what each says.
  @said ~w(commands.decided ticket.stuck transition.taken ticket.merge_conflicted
           chat.transition_refused merge_queue.entered merge_queue.returned merge_queue.taken_out
           merge_queue.left ticket.merged ticket.renamed approval.approved approval.rejected
           ticket.cancelled ticket.restored ticket.repinned ticket.held ticket.released
           ticket.stopped ticket.taken_over ticket.handed_back ticket.work_kept
           ticket.refreshed transition.held ticket.retitled
           ticket.milestone_set ticket.priority_set ticket.dependency_added ticket.dependency_removed ticket.moved ticket.branch_updated ticket.base_moved
           ticket.retried job.extended ticket.cap_raised ticket.admitted attachment.added
           attachment.withdrawn ticket.warm_cleared page.published page.data_changed
           page.outside_access queue.snoozed queue.brought_back
           access.requested access.granted access.refused access.withdrawn
           job.waiting_for_access ticket.archived ticket.unpacked
           ticket.workflow_edits chat.merged_into_ticket job.push_refused)

  @doc """
  Who an event of the ticket's Activity was made by, in the words the product uses: a person by
  their address in `addresses` and an API token by its name (`Format.author/2`), and a **jump** as
  its row on Steps says it — *you*, *a member* or *the engine* (the merge line's own move)
  (`docs/design/ui.md` § Activity). Nil for the engine, and for a person not in `addresses`.
  """
  @spec made_by(map(), String.t(), %{String.t() => String.t()}) :: String.t() | nil
  def made_by(
        %{actor: actor, type: "transition.taken", payload: %{"jump" => true}},
        me,
        _addresses
      ),
      do: jumper(actor, me)

  def made_by(%{actor: actor}, _me, addresses), do: Format.author(actor, addresses)

  @doc """
  Who made a jump, as the product says it (`docs/design/ui.md` § Activity): the viewer as *you*, the
  API token by its name, a person through a token as *you · via token <name>*, another member as *a member* (their address is not shown to the other
  members), and the merge line's own move as *the engine*. Steps and Activity both say it this way.
  """
  @spec jumper(map(), String.t()) :: String.t() | nil
  def jumper(%{"kind" => "user", "id" => me} = actor, me), do: Format.with_via("you", actor)
  def jumper(%{"kind" => "user"} = actor, _me), do: Format.with_via("a member", actor)
  def jumper(%{"kind" => "api"} = actor, _me), do: Format.author(actor)
  def jumper(_system, _me), do: "the engine"

  @doc "The ticket's event types Activity says in words, beside what its jobs did."
  @spec said_types() :: [String.t()]
  def said_types, do: @said

  @doc """
  Who wrote a version, in the words a Docs row uses: the job by its state and attempt, a person,
  or an API token by its name. `jobs` are the ticket's, by id.
  """
  @spec written_by(map() | nil, %{String.t() => map()}) :: String.t() | nil
  def written_by(%{"kind" => "job", "id" => id} = author, jobs) do
    case jobs[id] do
      %{kind: :chat, state: state} -> "conversation · #{state}"
      %{kind: :command, state: state} -> "command · #{state}"
      %{state: state, attempt: attempt} -> "agent · #{state} ##{attempt}"
      nil -> Format.author(author)
    end
  end

  def written_by(%{"kind" => "user"} = author, _jobs), do: Format.with_via("a person", author)
  def written_by(author, _jobs), do: Format.author(author)

  # -- the strip -----------------------------------------------------------------------------

  @doc """
  The ticket's views as its strip and title-row tabs draw them (`docs/design/ui.md` § The bottom
  strip): Talk while there is a conversation to talk in, then Steps, Changes, Docs and Activity
  with their counts. **One list for the ticket's page and its job's** (§ The job page: "the strip
  the ticket's"): the ticket's own page patches to a view (`:patch`), a job's navigates back to
  it (`:navigate`).
  """
  @spec strip(map(), map(), map(), map() | nil, :patch | :navigate) :: [map()]
  def strip(project, ticket, counts, talk, link) do
    path = ~p"/tickets/#{project.name}/#{ticket.number}"

    talk_tab =
      if talk,
        do: [%{key: "talk", label: "Talk", count: nil, navigate: ~p"/chats/#{talk.id}"}],
        else: []

    views =
      for {key, label, count} <- [
            {"steps", "Steps", nil},
            {"changes", "Changes", counts.changes},
            {"docs", "Docs", counts.docs},
            {"activity", "Activity", counts.activity}
          ],
          do: Map.put(%{key: key, label: label, count: count}, link, "#{path}?tab=#{key}")

    talk_tab ++ views
  end

  @doc """
  The ticket's strip for a page of its that is not the ticket's own — a job's, a step's
  conversation — with every count read as the ticket's page reads it: Changes what the branch holds
  against its base, Docs as Docs counts them, Activity the stream of the job running now
  (`current`, the ticket's newest job) as the Activity tab counts it, and Talk while the ticket has
  a conversation to talk in. Each view navigates back to the ticket's page. `held` is the figure the
  page already holds for one job, `{job_id, count}` (`ForgeWeb.JobStream`), so that job's stream is
  not counted again; any other is counted by the database (`Forge.Events.Stream.count/1`), never
  by reading the stream.
  """
  @spec strip_of(map(), map(), map() | nil, {String.t(), non_neg_integer()} | nil) :: [map()]
  def strip_of(project, ticket, current, held \\ nil) do
    activity =
      case {current, held} do
        {nil, _held} -> 0
        {%{id: id}, {id, count}} -> count
        {current, _held} -> Forge.Events.Stream.count(current.id)
      end

    # A page is one doc and its files are none (`ForgeWeb.PageViews`).
    pages = ForgeWeb.PageViews.names({:ticket, ticket.id})

    docs =
      MapSet.size(pages) +
        Enum.count(Artifacts.list(ticket.id), fn artifact ->
          not ForgeWeb.PageViews.member?(pages, artifact.name) and
            doc?(%{artifact: artifact, latest: Artifacts.latest(ticket.id, artifact.name)})
        end)

    strip(
      project,
      ticket,
      %{
        changes: Diff.file_count(branch_diff(project, ticket)),
        docs: docs,
        activity: activity
      },
      talk(step(ticket), Conversations.summaries(ticket_id: ticket.id)),
      :navigate
    )
  end

  defp step(%{status: status} = ticket) when status in [:active, :stuck] do
    with true <- Forge.Steps.step?(ticket),
         %Jobs.Job{} = chat <- Forge.Steps.chat_for(ticket),
         do: %{chat: chat},
         else: (_no_step -> nil)
  end

  defp step(_ticket), do: nil

  defp branch_diff(project, ticket) do
    repo = Projects.repo_path(project)

    case Git.resolve(repo, "refs/heads/" <> ticket.branch) do
      {:ok, head} -> Diff.build(repo, ticket.base_commit, head)
      _gone -> nil
    end
  end

  @doc """
  The conversation Talk opens: the chat step's while the ticket rests in one, else the most
  recently used live conversation about the ticket (`summaries` in the list's order), or nil.
  """
  @spec talk(map() | nil, [map()]) :: map() | nil
  def talk(%{chat: chat}, _summaries), do: chat

  def talk(_step, summaries) do
    case Enum.find(summaries, & &1.live) do
      %{chat: chat} -> chat
      nil -> nil
    end
  end

  @doc """
  Whether an artifact entry (`%{artifact, latest}`) is one of the ticket's Docs: written at least
  once, and not the changeset, which is Changes'. What Docs lists and what its count counts.
  """
  @spec doc?(map()) :: boolean()
  def doc?(%{artifact: artifact, latest: latest}),
    do: latest != nil and artifact.name != Workflow.changeset_artifact()

  # -- what taking an edge starts ----------------------------------------------------------

  # What taking the edge starts, in words: the state's kind decides it. Public because the queue
  # offers the same ways and says the same words (`ForgeWeb.QueueLive`).
  def leads(workflow, to) do
    case Workflow.state(workflow, to) do
      %Workflow.State{chat: true} -> "opens a conversation there, waiting for a person"
      %Workflow.State{prompt: prompt} when is_binary(prompt) -> "starts a job in #{to}"
      %Workflow.State{invoke: [_ | _]} -> "runs #{to}'s commands"
      %Workflow.State{} = state -> leads_without_work(state)
      nil -> "rests there for a person"
    end
  end

  # What a state with no job does on entry: the platform's own work, or nothing but wait.
  defp leads_without_work(%Workflow.State{} = state) do
    cond do
      Workflow.State.merges?(state) -> "merges the ticket's branch"
      Workflow.State.updates?(state) -> "brings the branch up to date, then moves on"
      true -> "rests there for a person"
    end
  end

  defp blocking(%{questions: {blocking, _assumed}}), do: blocking

  # One form per document version (`docs/design/ui.md` § The question card). A version holding a
  # blocking question is waiting, and its assumptions join its form, optional; a version with only
  # assumptions is answered beneath Steps, where nothing waits on it. Oldest version first.
  defp forms(%{questions: {blocking, assumed}}, which) do
    {joined, alone} = QuestionForm.join_assumed(blocking, assumed)
    questions = if which == :waiting, do: blocking ++ joined, else: alone

    questions
    |> Enum.group_by(& &1.artifact_version_id)
    |> Enum.sort_by(fn {_version, [first | _]} -> first.inserted_at end, DateTime)
  end

  # -- the dock ------------------------------------------------------------------------------

  @doc """
  Whether the dock above the strip has anything: the question pane while a document's questions
  block, the way forward's bar on every view, or the running job's chip while nothing waits.
  """
  @spec dock?(map()) :: boolean()
  def dock?(assigns),
    do: questions?(assigns) or way_bar?(assigns) or chip?(assigns) or questions_gone?(assigns)

  defp questions?(assigns),
    do: assigns.ticket.pending_transition == nil and blocking(assigns) != []

  # The way forward's bar: anything to press, or a refusal to say where there is nothing left to
  # press (`ForgeWeb.WayForward.bar/1`).
  defp way_bar?(%{way: way} = assigns) do
    way.ways != [] or way.others != [] or way.links != [] or assigns.decision_error != nil or
      talk_path(assigns) != nil or WayForward.refused_here?(assigns.refusal)
  end

  # Where Talk goes, beside the way forward, while the ticket's step is a conversation.
  defp talk_path(%{step: %{current: true, chat: %{id: id}}}), do: ~p"/chats/#{id}"
  defp talk_path(_assigns), do: nil

  # With nothing waiting, the job running now is a quiet chip that opens its page (`5d`) — on
  # Changes and Docs. Steps and Activity lead with the job's own row, which says the same thing a
  # line above (UX pass, B27).
  defp chip?(%{current: %{status: status}, decision: nil, view: view} = assigns)
       when status in [:pending, :running, :waiting, :parked] and view not in ~w(steps activity),
       do: not questions?(assigns) and not way_bar?(assigns)

  defp chip?(_assigns), do: false

  # A question card's Send refused, with no card left in the pane to draw it — the questions were
  # answered in another tab before the press arrived. An assumed question's card draws its own.
  defp questions_gone?(%{refusal: %{at: {:form, id}}} = assigns),
    do: not questions?(assigns) and not List.keymember?(forms(assigns, :assumed), id, 0)

  defp questions_gone?(_assigns), do: false

  @doc "The dock: the question pane, the way forward's bar, or the job's chip."
  def dock(assigns) do
    assigns =
      assign(assigns,
        pane: questions?(assigns),
        way_bar: way_bar?(assigns),
        job_chip: chip?(assigns)
      )

    ~H"""
    <%!-- The questions sit above the strip on every view, so a person reading Docs or Changes
          answers them from where they are; they scroll inside the pane, which is bounded. --%>
    <%!-- A Send refused whose card has gone since — the questions answered in another tab — is
          drawn where the pane stood, as `#decision-gone` is for the row. --%>
    <Actions.refused
      :if={questions_gone?(assigns)}
      id="questions-gone-refusal"
      refusal={@refusal}
      at={[:questions]}
    />
    <div :if={@pane} id="question-pane" class="ticket-questions">
      <.question_form
        :for={{version_id, questions} <- forms(assigns, :waiting)}
        id={version_id}
        questions={questions}
        forms={@forms}
        refusal={@refusal}
        submit="questions:send"
        project={@project.name}
        hidden={[{"ticket", @ticket.id}, {"version", version_id}]}
      />
    </div>
    <WayForward.bar
      :if={@way_bar}
      way={@way}
      open={@decision_open}
      error={@decision_error}
      refusal={@refusal}
      talk={talk_path(assigns)}
    />
    <div :if={@job_chip} class="ticket-dock ticket-dock--chip">
      <.link
        id="job-chip"
        navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@current.id}"}
        class="ticket-job-chip"
      >
        <ForgeWeb.Indicators.mark topology={:job} running={@current.status == :running} />
        {@current.state} #{@current.attempt} · {wait_words(@current) || @current.status}
      </.link>
    </div>
    """
  end

  # -- the wide screen's column -----------------------------------------------------------------

  @doc """
  Whether a wide screen has a document to put beside the view: the one the decision waits on,
  rendered (`16i`). Drawn at every width and shown only from 1440px, by CSS.
  """
  @spec aside?(map()) :: boolean()
  def aside?(assigns), do: aside_doc(assigns) != nil

  # A step's Accept names its own document (`StepAccept.aside_doc_name/1`, the conversation's page
  # asks the same); an approval, the first document it waits on that has something to render.
  defp aside_doc(%{docs: docs, decision: %{kind: :step, step: step}}) do
    name = StepAccept.aside_doc_name(step)
    Enum.find(docs, &(&1.name == name and &1.latest.body != nil))
  end

  defp aside_doc(%{docs: docs}),
    do: Enum.find(docs, &(&1[:group] == :waiting and &1.latest.body != nil))

  @doc "The document the decision waits on, read beside the view on a wide screen."
  def aside(assigns) do
    assigns = assign(assigns, :doc, aside_doc(assigns))

    ~H"""
    <article id="aside-document" class="ticket-aside">
      <header class="ticket-aside-head">
        <span class="font-mono">{@doc.name} v{@doc.latest.version}</span>
        <.link href={@doc.latest.href} class="text-link">Open ›</.link>
      </header>
      <FileType.document_body body={@doc.latest.body} />
    </article>
    """
  end

  # -- the release band ------------------------------------------------------------------------

  @doc """
  The slim band a release ticket carries under its top bar (`21e`): what it is, who started it and
  the workflow it runs. Not a way forward — no button, no amber.
  """
  attr :ticket, :map, required: true
  attr :release, :map, required: true

  def release_band(assigns) do
    ~H"""
    <div id="release-band" class="ticket-release">
      <.type_icon kind="release" />
      <span>Release · started by {starter(@release.by)}</span>
      <span :if={@ticket.ticket_type} class="ticket-release-file">{@ticket.ticket_type}.yml</span>
    </div>
    """
  end

  @doc """
  The band a ticket on hold carries where a status goes (`docs/design/ui.md` § The ticket): the
  words *on hold*, what releasing does, **Release**, and **Stop now** while a run of its state is
  still going. Neutral, never amber: nothing waits on you, because nothing moves until you say so.
  """
  attr :ticket, :map, required: true
  attr :on_release, :any, required: true
  attr :stoppable, :boolean, required: true
  attr :refusal, :map, default: nil

  def hold_band(assigns) do
    ~H"""
    <ForgeWeb.UI.Feedback.band id="hold-band" class="ticket-hold" title="On hold">
      <:facts>
        <span :if={on_release_words(@on_release)} id="hold-waits" class="ui-band-fact">
          {on_release_words(@on_release)}
        </span>
      </:facts>
      <:actions>
        <.button
          id="release-ticket"
          type="button"
          variant="outline"
          size="md"
          phx-click="release-ticket"
          phx-value-ticket={@ticket.id}
        >
          Release
        </.button>
        <.confirm
          :if={@stoppable}
          id="stop-now"
          label="Stop now"
          act="Stop it"
          sentence="Stop the run now? What it spent is counted, and the state runs again when you release."
          tone="neutral"
          size="md"
          phx-click="stop-now"
          phx-value-ticket={@ticket.id}
        />
      </:actions>
      <Actions.refused id="hold-refusal" refusal={@refusal} at={~w(release-ticket stop-now)} />
    </ForgeWeb.UI.Feedback.band>
    """
  end

  # Something waits on the viewer and they have not snoozed it, on a ticket that is not on hold.
  defp snooze_offered?(%{awake: true}, %{held_at: nil, status: status}),
    do: status in Forge.Tickets.Ticket.open_statuses()

  defp snooze_offered?(_snooze, _ticket), do: false

  defp on_release_words({:transition, _from, to, _outcome}), do: "moves to #{to} when released"
  defp on_release_words({:entry, state}), do: "starts #{state} when released"
  defp on_release_words(nil), do: nil

  # The current step's dot (`ui.md` § Colour): amber only while the ticket waits on a person — it
  # is stuck, a way forward is drawn, or a job in the step stopped to ask — info while something
  # runs in it, muted once the ticket is in a terminal state, ink otherwise.
  # An equivalent mutant: Steps always ends on the ticket's current state, so there is a last step.
  defp current_dot(nil, _assigns), do: "still"

  defp current_dot(step, assigns) do
    cond do
      assigns.ticket.status == :stuck or assigns[:decision] != nil or
          Enum.any?(step.jobs, &(&1.status == :waiting)) ->
        "waiting"

      step[:topology] == :terminal ->
        "ended"

      Enum.any?(step.jobs, &(&1.status in [:pending, :running, :parked])) ->
        "running"

      true ->
        "still"
    end
  end

  defp starter(%{"kind" => "user"}), do: "a person"
  defp starter(actor), do: Format.author(actor) || "the platform"

  # -- Steps ---------------------------------------------------------------------------------

  @doc """
  Steps (`ui.md` § Steps, `5g`): a step per visit on the line-and-dot, the current one open with
  what waits there, the done ones folded; then the merge queue's part of the story, what an agent
  assumed, and the ticket's conversations. Above them, **the *Now* card** while work runs
  (`ForgeWeb.NowCard`), then **the ticket's text** — the latest `ticket`
  version as Markdown, cut short (`ticket_text/1`) — and the files that came with it.
  """
  def steps(assigns) do
    assigns =
      assign(assigns,
        last: length(assigns.steps) - 1,
        dot: current_dot(List.last(assigns.steps), assigns)
      )

    ~H"""
    <ForgeWeb.NowCard.card
      :if={@now_card}
      card={@now_card}
      project={@project}
      ticket={@ticket}
      now={@now}
    />
    <.release_lead :if={@release} release={@release} project={@project} text={@ticket_text} />
    <.ticket_text :if={!@release and @ticket_text} text={@ticket_text} class="mb-5" />
    <ForgeWeb.UI.Attach.names
      :if={!@release}
      id="ticket-attached"
      files={@ticket_files}
      path={& &1.href}
      where={ForgeWeb.ArtifactRead.ticket(@project.name, @ticket)}
      class="mb-5"
    />

    <ol id="steps-list" class="ticket-steps">
      <li
        :for={{step, i} <- Enum.with_index(@steps)}
        id={"step-#{i}"}
        class={[
          "ticket-step",
          step[:jump] && "ticket-step--jump",
          i == @last && ["ticket-step--current", "ticket-step--#{@dot}"]
        ]}
      >
        <p :if={step[:jump]} class="ticket-step-jump text-sm/[1.45] text-ink-2 break-words">
          <span class="ticket-step-dot" aria-hidden="true" />
          <span class="min-w-0">
            Jumped from {step.jump.from} to {step.jump.to}, with no transition{if step.jump.reopened,
              do: " (reopened)"} · {step.jump.by}<span :if={step.jump.comment}>: {String.slice(
              step.jump.comment,
              0,
              160
            )}</span>
          </span>
        </p>
        <details :if={!step[:jump]} open={i == @last} phx-mounted={keep_open()}>
          <summary class="ticket-step-row">
            <span class="ticket-step-dot" aria-hidden="true" />
            <.state name={step.name} topology={step.topology} />
            <.step_outcome step={step} accepted={@accepted} />
            <span class="ticket-step-detail">{step_detail(step, i == @last, @ticket)}</span>
          </summary>
          <div class="ticket-step-body">
            <.step_jobs step={step} {assigns} />
            <.update_visit :if={step[:update]} step={step} />
            <div :if={step.artifacts != []} class="mt-2 flex flex-wrap gap-2">
              <.artifact_chip
                :for={entry <- step.artifacts}
                id={"step-#{i}-chip"}
                entry={entry}
                project={@project.name}
                ticket={@ticket}
              />
            </div>
            <.current_step :if={i == @last} {assigns} />
          </div>
        </details>
      </li>
    </ol>

    <%!-- The merge queue's part of the ticket's story: queued, back in line after an integration,
          taken out, merged, left — in Activity's words (`ui.md` § Steps). --%>
    <section :if={@queue_events != []} id="queue-history" class="ticket-section">
      <.eyebrow>Merge queue</.eyebrow>
      <ol class="mt-3 flex flex-col gap-1.5 text-sm/[1.45]">
        <li :for={event <- @queue_events} class="flex gap-3">
          <span class="shrink-0 font-mono text-[12.5px] text-ink-3">
            {Calendar.strftime(event.inserted_at, "%m-%d %H:%M")}
          </span>
          <span class="min-w-0 break-words">
            {Forge.Events.summary(event)}<span
              :if={Format.author(event.actor)}
              class="text-ink-2"
            > · {Format.author(event.actor)}</span>
          </span>
        </li>
      </ol>
    </section>

    <%!-- What an agent assumed and carried on from: answerable here, where the queue's digest
          sends it, and drawn without accent because nothing waits on the answer. --%>
    <section :if={forms(assigns, :assumed) != []} id="assumed" class="ticket-section">
      <.eyebrow>Assumed, and carried on</.eyebrow>
      <div class="mt-3 flex flex-col gap-6">
        <.question_form
          :for={{version_id, questions} <- forms(assigns, :assumed)}
          id={version_id}
          questions={questions}
          forms={@forms}
          refusal={@refusal}
          any_refusal={false}
          submit="questions:send"
          project={@project.name}
          hidden={[{"ticket", @ticket.id}, {"version", version_id}]}
        />
      </div>
    </section>

    <%!-- A conversation started from a ticket was findable from the project page and not from
          the ticket it is about. Its order and sections are the component's. --%>
    <section id="ticket-chats" class="ticket-section">
      <div class="flex items-center justify-between gap-3">
        <.eyebrow>Conversations</.eyebrow>
        <%!-- A conversation on a packed ticket is handed its earlier transcripts, so opening one
              must not unpack silently: it says so and leads to the button
              (`docs/design/storage.md` § Retention and archiving). --%>
        <p
          :if={@archive && @archive.state == :packed}
          id="ticket-chat-packed"
          class="flex min-h-[46px] items-center text-sm text-ink-2"
        >
          <span>
            packed ·
            <.link
              patch={~p"/tickets/#{@project.name}/#{@ticket.number}?details=archive"}
              class="text-link hover:underline"
            >
              unpack
            </.link>
            to open a chat
          </span>
        </p>
        <.link
          :if={!(@archive && @archive.state == :packed)}
          navigate={~p"/chats/new?project=#{@project.name}&ticket=#{@ticket.number}"}
          class="flex min-h-[46px] items-center text-sm text-link hover:underline"
        >
          New chat ›
        </.link>
      </div>
      <ForgeWeb.Conversations.list
        summaries={@chats}
        now={@now}
        project={false}
        heading="h3"
        empty="No conversation about this ticket yet."
      />
    </section>
    """
  end

  attr :step, :map, required: true

  # What an update step's visit did, opened: the sentence, the merges it brought in by ticket
  # number (a conversation's said as such), at most ten and *and N more*, and the re-pin under it
  # (`docs/design/ui.md` § Steps). Every value is a contributor's and is drawn as text.
  defp update_visit(assigns) do
    payload = assigns.step.update

    assigns =
      assign(assigns,
        said: Forge.Update.said(payload),
        repin: Forge.Update.repin_said(payload),
        merges: payload["merges"] || [],
        more: payload["more"] || 0,
        titles: assigns.step[:titles] || %{}
      )

    ~H"""
    <div id={"update-visit-#{@step.name}"} class="ticket-update">
      <p class="break-words text-sm/[1.45]">{@said}</p>
      <ol :if={@merges != []} class="ticket-update-merges">
        <li :for={merge <- @merges} class="truncate">
          <%= cond do %>
            <% merge["ticket"] -> %>
              <span class="font-mono text-ink-3">#{merge["ticket"]}</span> {@titles[merge["ticket"]] ||
                merge["subject"]}
            <% merge["chat"] -> %>
              a conversation's merge · {merge["subject"]}
            <% true -> %>
              {merge["subject"]}
          <% end %>
        </li>
        <li :if={@more > 0} class="text-ink-3">and {@more} more</li>
      </ol>
      <p :if={@repin} class="break-words text-[12.5px] text-ink-2">{@repin}</p>
    </div>
    """
  end

  attr :step, :map, required: true
  attr :accepted, :map, required: true

  # How the visit ended, drawn as a job's row draws it: the last job's outcome, or what a chat
  # step was accepted with.
  defp step_outcome(assigns) do
    assigns = assign(assigns, :last, List.last(assigns.step.jobs))

    ~H"""
    <%= cond do %>
      <% @last == nil -> %>
      <% @last.kind == :chat and @accepted[@last.id] != nil -> %>
        <.outcome value={@accepted[@last.id]["outcome"]} />
      <% @last.kind == :workflow and (@last.declared_outcome || @last.outcome) != nil -> %>
        <.outcome
          value={@last.declared_outcome || to_string(@last.outcome)}
          bucket={@last.declared_outcome && bucket(@last.outcome)}
        />
      <% true -> %>
    <% end %>
    """
  end

  # The figure at a step's end: its jobs and what they spent; at a ticket's end, the whole. An update
  # step's visit says what it did in one line, as the folded row shows it (`ui.md` § Steps).
  defp step_detail(%{topology: :terminal}, true, ticket),
    do: if(spent = Format.spent(ticket.usage), do: "#{spent} total")

  defp step_detail(%{update: %{} = payload}, _current, _ticket), do: Forge.Update.said(payload)

  # A ticket resting in an update step with no visit recorded yet is on hold, or about to run it.
  defp step_detail(%{topology: :update, jobs: []}, true, %{held_at: held}) when held != nil,
    do: "brings the branch up to date when released"

  defp step_detail(%{topology: :update, jobs: []}, true, _ticket),
    do: "bringing the branch up to date"

  defp step_detail(%{jobs: []}, _current, _ticket), do: nil

  # What it spent is its own span, which a phone leaves out rather than cut to `0.08 win…`: the
  # figure is on each job's row beneath (UX re-check #19).
  defp step_detail(step, _current, _ticket) do
    assigns = %{jobs: Format.counted(length(step.jobs), "job"), spent: Format.spent(step.cost)}

    ~H"""
    {@jobs}<span :if={@spent} class="ticket-step-spent"> · {@spent}</span>
    """
  end

  # The whole row is the target, at the full 46px: hunting for a 20px `#3` is the failure
  # docs/design/ui.md § The affordance rule names. Nothing inside a job row commits anything, so
  # the row may be a link. One list in the order the work was made, so an agent's commands follow
  # the row of the agent that invoked them rather than all sitting above it.
  defp step_jobs(assigns) do
    ~H"""
    <ol :if={@step.jobs != []} class="ticket-jobs">
      <li :for={job <- @step.jobs}>
        <.command_row
          :if={job.kind == :command}
          job={job}
          project={@project}
          ticket={@ticket}
          wait={@waits[job.id]}
        />
        <%!-- `job.kind == :command` is an equivalent mutant: a batch's `commands.started`
              names only its command jobs, which is all `failure_tails/2` keys by. --%>
        <pre
          :if={job.kind == :command and @tails[job.id]}
          id={"command-#{job.id}-tail"}
          class="ticket-tail"
        >{@tails[job.id]}</pre>
        <.link
          :if={job.kind == :chat}
          id={"step-chat-#{job.id}"}
          navigate={~p"/chats/#{job.id}"}
          class="ticket-job"
        >
          <span class="w-8 shrink-0 font-mono">#{job.attempt}</span>
          <span class="min-w-0 flex-1 text-sm">
            <span class="block truncate">Conversation</span>
            <span id={"job-#{job.id}-harness"} class="ticket-job-harness">
              {Forge.Jobs.harness_line(job, @project)}
            </span>
            <%!-- The outcome drawn with the component a job's row uses (`.outcome`), cut to
                  the line: the outcome is the workflow author's word. --%>
            <span :if={@accepted[job.id]} id={"step-accepted-#{job.id}"} class="block truncate">
              <.outcome value={@accepted[job.id]["outcome"]} />
              <span class="text-ink-2">→ {@accepted[job.id]["to"]}</span>
            </span>
            <.job_status :if={!@accepted[job.id]} status={job.status} words={wait_words(job)} />
            <span
              :if={@waits[job.id]}
              id={"job-#{job.id}-waiting"}
              class="block text-sm/[1.4] text-ink-2 [overflow-wrap:anywhere]"
            >
              {@waits[job.id]}
            </span>
          </span>
          <span class="shrink-0 font-mono text-ink-2">{Format.counted(job.turns, "turn")}</span>
          <span class="ticket-job-spent" title={Format.exact(job.usage)}>
            {Format.spent(job.usage)}
          </span>
          <span class="shrink-0 font-mono text-ink-3" aria-hidden="true">›</span>
        </.link>
        <.link
          :if={job.kind == :workflow}
          id={"job-row-#{job.id}"}
          navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{job.id}"}
          class="ticket-job"
        >
          <span class="w-8 shrink-0 font-mono">#{job.attempt}</span>
          <span class="ticket-job-main">
            <%!-- The outcome and what it ran out of stay on one line: wrapped, `· turns` sat
                  under `budget_exhausted` as if it were a second fact (UX re-check #19). --%>
            <span class="ticket-job-outcome">
              <.outcome
                :if={job.declared_outcome || job.outcome}
                value={job.declared_outcome || to_string(job.outcome)}
                bucket={job.declared_outcome && bucket(job.outcome)}
              />
              <.job_status :if={is_nil(job.outcome)} status={job.status} words={wait_words(job)} />
              <.ceiling job={job} />
            </span>
            <span id={"job-#{job.id}-harness"} class="ticket-job-harness">
              {Forge.Jobs.harness_line(job, @project)}<span
                :if={start_word(job)}
                id={"job-#{job.id}-start"}
              > · {start_word(job)}</span>
            </span>
            <%!-- Language, not an identifier: sans at body size, and never accent — a
                  machine is being waited on, not the operator. --%>
            <span
              :if={@waits[job.id]}
              id={"job-#{job.id}-waiting"}
              class="block text-sm/[1.4] text-ink-2"
            >
              {@waits[job.id]}
            </span>
          </span>
          <%!-- The figures wrap together, under the outcome, when the two do not fit. --%>
          <span class="ticket-job-figures">
            <span class="shrink-0 font-mono text-ink-2">{Format.counted(job.turns, "turn")}</span>
            <span class="ticket-job-spent" title={Format.exact(job.usage)}>
              {Format.spent(job.usage)}
            </span>
            <span class="shrink-0 font-mono text-ink-3" aria-hidden="true">›</span>
          </span>
        </.link>
      </li>
    </ol>
    """
  end

  # How the attempt began, where it is worth saying: *carried on*, *compacted*, or *fresh* for a
  # later attempt that was begun so (`ForgeWeb.Components.StartSwitch.step_word/1`).
  defp start_word(%{start: nil}), do: nil

  defp start_word(job),
    do: ForgeWeb.Components.StartSwitch.step_word(%{way: job.start, chosen_by: job.start_by})

  # `docs/design/ui.md` § Steps: `$` where an attempt goes, the command and its arguments, the
  # exit status where an outcome goes, the duration where turns and cost go. One an agent invoked
  # is indented beneath it.
  attr :job, :map, required: true
  attr :project, :map, required: true
  attr :ticket, :map, required: true
  attr :wait, :string, default: nil

  def command_row(assigns) do
    command = Jobs.spec(assigns.job).command
    assigns = assign(assigns, name: command["name"], args: command["args"] || [])

    ~H"""
    <.link
      navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@job.id}"}
      id={"command-#{@job.id}"}
      class={["ticket-job", @job.parent_job_id && "pl-8"]}
    >
      <span class="w-8 shrink-0 font-mono text-ink-2" aria-hidden="true">$</span>
      <span class="min-w-0 flex-1">
        <span class="font-mono">
          {@name}<span :if={@args != []} class="text-ink-2">{ForgeCore.Workflow.Command.argv(@args)}</span>
        </span>
        <.exit_status job={@job} />
        <span :if={@wait} id={"job-#{@job.id}-waiting"} class="block text-sm/[1.4] text-ink-2">
          {@wait}
        </span>
      </span>
      <span class="shrink-0 font-mono text-ink-2">{Format.duration(@job)}</span>
      <span class="shrink-0 font-mono text-ink-3" aria-hidden="true">›</span>
    </.link>
    """
  end

  # What waits at the step the ticket is in, in the order a person meets it: why it stuck, a chat
  # step's conversation, the approval pinned above, the merge queue, a human state's documents and
  # the ways forward.
  defp current_step(assigns) do
    ~H"""
    <div class="ticket-current">
      <p :if={@ticket.status == :stuck} id="stuck-reason" class="text-sm/[1.55] text-accent-text">
        {if @stuck_reason,
          do: "Stuck: #{@stuck_reason}. Waiting for you to choose.",
          else: "Stuck, and waiting for you to choose."}
      </p>

      <ForgeWeb.Components.TakeoverBand.moved_branch
        :if={@ticket.status == :stuck and @moved}
        moved={@moved}
        me={@current_scope.user.id}
        addresses={@addresses}
      />

      <%!-- A chat step: this step is a conversation, and Accept is how it ends. --%>
      <div :if={@step} id="step-card" class="flex flex-col gap-3">
        <p class="min-w-0 break-words text-sm">
          This step is a conversation.
          <.link navigate={~p"/chats/#{@step.chat.id}"} class="text-link hover:underline">
            Talk to the agent ›
          </.link>
        </p>
        <p
          :if={@waits[@step.chat.id]}
          id="step-waiting-reason"
          class="min-w-0 text-sm text-ink-2 [overflow-wrap:anywhere]"
        >
          {@waits[@step.chat.id]}
        </p>
        <StepAccept.status step={@step} />
      </div>

      <%!-- The approval itself is the bar at the foot, on every view: read Changes or Docs and
            decide from where you are (`docs/design/ui.md` § The way forward). --%>
      <p :if={@ticket.pending_transition} id="approval-pinned" class="text-sm/[1.55] text-ink-2">
        Waiting on your approval of {Enum.map_join(
          @decision.pins,
          ", ",
          &"#{&1.name} v#{&1.version}"
        )}. Approve or send it back from the bar below.
      </p>

      <%!-- Where the approval stood: approving a queueing edge puts the ticket in line, and the
            card says so instead of offering to approve what is approved. --%>
      <.merge_queue_card :if={@queue} ticket={@ticket} place={@queue} />
      <Actions.refused id="take-out-refusal" refusal={@refusal} at={["take-out"]} />

      <%!-- A human state's documents, above its ways forward: the person deciding where the
            ticket goes next is the one the next job needs to hear from. --%>
      <div
        :if={!@ticket.pending_transition and @writable != []}
        id="writable"
        class="flex flex-col gap-6"
      >
        <.document_editor
          :for={{name, latest} <- @writable}
          ticket={@ticket}
          name={name}
          latest={latest}
          drafts={@drafts}
          project={@project.name}
        />
      </div>
      <%!-- Outside the editors: a Save refused because an approval arrived meanwhile finds them
            gone after the reload, and the refusal must still be drawn. --%>
      <Actions.refused id="write-refusal" refusal={@refusal} at={["write_document"]} />
    </div>
    """
  end

  @doc """
  The ticket's text at the head of Steps, and a release's note: the latest `ticket` version drawn as
  a document (`ForgeWeb.FileType.render_document/3`'s `:typed`) in the block Docs draws a row's
  body in, **cut to twelve lines with a control to show the rest** (`docs/design/ui.md` § Steps).

  The server draws it cut, every time, and says nothing of whether it is long or open: the
  `.CutShort` hook measures it and sets `data-long` (offering the control) and the person's press
  sets `data-open`, both in the browser, and `ignore_attributes` keeps them through a patch. So a
  reload starts it cut and nothing is stored.
  """
  attr :text, :any, required: true, doc: "`render_document/3`'s result for the ticket's text"
  attr :class, :any, default: nil

  def ticket_text(assigns) do
    ~H"""
    <section
      id="ticket-text"
      class={["ticket-text", @class]}
      phx-hook=".CutShort"
      phx-mounted={JS.ignore_attributes(["data-open", "data-long"])}
    >
      <div class="work-doc-body">
        <FileType.document_body body={@text} />
        <button type="button" data-cut-toggle class="ticket-text-toggle">
          <span class="ticket-text-more">Show the whole text</span>
          <span class="ticket-text-less">Show less</span>
        </button>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CutShort">
        // Offers the control only when the text is taller than the cut, and opens and closes it. The
        // cut is the stylesheet's (`max-height` on `.doc`, `12lh`), read from there while the text
        // is cut, so this keeps no number of its own; a browser that has no `lh` gives NaN, which
        // is "never long": no control for a cut that is not there. `data-long` and `data-open` are
        // this hook's alone, and the server never renders them (`ignore_attributes` keeps them
        // through a patch).
        export default {
          mounted() {
            this.cap = NaN
            this.measure = () => {
              const doc = this.el.querySelector(".doc")
              if (!doc) return
              const open = this.el.hasAttribute("data-open")
              if (!open) this.cap = parseFloat(getComputedStyle(doc).maxHeight)
              if (Number.isNaN(this.cap)) {
                if (!open) this.el.removeAttribute("data-long")
                return
              }
              this.el.toggleAttribute("data-long", doc.scrollHeight > this.cap + 1)
            }
            this.el.addEventListener("click", (event) => {
              if (!event.target.closest("[data-cut-toggle]")) return
              this.el.toggleAttribute("data-open")
              this.measure()
            })
            // A new version patched in, a width change, a picture arriving: each changes the height.
            this.mutations = new MutationObserver(this.measure)
            this.mutations.observe(this.el, {childList: true, subtree: true, characterData: true})
            this.resizes = new ResizeObserver(this.measure)
            this.resizes.observe(this.el.querySelector(".doc"))
            this.el.addEventListener("load", this.measure, true)
            this.measure()
          },
          destroyed() {
            this.mutations && this.mutations.disconnect()
            this.resizes && this.resizes.disconnect()
          }
        }
      </script>
    </section>
    """
  end

  # The release's note and what has merged since the last one lead its Steps (`21e`).
  attr :release, :map, required: true
  attr :project, :map, required: true
  attr :text, :any, required: true, doc: "the note as `render_document/3` drew it, or nil"

  defp release_lead(assigns) do
    ~H"""
    <section id="release-lead" class="mb-6 flex flex-col gap-4">
      <div :if={@text}>
        <.eyebrow>The note</.eyebrow>
        <.ticket_text text={@text} class="mt-2" />
      </div>
      <div :if={@release.since} id="release-since">
        <.eyebrow>Since {@release.since.version}</.eyebrow>
        <p :if={@release.since.tickets == []} class="mt-2 text-sm text-ink-2">
          Nothing has merged since.
        </p>
        <.link
          :for={t <- @release.since.tickets}
          navigate={~p"/tickets/#{@project.name}/#{t.number}"}
          class="ticket-since-row"
        >
          <span class="font-mono text-ink-3">#{t.number}</span>
          <span class="min-w-0 truncate">{t.title}</span>
        </.link>
      </div>
    </section>
    """
  end

  # There is no chip without a version: approval attaches to an exact version, and a human edit
  # creating v3 does not carry v2's approval. A presentation has no approval slot at all, and
  # neither has an artifact the pinned workflow never approves — see docs/design/ui.md.
  #
  # The chip opens the exact version: a text one expands under the chips, with its bytes one
  # button further (`ForgeWeb.Peek`, ui.md § Reading an artifact), and anything else is a link to
  # them — which is also why it is bordered: a border means you can tap it. A changeset is a commit
  # rather than a file and the controller sends it to the review page, where a diff is rendered.
  attr :id, :string, required: true, doc: "unique on the page with the artifact's name"
  attr :entry, :map, required: true
  attr :project, :string, required: true
  attr :ticket, :map, required: true

  defp artifact_chip(assigns) do
    ~H"""
    <ForgeWeb.Peek.peek
      :if={@entry.latest}
      id={ForgeWeb.Peek.id(@id, @entry.artifact.name)}
      where={ForgeWeb.ArtifactRead.ticket(@project, @ticket)}
      name={@entry.artifact.name}
      version={@entry.latest.version}
      kind={@entry.artifact.kind}
      class={[
        "ticket-chip",
        @entry.artifact.kind == :presentation && "ticket-chip--dashed"
      ]}
    >
      <FileType.file_icon artifact={@entry.artifact} size={:chip} />
      {@entry.artifact.name}
      <span class="text-ink-2">v{@entry.latest.version}</span>
      <span :if={@entry.artifact.kind == :presentation} class="uppercase text-ink-3">
        view only
      </span>
      <span :if={@entry.approvable and @entry.approved} class="text-success">✓ approved</span>
      <span :if={@entry.approvable and not @entry.approved} class="text-accent-text">◇ unapproved</span>
    </ForgeWeb.Peek.peek>
    """
  end

  # -- Activity ------------------------------------------------------------------------------

  @doc """
  Activity (`ui.md` § Activity, `5d`): the current job's stream, newest first and live; what was
  decided and moved on the ticket itself, a rejection with its note; and the earlier jobs, each
  leading to its page.
  """
  def activity(assigns) do
    ~H"""
    <p :if={is_nil(@current)} class="text-sm text-ink-2">No job has run on this ticket.</p>

    <div :if={@current}>
      <.link
        id="activity-job"
        navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@current.id}"}
        class="mb-3 flex min-h-[46px] items-center font-mono text-[12.5px] hover:underline"
      >
        {@current.state} #{@current.attempt} ›
      </.link>
      <%!-- The stream in a bounded box of its own, so that reaching its end loads the next page
            there and does not push *On the ticket* and the earlier jobs away for good
            (`docs/design/ui.md` § Activity). --%>
      <div
        id="activity-pane"
        data-load-root
        class="max-h-[70vh] overflow-y-auto overscroll-contain"
      >
        <WorkScreen.activity
          stream={@activity}
          since={@since}
          heading={WorkScreen.stream_heading(@current, @activity.count)}
          hrefs={WorkScreen.version_hrefs(@docs)}
          transcripts={@transcripts}
        />
      </div>
      <span id="stream-reach" hidden data-activity={ForgeWeb.JobStream.reach_of(@activity)}></span>
    </div>

    <section :if={@events != []} id="ticket-events" class="ticket-section">
      <.eyebrow>On the ticket</.eyebrow>
      <ol class="mt-3 flex flex-col">
        <li :for={event <- @events} id={"ticket-event-#{event.seq}"} class="work-act">
          <div class="work-act-main">
            <span class="work-act-type">{event.type}</span>
            <div class="work-act-detail">
              <%= if event.type in Forge.Queue.Words.types() do %>
                {Forge.Queue.Words.line(event, @current_scope.user.id, @addresses)}
              <% else %>
                {said(event)}
                <span :if={made_by(event, @current_scope.user.id, @addresses)} class="text-ink-2">
                  · {made_by(event, @current_scope.user.id, @addresses)}
                </span>
              <% end %>
              <ForgeWeb.UI.Attach.names
                id={"event-#{event.seq}-attached"}
                files={Map.get(@attached_events, event.seq, [])}
                where={ForgeWeb.ArtifactRead.ticket(@project.name, @ticket)}
                path={
                  &~p"/tickets/#{@project.name}/#{@ticket.number}/artifacts/#{&1.name}/#{&1.version}"
                }
              />
            </div>
          </div>
          <span class="work-act-time">{Calendar.strftime(event.inserted_at, "%m-%d %H:%M")}</span>
        </li>
      </ol>
    </section>

    <section :if={length(@jobs) > 1} id="earlier-jobs" class="ticket-section">
      <.eyebrow>Earlier jobs</.eyebrow>
      <ul class="mt-3 flex flex-col">
        <li :for={job <- @jobs |> Enum.drop(-1) |> Enum.reverse()}>
          <.link
            navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{job.id}"}
            class="ticket-job font-mono"
          >
            <span class="min-w-0 flex-1 truncate">{job.state} #{job.attempt}</span>
            <%!-- Through `Indicators`, like every other row: `ui.md` § The three axes says
                  nothing else may draw a job outcome. --%>
            <span class="shrink-0">
              <.outcome :if={job.outcome} value={to_string(job.outcome)} />
              <.job_status :if={is_nil(job.outcome)} status={job.status} words={wait_words(job)} />
            </span>
            <.ceiling job={job} />
            <span class="shrink-0 text-ink-3" aria-hidden="true">›</span>
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  @doc "What a ticket event says in words: its summary, which for a decision includes the note."
  @spec said(map()) :: String.t()
  def said(event), do: Forge.Events.summary(event)

  # -- the details ---------------------------------------------------------------------------

  @doc """
  The ticket's details, dropped from its title (`ui.md` § The details, `6d`): what it is, what it
  has spent of its allowance, its facts and pin, the notices that are true of it now, what its
  jobs proposed — its actions first, Cancel last.
  """
  def details(assigns) do
    visits = Enum.count(assigns.steps, &(&1[:name] == assigns.ticket.state))

    assigns =
      assign(assigns,
        visits: visits,
        docs_count: Enum.count(assigns.artifacts, &doc?/1)
      )

    ~H"""
    <div id="ticket-details" class="ticket-details">
      <%!-- The actions come first (`docs/design/ui.md` § The details): one row, an action the ticket's
            state does not allow not drawn, and Cancel last. --%>
      <div id="details-actions" class="details-actions">
        <.hold_button ticket={@ticket} />
        <ForgeWeb.Components.TakeoverBand.take_over
          ticket={@ticket}
          running={@running}
          refusal={@refusal}
        />
        <.snooze_button ticket={@ticket} snooze={@snooze} menu={@snooze_menu} />
      </div>

      <div>
        <p class="ticket-details-title">{@ticket.title}</p>
        <p class="ticket-details-sub">
          {@project.name}#{@ticket.number}<span :if={@ticket.ticket_type} id="ticket-type"> · {@ticket.ticket_type}</span>
          · admitted {admitted(@ticket.inserted_at, @now)}
        </p>
        <%!-- Admitted by a clock, not a person's hand: which schedule, the time it was due, and the
              admin whose name it was admitted in. Text, as every word out of a file is. --%>
        <p :if={@scheduled} id="ticket-scheduled" class="ticket-details-sub">
          Admitted by the schedule <span class="font-mono">{@scheduled.name}</span>, due {@scheduled.due}<span :if={
            @scheduled.by
          }>, in {@scheduled.by}'s name</span>.
        </p>
      </div>

      <%!-- A title a member may change in any state, except a release's, which is its version. The
            draft survives a reconnect (`docs/design/ui.md` § A reconnect is not a reload). --%>
      <form
        :if={not Forge.ReleaseTickets.release?(@ticket)}
        id="retitle-form"
        phx-change="draft:change"
        phx-submit="retitle"
        class="ticket-retitle"
      >
        <input type="hidden" name="draft" value="retitle" />
        <input type="hidden" name="ticket" value={@ticket.id} />
        <label class="ticket-retitle-field">
          <span class="ui-field-label">Title</span>
          <input
            type="text"
            name="title"
            class="ui-field-input"
            autocomplete="off"
            value={ForgeWeb.Operator.Drafts.field(@drafts, "retitle", "title", @ticket.title)}
          />
        </label>
        <.button type="submit" variant="outline" size="md">Save title</.button>
      </form>
      <p :if={Forge.ReleaseTickets.release?(@ticket)} id="retitle-why" class="ticket-details-sub">
        A release's title is its version, set by the release itself, so it is not edited here.
      </p>

      <form
        :if={
          @ticket.status in Forge.Tickets.Ticket.open_statuses() and
            (@milestones != [] or @ticket.milestone_id)
        }
        phx-change="set-milestone"
        phx-auto-recover="ignore"
        class="ticket-milestone-form"
      >
        <input type="hidden" name="ticket" value={@ticket.id} />
        <label class="ticket-retitle-field">
          <span class="ui-field-label">Milestone</span>
          <select name="milestone" id="ticket-milestone" class="ui-field-input">
            <option value="" selected={@ticket.milestone_id == nil}>None</option>
            <option :for={m <- @milestones} value={m.id} selected={m.id == @ticket.milestone_id}>
              {m.name}
            </option>
          </select>
        </label>
      </form>

      <form
        :if={@ticket.status in Forge.Tickets.Ticket.open_statuses()}
        phx-change="set-priority"
        phx-auto-recover="ignore"
        class="ticket-milestone-form"
      >
        <input type="hidden" name="ticket" value={@ticket.id} />
        <label class="ticket-retitle-field">
          <span class="ui-field-label">Priority</span>
          <select name="priority" id="ticket-priority" class="ui-field-input">
            <option
              :for={{value, label} <- [{"high", "High"}, {"normal", "Normal"}, {"low", "Low"}]}
              value={value}
              selected={to_string(@ticket.priority) == value}
            >
              {label}
            </option>
          </select>
        </label>
      </form>

      <ForgeWeb.Components.DependsOn.picker
        :if={@ticket.status in Forge.Tickets.Ticket.open_statuses() or @depends != []}
        id="ticket-depends"
        chosen={@depends}
        options={@depends_options}
        add="add-dependency"
        remove="remove-dependency"
        values={%{"ticket" => @ticket.id}}
        disabled={@ticket.status not in Forge.Tickets.Ticket.open_statuses()}
      />

      <p :if={@dependents != []} id="ticket-dependents" class="ticket-details-sub">
        Waited on by <span :for={{d, i} <- Enum.with_index(@dependents)}>
          <.link navigate={~p"/tickets/#{@project.name}/#{d.number}"} class="text-link">
            #{d.number}
          </.link>{if i < length(@dependents) - 1, do: ", "}
        </span>.
      </p>

      <p :if={@origin} id="ticket-origin" class="ticket-details-sub">
        Proposed by
        <.link
          :if={origin_path(@origin, @project)}
          navigate={origin_path(@origin, @project)}
          class="text-link"
        >{origin_words(@origin)}</.link><span :if={!origin_path(@origin, @project)}>{origin_words(
          @origin
        )}</span><span :if={@origin.title}> as “{@origin.title}”</span>.
      </p>

      <div id="ticket-usage">
        <%!-- At zero, said in words with no meter (UX re-check #7). --%>
        <div class="flex items-baseline justify-between font-mono text-[13px]">
          <span title={Format.exact(@ticket.usage)}>
            {Format.spent(@ticket.usage) || "nothing spent yet"}
          </span>
          <span class="text-ink-3">
            {if Format.spent(@ticket.usage), do: "of", else: "allowance"} {Format.allowance(
              @ticket,
              @workflow
            )}
          </span>
        </div>
        <.allowance
          :if={Format.spent(@ticket.usage)}
          ticket={@ticket}
          workflow={@workflow}
          class="ticket-usage-track"
        />
        <p class="mt-2 font-mono text-[12px] text-ink-2">
          {Format.counted(turns(@jobs), "turn")} · {Format.counted(length(@jobs), "job")}
        </p>
        <p
          :if={@ticket.usage_converted}
          id="ticket-usage-converted"
          class="mt-1 font-mono text-[12px] text-ink-3"
        >
          includes figures converted from dollars
        </p>
      </div>

      <.fact_list id="ticket-facts">
        <:fact label="branch">{@ticket.branch}</:fact>
        <:fact label="base">{String.slice(@ticket.base_commit || "", 0, 12)}</:fact>
        <:fact label="workflow">
          {String.slice(@ticket.workflow_commit || "", 0, 12)}<span
            :if={@ticket.workflow_from == :branch}
            id="workflow-from"
            class="text-warning"
          > · from {@ticket.branch}</span>
        </:fact>
        <:fact :if={@queue} label="merge queue">{merge_queue_place(@queue)}</:fact>
        <:fact label="step">{@ticket.state} · visit {max(@visits, 1)}</:fact>
        <%!-- Left out until a figure is reported: `5h — · week —` read as broken text. --%>
        <:fact
          :if={
            ForgeWeb.Capacity.percent(@capacity["five_hour"]) ||
              ForgeWeb.Capacity.percent(@capacity["seven_day"])
          }
          label="usage"
        >
          5h {ForgeWeb.Capacity.shown(@capacity["five_hour"])} · week {ForgeWeb.Capacity.shown(
            @capacity["seven_day"]
          )}
        </:fact>
        <%!-- What the ticket's blobs weigh, from the counter the ticket keeps and never from a walk
              of the store; not drawn until it has been counted. It wraps: `archived · unpacked
              until 27 Jan · 248 MB` is longer than the column on a 375px phone
              (`docs/design/ui.md` § The details). --%>
        <:fact
          :if={ArchiveViews.storage(@ticket.blob_bytes, @archive)}
          label="storage"
          wrap
        >
          {ArchiveViews.storage(@ticket.blob_bytes, @archive)}
        </:fact>
      </.fact_list>

      <%!-- What the ticket holds is Docs' to list: a link says how many and opens it. --%>
      <.link
        :if={@docs_count > 0}
        id="details-docs"
        patch={~p"/tickets/#{@project.name}/#{@ticket.number}?tab=docs"}
        phx-click={JS.push("frame:close")}
        class="details-docs"
      >
        {Format.counted(@docs_count, "document")} ›
      </.link>

      <.workflow_switch ticket={@ticket} refusal={@refusal} />

      <%!-- What was refused when the ticket's own change to its workflow could not be applied: the
            ticket is stuck on its last good workflow (`own-workflow.md` § A change that cannot be
            applied). Its reason is the validator's words or a secret's name, so text and never
            markup, cut here and whole behind a tap. --%>
      <.refused_change :if={@refused_change} stop={@refused_change} />

      <%!-- A ticket reads its workflow, prompts and command scripts at its pin for its whole life,
            so a fix that lands on the default branch does not reach it until a person says so
            (`workflow-grammar-v1.md` § Pinning). Said where the pin is, with the way to take it. --%>
      <.pin_drift :if={@drift} drift={@drift} ticket={@ticket} project={@project} />

      <%!-- A merge moved the default branch into conflict with this ticket's changeset: said before
            anybody approves it, with the way down the conflict route — and nothing started until
            it is pressed (`docs/design/ui.md` § The details). --%>
      <div :if={@conflict} id="merge-conflict" class="ticket-notice">
        <p class="text-ink-2">
          {@project.default_branch} no longer merges with this ticket's changeset{since(
            @conflict.cause
          )}:
        </p>
        <ul class="mt-1 flex flex-col gap-0.5 font-mono break-all text-ink-2">
          <li :for={path <- @conflict.paths}>{path}</li>
        </ul>
        <%!-- What happens when the rebase ends `done`, read from the record of approvals now
              (`workflow-grammar-v1.md` § Merging, *What follows the rebase*). --%>
        <p :if={@rebase_outcome} id="rebase-outcome" class="mt-2 text-ink-2">
          {rebase_outcome_sentence(@rebase_outcome)}
        </p>
        <.confirm
          :if={@conflict.send_to}
          id="integrate-ticket"
          label={"Send to #{@conflict.send_to}"}
          act="Send it"
          sentence={
            send_confirm(@conflict.send_to, @workflow, @project.default_branch, @rebase_outcome)
          }
          tone="neutral"
          size="md"
          class="mt-2 items-start"
          phx-click="integrate"
          phx-value-ticket={@ticket.id}
        />
      </div>

      <%!-- What the archive did to the ticket, and the way to put it back for a week
            (`docs/design/storage.md` § Retention and archiving). Said here and on no other view:
            Steps, Changes and Activity look as they do on any done ticket. --%>
      <ArchiveViews.archive_notice
        :if={@archive}
        id="ticket-archive"
        summary={@archive}
        by={@archive_by}
        can_unpack={@can_unpack}
        values={%{"ticket" => @ticket.id}}
        refusal={@refusal}
        now={@now}
      />

      <%!-- The details name what this ticket's jobs proposed and send the decision to the project
            page, where every proposal on the project is in one place. --%>
      <div :if={@proposals != []} id="ticket-proposals">
        <.eyebrow>Proposed here</.eyebrow>
        <ul class="mt-2 flex flex-col gap-1 text-[12.5px] text-ink-2">
          <li :for={p <- @proposals} class="ticket-proposal-row">
            <span class="ticket-proposal-title">{p.title || "(could not be read)"}</span>
            <span class="ticket-proposal-fate">{fate_words(p.fate)}</span>
            <.link
              :if={match?({:admitted, _ticket}, p.fate)}
              navigate={~p"/tickets/#{@project.name}/#{elem(p.fate, 1).number}"}
              class="text-link"
            >
              #{elem(p.fate, 1).number}
            </.link>
            <%!-- An open one is decided in the queue where it is an item, and else in the
                  project's Proposals view. --%>
            <.link
              :if={match?({:open, _}, p.fate)}
              id={"ticket-proposal-open-#{p.artifact.id}"}
              navigate={open_path(p, @project)}
              class="text-link whitespace-nowrap"
            >
              {if match?({:open, %{queued: true}}, p.fate), do: "open ›", else: "read ›"}
            </.link>
          </li>
        </ul>
      </div>

      <.warm_build
        :if={@warm_build}
        warm_build={@warm_build}
        ticket={@ticket}
        project={@project}
        now={@now}
      />

      <.cancel_ticket ticket={@ticket} archive={@archive} now={@now} />
      <%!-- What the details' own buttons were refused, in the panel they were pressed in. --%>
      <Actions.refused
        id="details-refusal"
        refusal={@refusal}
        at={
          ~w(repin integrate cancel-ticket restore-ticket hold-ticket retitle set-milestone set-priority add-dependency remove-dependency clear-warm-build workflow-edits)
        }
      />
    </div>
    """
  end

  attr :warm_build, :map, required: true
  attr :ticket, :map, required: true
  attr :project, :map, required: true
  attr :now, :any, required: true

  # The warm build of a ticket whose workflow has a command that keeps one: **every kept copy, one
  # row per machine**, the one the next command starts from first, and the sentence that there is
  # none when no machine has one, and Clear (`docs/design/ui.md` § The details). Each row opens the
  # explorer. Every value that is not ours is text, cut with an ellipsis at the fact's width
  # (`.ui-fact-value` does not wrap, so the `break-all` below only holds where it is not that): a
  # machine and a command's arguments are as long as somebody made them.
  defp warm_build(assigns) do
    ~H"""
    <div id="ticket-warm-build" class="min-w-0">
      <.eyebrow>Warm build</.eyebrow>
      <p
        :if={@warm_build.copies == []}
        id="warm-build-none"
        class="mt-2 text-[12.5px] break-words text-ink-3"
      >
        {ForgeCore.WarmBuild.no_copy_sentence()}
      </p>
      <div :if={@warm_build.copies != []} id="warm-build-copies" class="min-w-0">
        <div
          :for={copy <- @warm_build.copies}
          id={"warm-build-copy-#{copy.id}"}
          class="warm-build-copy"
          data-next={copy.next && "true"}
          data-cleared={copy.cleared && "true"}
        >
          <p :if={copy.next || copy.cleared} class="warm-build-mark">
            <span :if={copy.next} id={"warm-build-next-#{copy.id}"}>▸ next command starts here</span>
            <span :if={copy.cleared} id={"warm-build-cleared-#{copy.id}"} class="text-ink-3">
              cleared
            </span>
          </p>
          <.fact_list dense>
            <:fact label="size">{ForgeWeb.Blob.size_label(copy.size || 0)}</:fact>
            <:fact label="machine">
              <span id={"warm-build-machine-#{copy.id}"} class="min-w-0 break-all">
                {copy.machine}
              </span>
            </:fact>
            <:fact label="command">
              <span id={"warm-build-command-#{copy.id}"} class="min-w-0 break-all">
                {copy.command} {ForgeCore.Workflow.Command.argv(copy.args)}
              </span>
            </:fact>
            <:fact label="commit">
              <span class="break-all">{copy.commit}</span>
            </:fact>
            <:fact label="kept">{Format.ago_phrase(copy.at, @now)}</:fact>
          </.fact_list>
          <.link
            id={"warm-build-explore-#{copy.id}"}
            navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/builds/#{copy.id}"}
            class="warm-build-explore"
          >
            Explore ›
          </.link>
        </div>
        <.confirm
          :if={Enum.any?(@warm_build.copies, &(not &1.cleared))}
          id="clear-warm-build"
          label="Clear"
          act="Clear it"
          sentence="Clear this ticket's warm build? Its next command starts from a clean tree and builds everything again."
          tone="neutral"
          size="md"
          class="mt-2 items-start"
          phx-click="clear-warm-build"
          phx-value-ticket={@ticket.id}
        />
      </div>
    </div>
    """
  end

  attr :ticket, :map, required: true
  attr :refusal, :any, default: nil

  # The switch that lets the ticket's own jobs and chats change its workflow
  # (`docs/design/own-workflow.md` § The switch, `ui.md` § The details): one tap, no confirm, drawn as
  # the credential auto switch is. A refusal is said under it, in the panel it was pressed in.
  defp workflow_switch(assigns) do
    assigns = assign(assigns, :line, workflow_switch_line(assigns.ticket))

    ~H"""
    <div id="workflow-edits-panel" class="ticket-workflow-switch">
      <button
        :if={@ticket.status in Forge.Tickets.Ticket.open_statuses()}
        type="button"
        role="switch"
        id="workflow-edits"
        aria-checked={to_string(@ticket.workflow_edits)}
        phx-click="workflow-edits"
        phx-value-ticket={@ticket.id}
        phx-value-on={to_string(!@ticket.workflow_edits)}
        class="credential-auto"
      >
        <span>Its jobs and chats may change its workflow</span>
        <span class="credential-switch" aria-hidden="true" />
      </button>
      <p :if={!(@ticket.status in Forge.Tickets.Ticket.open_statuses())} id="workflow-edits-state">
        Its jobs and chats {if @ticket.workflow_edits, do: "could", else: "could not"} change its workflow.
      </p>
      <p id="workflow-edits-line" class="mt-1 text-[12.5px] text-ink-3">{@line}</p>
      <Actions.refused id="workflow-edits-refusal" refusal={@refusal} at={~w(workflow-edits)} />
    </div>
    """
  end

  @doc false
  @spec workflow_switch_line(map()) :: String.t()
  def workflow_switch_line(%{workflow_edits: true, workflow_from: from, branch: branch}) do
    "What they change under .forge/ on #{branch} applies before its next step." <>
      if(from == :branch,
        do: " Merging into the default branch waits for a person's approval.",
        else: ""
      )
  end

  def workflow_switch_line(%{workflow_edits: false, workflow_from: :branch}) do
    "What is changed under .forge/ is no longer applied. Merging into the default branch still " <>
      "waits for a person's approval until the ticket is re-pinned from the default branch."
  end

  def workflow_switch_line(%{workflow_edits: false, branch: branch}) do
    "When on, what its jobs and chats change under .forge/ on #{branch} applies before its next step."
  end

  attr :refused, :map, required: true

  @doc """
  What a job was told when its push was refused for changing `.forge/` with the ticket's switch off:
  the paths, at most 30 and each cut at 120 characters, then how many more
  (`docs/design/own-workflow.md` § The push rule). Paths are a job's own words: text, never markup.
  """
  def push_refused(assigns) do
    paths = Enum.take(assigns.refused["paths"] || [], 30)
    count = assigns.refused["count"] || length(paths)

    assigns =
      assign(assigns,
        paths: Enum.map(paths, &String.slice(&1, 0, 120)),
        more: max(count - length(paths), 0)
      )

    ~H"""
    <div id="push-refused" class="ticket-notice">
      <p class="text-ink-2">
        Its push was refused: it changed what is under .forge/ while the ticket's workflow could not
        be changed, and this run's work was lost.
      </p>
      <ul class="mt-1 flex flex-col gap-0.5 font-mono break-all text-ink-2">
        <li :for={path <- @paths}>{path}</li>
      </ul>
      <p :if={@more > 0} id="push-refused-more" class="mt-1 text-ink-3">and {@more} more</p>
    </div>
    """
  end

  attr :stop, :map, required: true

  defp refused_change(assigns) do
    why = assigns.stop["why"] || ""
    assigns = assign(assigns, why: why, cut: String.length(why) > 300)

    ~H"""
    <div id="workflow-refused" class="ticket-notice">
      <p class="text-ink-2">
        A change to its workflow, read at <span class="font-mono">{String.slice(@stop["commit"] || "", 0, 12)}</span>, was not applied:
      </p>
      <p id="workflow-refused-why" class="mt-1 break-words text-ink-2">
        {String.slice(@why, 0, 300)}{if @cut, do: "…"}
      </p>
      <details :if={@cut} id="workflow-refused-whole" class="mt-1">
        <summary class="cursor-pointer text-link">The whole of it</summary>
        <p class="mt-1 break-words whitespace-pre-wrap text-ink-2">{@why}</p>
      </details>
      <p :if={@stop["stays_on"]} class="mt-1 text-ink-2">
        It stays on <span class="font-mono">{String.slice(@stop["stays_on"], 0, 12)}</span>. Run the
        step again, or merge a repair into the ticket's branch, and it is tried again.
      </p>
    </div>
    """
  end

  @doc """
  The word the top bar leads the subline with on every view of a ticket whose pin was read from its
  own branch, in the warning ink: that ticket's merge waits for a person whatever its workflow says
  (`docs/design/own-workflow.md` § What a person sees). Nil for any other.
  """
  @spec own_workflow_lead(map() | nil) :: String.t() | nil
  def own_workflow_lead(%{workflow_from: :branch}), do: "own workflow"
  def own_workflow_lead(_ticket), do: nil

  attr :drift, :map, required: true
  attr :ticket, :map, required: true
  attr :project, :map, required: true

  defp pin_drift(assigns) do
    assigns =
      assign(
        assigns,
        :same_refusal,
        Forge.Update.file_refusal?(get_in(assigns.drift, [:skipped, :code]))
      )

    ~H"""
    <div id="pin-drift" class="ticket-notice">
      <p class="text-ink-2">
        {@drift.branch || @project.default_branch} has changed what this ticket runs since it was pinned:
      </p>
      <ul class="mt-1 flex flex-col gap-0.5 font-mono break-all text-ink-2">
        <li :for={path <- @drift.paths}>{path}</li>
      </ul>
      <%!-- An update step that left the pin where it was says why; where the reason is the file's, a
            Re-pin by hand meets the same refusal (`workflow-grammar-v1.md` § Bringing the branch up
            to date). Where it is the step's — no such state there, or not a step — a hand re-pin asks
            only that the ticket's own state exist there, so nothing is promised. --%>
      <p :if={@drift[:skipped]} id="pin-drift-skipped" class="mt-1 break-words text-ink-2">
        The update step did not re-pin it: {String.slice(@drift.skipped.reason, 0, 300)}.{if @same_refusal,
          do: " Re-pinning by hand would meet the same refusal."}
      </p>
      <.repin :if={@ticket.status in Forge.Tickets.Ticket.open_statuses()} {assigns} />
    </div>
    """
  end

  attr :ticket, :map, required: true

  defp hold_button(assigns) do
    ~H"""
    <.button
      :if={@ticket.status in Forge.Tickets.Ticket.open_statuses() and @ticket.held_at == nil}
      id="hold-ticket"
      type="button"
      variant="outline"
      size="md"
      phx-click="hold-ticket"
      phx-value-ticket={@ticket.id}
    >
      Put on hold
    </.button>
    """
  end

  attr :ticket, :map, required: true

  attr :snooze, :map,
    default: nil,
    doc: "`TicketLive`'s read of the viewer's snoozes of this ticket"

  attr :menu, :any, default: nil, doc: "the open snooze menu (`ForgeWeb.Snoozing`), or nil"

  # Shown only while something on the ticket waits on the viewer and is not snoozed by them, and not
  # on a held ticket, whose hold outranks it. The same times as Later, without *Skip for this pass*;
  # the menu drops below its button, the row being at the panel's head.
  defp snooze_button(assigns) do
    assigns =
      assign(assigns,
        offer: snooze_offered?(assigns.snooze, assigns.ticket),
        open: match?(%{scope: :ticket}, assigns.menu)
      )

    ~H"""
    <ForgeWeb.Components.Snooze.anchor
      :if={@offer}
      id="ticket-snooze"
      open={@open}
      skip={false}
      down
      ticket={@ticket.id}
      picking={@open and @menu.picking}
      at={(@open && @menu.at) || ""}
      refusal={(@open && @menu.refusal) || nil}
      last={@snooze.last}
      label="Snooze"
      mark=" ▴"
      variant="outline"
      size="md"
    />
    <ForgeWeb.Components.Snooze.form
      :if={@offer}
      id="ticket-snooze"
      open={@open}
      ticket={@ticket.id}
      picking={@open and @menu.picking}
    />
    """
  end

  attr :ticket, :map, required: true

  attr :archive, :map,
    default: nil,
    doc: "`Forge.Archiving.summary/1`: Restore of a packed ticket unpacks it"

  attr :now, :any, default: nil

  # Cancelling is rare and undoable, so it is the last thing in the details, in red, rather than
  # among the ways forward: `workflow-grammar-v1.md` § Cancelling a ticket.
  defp cancel_ticket(assigns) do
    ~H"""
    <.confirm
      :if={@ticket.status in Forge.Tickets.Ticket.open_statuses()}
      id="cancel-ticket"
      label="Cancel ticket"
      act="Cancel it"
      sentence="Cancel this ticket? Its jobs stop and it is hidden everywhere but this page, where Restore brings it back."
      size="lg"
      fill
      phx-click="cancel-ticket"
      phx-value-ticket={@ticket.id}
    />
    <div :if={@ticket.status == :cancelled} class="flex flex-col gap-2">
      <p class="text-[12.5px] text-ink-2">
        Cancelled: hidden everywhere but here. Restoring leaves it stuck in {@ticket.state}.
      </p>
      <%!-- Restoring a packed ticket unpacks it first, by the same person: so it asks, in the
            neutral tone and with the dialog's own facts, and a ticket that is not packed is
            restored by one press as it always was (`docs/design/ui.md` § The confirm). --%>
      <.confirm
        :if={packed?(@archive)}
        id="restore-ticket"
        label="Restore"
        act="Restore it"
        sentence={
          ArchiveViews.restore_sentence(
            "Restore this ticket? It will be stuck in #{@ticket.state}.",
            @archive,
            @now
          )
        }
        tone="neutral"
        size="lg"
        fill
        phx-click="restore-ticket"
        phx-value-ticket={@ticket.id}
      />
      <button
        :if={!packed?(@archive)}
        type="button"
        id="restore-ticket"
        phx-click="restore-ticket"
        phx-value-ticket={@ticket.id}
        class="ui-btn ui-btn--secondary ui-btn--lg"
      >
        Restore
      </button>
    </div>
    """
  end

  defp packed?(%{state: :packed}), do: true
  defp packed?(_archive), do: false

  # Re-pinning changes what every later job reads (`workflow-grammar-v1.md` § Pinning): weighty,
  # not destructive, so it is asked in place in the neutral tone.
  defp repin(assigns) do
    assigns = assign(assigns, :head, String.slice(assigns.drift.head, 0, 12))

    ~H"""
    <.confirm
      id="repin-ticket"
      label={"Re-pin at #{@head}"}
      act="Re-pin it"
      sentence={"Re-pin at #{@head}? Every job from now on reads the workflow, its prompts and its command scripts from there."}
      tone="neutral"
      size="md"
      class="mt-2 items-start"
      phx-click="repin"
      phx-value-ticket={@ticket.id}
    />
    """
  end

  # -- a pin that cannot be built ------------------------------------------------------------

  @doc """
  Steps for a ticket whose pin cannot be built (`ui.md` § Steps): said once, in plain words, with
  the way on — neither Re-pin nor Cancel reads the pin (`workflow-grammar-v1.md` § Pinning) — then
  its documents and its history.
  """
  def unreadable(assigns) do
    ~H"""
    <section id="unreadable-pin">
      <.notice tone="danger" title="Cannot be read">
        The workflow this ticket was pinned to can no longer be read, so its steps cannot be
        shown and it cannot move on. Its documents and history are below.
      </.notice>
      <details class="mt-2 text-[12.5px]">
        <summary class="flex min-h-[46px] cursor-pointer items-center text-ink-2">
          What stopped it
        </summary>
        <pre class="overflow-x-auto font-mono whitespace-pre-wrap text-ink-2">{ForgeCore.Error.format(@errors)}</pre>
      </details>
      <%!-- Archived tickets are the old ones, and the old ones are those whose pin stops being read:
            the notice and its Unpack are here as well as in the details, which this page has not. --%>
      <ArchiveViews.archive_notice
        :if={@archive}
        id="ticket-archive"
        summary={@archive}
        by={@archive_by}
        can_unpack={@can_unpack}
        values={%{"ticket" => @ticket.id}}
        refusal={@refusal}
        now={@now}
      />
      <div :if={@drift && @ticket.status in Forge.Tickets.Ticket.open_statuses()} id="pin-drift">
        <p class="text-sm/[1.55] text-ink-2">
          {@drift.branch || @project.default_branch} has a workflow it can be pinned to instead.
        </p>
        <.repin {assigns} />
      </div>
      <div class="mt-3 flex flex-col gap-2">
        <.hold_button ticket={@ticket} />
        <.cancel_ticket ticket={@ticket} archive={@archive} now={@now} />
      </div>
      <Actions.refused
        id="unreadable-refusal"
        refusal={@refusal}
        at={~w(repin cancel-ticket restore-ticket unavailable)}
      />
    </section>

    <section id="docs" class="ticket-section">
      <.eyebrow>Documents</.eyebrow>
      <WorkScreen.docs docs={@docs} empty="No job wrote a document on this ticket." />
    </section>

    <section id="history" class="ticket-section">
      <.eyebrow>History</.eyebrow>
      <ol class="mt-3 flex flex-col gap-1 font-mono text-[12.5px]">
        <li :for={event <- @events} class="flex gap-2">
          <span class="shrink-0 text-ink-3">
            {Calendar.strftime(event.inserted_at, "%m-%d %H:%M")}
          </span>
          <span class="block min-w-0 truncate">{event.type}</span>
        </li>
      </ol>
    </section>
    """
  end

  # -- helpers -------------------------------------------------------------------------------

  defp admitted(at, now), do: Format.ago_phrase(at, now)

  defp turns(jobs), do: jobs |> Enum.map(& &1.turns) |> Enum.sum()

  # Which merge put the ticket in conflict, when it was one: one that conflicted already names none.
  defp since(%{"ticket" => number}), do: " since ##{number} merged"
  defp since(%{"chat" => _id}), do: " since a conversation merged"
  defp since(_none), do: ""

  # The confirm says what pressing it spends: a job, when the state it sends to runs one — and
  # which of the two follows the rebase, from the record as it is now.
  defp send_confirm(target, workflow, branch, outcome) do
    case Workflow.state(workflow, target) do
      %Workflow.State{chat: true} ->
        "Send this ticket to #{target}? A conversation opens there, waiting for a person." <>
          rebase_after(outcome)

      %Workflow.State{prompt: prompt} when is_binary(prompt) ->
        "Send this ticket to #{target}? A job starts there to merge #{branch} into its branch, " <>
          "and spends a credential." <> rebase_after(outcome)

      _human ->
        "Send this ticket to #{target}? It waits there for a person." <> rebase_after(outcome)
    end
  end

  defp rebase_after(nil), do: ""
  defp rebase_after(outcome), do: " " <> rebase_outcome_sentence(outcome)

  defp rebase_outcome_sentence(:merge),
    do: "Its changeset is approved, so when the rebase ends done it merges on its own."

  defp rebase_outcome_sentence(:ask),
    do:
      "Its changeset is not approved, so when the rebase ends done it comes back for your approval."

  # What became of a proposal a ticket's jobs wrote, in words.
  defp fate_words({:open, %{queued: true}}), do: "waiting in the queue"
  defp fate_words({:open, %{queued: false}}), do: "waiting in the project's Proposals"
  defp fate_words({:declined, nil}), do: "declined"
  defp fate_words({:declined, comment}), do: "declined: #{comment}"
  defp fate_words({:admitted, _ticket}), do: "became"

  # Where an admitted ticket came from: the conversation or the ticket's job that wrote it.
  defp origin_words(%{kind: :chat, from_ticket: %{number: number}}) when is_integer(number),
    do: "a conversation on ticket ##{number}"

  defp origin_words(%{kind: :chat}), do: "a conversation"

  defp origin_words(%{from_ticket: %{number: number}}) when is_integer(number),
    do: "a job of ticket ##{number}"

  defp origin_words(_origin), do: "a job"

  defp origin_path(%{kind: :chat, job_id: id}, _project), do: ~p"/chats/#{id}"

  defp origin_path(%{from_ticket: %{number: number}}, project) when is_integer(number),
    do: ~p"/tickets/#{project.name}/#{number}"

  defp origin_path(_origin, _project), do: nil

  defp open_path(%{fate: {:open, %{queued: true}}, artifact: artifact}, _project),
    do: ~p"/?#{[item: "proposal-" <> artifact.id]}"

  defp open_path(%{version: version}, project),
    do: ~p"/projects/#{project.name}?#{[view: "proposals", read: version.id]}"

  @doc """
  How much of its allowance a ticket has spent, as a meter (the details, `6d`, and Changes' Usage):
  a usage line's tones (`ForgeWeb.UI.Navigation.usage_tone/1`) — quiet ink under 80 %, warning
  from 80, danger from 95 — and **never amber** (`docs/design/ui.md` § Colour), because a spent
  allowance waits on nobody. `class` sizes the track.
  """
  attr :ticket, :map, required: true
  attr :workflow, :map, required: true
  attr :class, :string, required: true

  def allowance(assigns) do
    assigns = assign(assigns, :percent, allowance_percent(assigns.ticket, assigns.workflow))

    ~H"""
    <span class={@class} aria-hidden="true"><span
      class={["ui-usage-fill", "ui-usage-fill--#{usage_tone(@percent)}"]}
      style={"width: #{@percent}%"}
    /></span>
    """
  end

  defp allowance_percent(ticket, workflow) do
    cap = workflow.limits.ticket_tokens

    if is_number(cap) and cap > 0 do
      cap = Forge.Spend.ticket_cap(ticket, workflow)

      ticket.usage
      |> Kernel./(cap)
      |> Kernel.*(100)
      |> min(100)
      |> round()
    else
      0
    end
  end
end
