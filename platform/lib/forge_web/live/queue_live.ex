defmodule ForgeWeb.QueueLive do
  @moduledoc """
  The home screen: everything waiting on you, **one item per screen, oldest first**, in a pass
  that ends somewhere definite (`docs/design/ui.md` § The queue).

  An item is **one interruption, not one question**: a job that stops inside a document
  typically stops with several questions, and one item per question would turn three decisions
  into twenty with identical timestamps. `Forge.Queue` keeps its per-question shape, because the
  JSON API and the CLI are built on it; the grouping is this page's presentation.

  Each item is drawn in the same order: an eyebrow naming its kind with its age, the sentence
  saying what is asked, the ticket's context — its track, its facts and what happened since this
  person last opened it — what is particular to its kind, and at the foot **Later** and its way
  on. Questions put what the agent said before the context, since it is what they are about.
  **Every item about a ticket shows the ticket's past** after the context — a line per step, one of
  which opens in place, and the loops that have fired (`ForgeWeb.QueuePast`, `Forge.Tickets.Past`).

  **An approval is taken here, by the page's one decision** (ticket 107): the item's foot bar is
  Later, **Other ways ▴** and the forward button (*Approve and merge*, *Approve, go to planning*),
  and its sheet is the ticket's own — approve, or send back with the note it needs
  (`ForgeWeb.Operator.Decision`, through `Forge.Operator`, which asks for the person's standing as it
  is when pressed). **A transition that approves or merges is still not a way here**: a stuck
  ticket or one resting in a human state shows it as a link to the ticket, beside what it approves
  (`Forge.Engine.decision_edge?/2`), and the queue refuses it in words if it is sent anyway. A
  document's questions are answered in the question card, and a stuck ticket's ways forward are
  the bar's and its sheet's (`ForgeWeb.WayForward`, `docs/design/ui.md` § The way forward).
  Deciding moves the pass on in place, without a navigation (`ForgeWeb.QueuePass` holds the
  pass's rules).

  The whole queue is the **All** sheet on a phone and the list column from 768px — every item in
  the pass's order, decided ones dimmed with `✓` — and beneath the items, **Snoozed** (what the
  person put off themselves, each with its time and a Bring back, `docs/design/ui.md` § Snoozing) and
  three groups that wait on nobody and count towards nothing: **Not waiting on you**, the questions agents did not stop
  for (`docs/design/ui.md` § Not waiting on you), **Open tickets**, every open ticket that is
  not on hold and has nothing waiting on a person, each drawn as the project's Tickets list draws
  it (`ForgeWeb.ProjectTickets`, § A job waiting for a machine), read from `Queue.open_tickets/2`
  rather than `Queue.items/1`, and **On hold**, last, the tickets on hold that have a decision
  waiting, drawn the same way with the latest line naming what waits and read from `Queue.held/1`
  (a held ticket's decisions are not items: they are decided on its own page). A ticket the spend
  cap holds is in *Open tickets*, `paused · spend`: never an item, never counted, never pushed
  (`docs/design/capacity.md`). **Where they are drawn depends on
  the width**: from 1440px in the list column under the decisions, below it once, after the end of
  the pass, and only when no item is on screen (`queue.css`). An assumption asked in the same document as a blocking question is in that
  document's card instead, optional (§ The question card).
  """

  use ForgeWeb, :live_view

  import ForgeWeb.Operator.QuestionForm, only: [question_form: 1, split_pane: 1]
  import ForgeWeb.Components.Snooze, only: [back_at: 1]
  import ForgeWeb.QueueItems, only: [noun: 2]

  alias Forge.{Artifacts, Engine, Events, Jobs, Projects, Queue, Tickets}
  alias Forge.Tickets.{Doing, Past, Views}
  alias ForgeCore.Workflow

  alias ForgeWeb.Components.{Access, GrantSheet, Snooze}

  alias ForgeWeb.{
    Diff,
    Format,
    Granting,
    ProjectTickets,
    PushEvents,
    QueueItems,
    QueuePass,
    QueuePast,
    Snoozing,
    Topology,
    WayForward,
    WorkflowMap
  }

  alias ForgeWeb.Operator.{Actions, Admission}
  alias ForgeWeb.Operator.Drafts
  alias ForgeWeb.Operator.QuestionForm

  # How much of what happened since the last look the context draws: the newest, so a ticket not
  # opened in a month is not read whole.
  @since 8

  @impl true
  # No subscription of its own: every ticket change is announced to the frame's queue topic too
  # (`Forge.Events.notify/1`), which the frame filters by the viewer's projects and throttles,
  # and the frame reloads this page on it (`ForgeWeb.Frame.follow/3`) — one read of the queue
  # per change, not one for the frame and another per ticket change.
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> PushEvents.init()
     |> assign(
       page_title: "Queue",
       forms: QuestionForm.init(),
       refusal: nil,
       drafts: Drafts.init(),
       # The key of the proposal whose reason box is open, or nil.
       declining: nil,
       opened: nil,
       pass: nil,
       snooze_menu: Snoozing.init(),
       # The Snoozed group (`docs/design/ui.md` § Snoozing): what this person has snoozed, read with
       # the queue and never part of the pass, and the refusal a Bring back is told in words.
       snoozed: [],
       bring_refusal: nil,
       # The references of the proposals waiting, in the queue's order: what *Proposal · i of n*
       # counts, and what "all N proposals" snoozes.
       proposal_refs: []
     )
     |> ForgeWeb.Operator.Decision.init()
     |> Granting.init()
     # The queue button's signals reload this page too, so its count moves with the button's —
     # and is the button's, read once (`ForgeWeb.Frame.follow/3`).
     |> ForgeWeb.Frame.follow(&load/1, & &1.assigns.decisions)
     |> load()}
  end

  # `?item=` is where *All*, the list column and *Back to it* lead: the pass shows that item, or
  # with `end` the end. A patch, so the sheet closes as on any other link and nothing remounts.
  @impl true
  def handle_params(%{"item" => key}, _uri, socket) when is_binary(key) do
    pass =
      case Enum.find(socket.assigns.snoozed, &(&1.key == key)) do
        # A snoozed item opened from the Snoozed group: drawn, and in no place of the pass.
        %{} = item -> QueuePass.aside(socket.assigns.pass, item, key)
        nil -> QueuePass.jump(socket.assigns.pass, key)
      end

    {:noreply, socket |> assign(pass: pass, snooze_menu: nil, bring_refusal: nil) |> detail()}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # The decisions are grouped and counted; the assumptions are the digest, in the order
  # `Forge.Queue` gives them, and count towards nothing — see docs/design/ui.md § Not waiting on
  # you. An assumption asked in the same document as a blocking question joins that question's
  # card instead, optional, because it was asked in the same breath (§ The question card).
  defp load(socket) do
    user = socket.assigns.current_scope.user

    # What is awake is the pass and every count; what this person snoozed is read with it and set
    # apart (`Forge.Queue.read/2`), and never counted.
    read = Queue.read(user)
    queue = read.items
    accounts = Queue.awake_accounts(read.accounts)
    named = user |> Projects.list() |> Map.new(&{&1.id, &1.name})
    {waiting, assumed} = queue |> named_projects() |> Enum.split_with(&Queue.waiting?/1)

    {joined, assumed} =
      waiting
      |> Enum.filter(&(&1.kind == :question))
      |> QuestionForm.join_assumed(assumed, & &1.question.artifact_version_id)

    items =
      (waiting ++ joined ++ accounts_item(accounts))
      |> QueueItems.group()
      |> Enum.map(&decorate/1)

    # A snoozed document's assumptions go with it, and are not in *Not waiting on you* either.
    snoozed_waiting = read.snoozed |> named_projects() |> Enum.filter(&Queue.waiting?/1)

    {joined_asleep, digest} =
      snoozed_waiting
      |> Enum.filter(&(&1.kind == :question))
      |> QuestionForm.join_assumed(assumed, & &1.question.artifact_version_id)

    snoozed =
      (snoozed_waiting ++ joined_asleep ++ snoozed_accounts(read.accounts))
      |> QueueItems.group()
      |> Enum.map(&decorate/1)

    pass =
      case socket.assigns.pass do
        nil -> QueuePass.new(items, & &1.key)
        pass -> QueuePass.merge(pass, items, snoozed, & &1.key)
      end

    # Open tickets leaves out a ticket with anything waiting on a person, snoozed or not: a snooze
    # does not make a ticket one that waits on nobody.
    {open, held} =
      quiet_rows(user, queue ++ Enum.map(read.snoozed, &Map.delete(&1, :snooze)))

    socket
    |> assign(
      proposal_refs: for(%{kind: :proposal, ref: ref} <- items, do: ref),
      pass: pass,
      snoozed: snoozed,
      digest: digest,
      open: open,
      held: held,
      projects: named,
      # The queue button's count, computed by the same function over the same reads
      # (`Forge.Queue.count/2`): an item decided in this pass is no longer waiting once it is read
      # again, so it is not counted, and one decided elsewhere is not either.
      decisions: Queue.count(queue, accounts),
      now: DateTime.utc_now()
    )
    |> detail()
  end

  # Open tickets and On hold, drawn as the project's Tickets list draws them: the same rows, from the
  # same reads (`Forge.Tickets.Doing.facts/2`, once over both lists), over every project the viewer
  # is in. `items` is the queue just read, so a ticket is never both an item and a row; a held
  # ticket is never one at all, and its row's latest line names what waits on it.
  defp quiet_rows(user, items) do
    tickets = Queue.open_tickets(user, items)
    held = Queue.held(user)
    held_tickets = Enum.map(held, &elem(&1, 0))
    facts = Doing.facts(tickets ++ held_tickets)
    now = DateTime.utc_now()

    open = ProjectTickets.rows(tickets, Map.merge(facts, %{items: items, now: now}))

    held_rows =
      ProjectTickets.rows(
        held_tickets,
        Map.merge(facts, %{
          items: [],
          held: Map.new(held, fn {t, held} -> {t.id, held} end),
          now: now
        })
      )

    {open, held_rows}
  end

  # The accounts waiting on a node admin, as one item (UX pass, A23): they are counted as decisions
  # on the queue button, so the queue lists them where the count says they are, and its way on is
  # the Accounts page, where each is decided. Waiting since the oldest of them signed up.
  defp snoozed_accounts(%{snooze: nil}), do: []
  defp snoozed_accounts(%{count: count, snooze: snooze}), do: accounts_item(count, snooze)

  defp accounts_item(count, snooze \\ nil)
  defp accounts_item(0, _snooze), do: []

  defp accounts_item(count, snooze) do
    oldest = List.first(Forge.Accounts.list_pending_users())

    [
      %{
        kind: :accounts,
        ref: Queue.accounts_ref(),
        ticket: nil,
        project: nil,
        count: count,
        since: (oldest && oldest.inserted_at) || DateTime.utc_now(:second),
        detail: %{}
      }
      |> then(&if(snooze, do: Map.put(&1, :snooze, snooze), else: &1))
    ]
  end

  # Every list this page draws takes the project as its name; the item on screen reads the
  # project's struct again where it needs one.
  defp named_projects(items), do: Enum.map(items, &Map.put(&1, :project, &1.project.name))

  @changeset Workflow.changeset_artifact()

  defp decorate(item) do
    item = item |> Map.put_new(:questions, []) |> Map.put_new(:version, nil)

    item
    |> Map.put(:key, key(item))
    |> Map.put(:track, track(item.ticket))
    |> put_approve()
  end

  # What keeps an item one item across reads of the queue: the version its questions are on, the
  # conversation, or the ticket and the kind it waits as.
  defp key(%{kind: :questions, version: version}), do: "questions-#{version.id}"
  defp key(%{kind: :chat, detail: detail}), do: "chat-#{detail.chat_id}"
  defp key(%{kind: :accounts}), do: "accounts"
  defp key(%{kind: :access, detail: %{request: request}}), do: "access-#{request.id}"
  defp key(%{kind: :schedule, detail: detail}), do: "schedule-#{detail.id}"
  defp key(%{kind: :proposal, detail: detail}), do: "proposal-#{detail.artifact_id}"
  defp key(%{kind: kind, ticket: ticket}), do: "#{kind}-#{ticket.id}"

  # The ticket's workflow as a track — its states in the order it reaches them, the current one
  # amber, the one a pending approval leads to next — or nil: a conversation about a project has
  # no workflow, and a pin that no longer parses has none to read.
  defp track(nil), do: nil

  defp track(ticket) do
    case Tickets.parsed_workflow(ticket) do
      {:ok, workflow} ->
        steps = Topology.order(workflow)

        %{
          steps: steps,
          current: Enum.find_index(steps, &(&1 == ticket.state)) || 0,
          to: pending_to(ticket, steps)
        }

      {:error, _errors} ->
        nil
    end
  end

  defp pending_to(%{pending_transition: %{"to" => to}}, steps),
    do: Enum.find_index(steps, &(&1 == to))

  defp pending_to(_ticket, _steps), do: nil

  # What an approval pins, by name and version, for its link: the decision is on the ticket.
  defp put_approve(%{kind: :approval, ticket: ticket} = item) do
    approve =
      for name <- Engine.awaiting_approval(ticket),
          version = Artifacts.latest(ticket.id, name),
          do: {name, version.version}

    Map.put(item, :approve, approve)
  end

  defp put_approve(item), do: Map.put(item, :approve, [])

  # -- the item on screen ------------------------------------------------------------------------

  # What only the item on screen draws, read for it alone: the ticket's facts, what happened since
  # this person last opened it, its documents, and what its kind needs — a changeset's size and
  # the message the merge will write, what the agent said when it stopped, a stuck ticket's last
  # attempt. Read again on every load, so it is current, and never for the other items.
  #
  # **A step's line opened is the item's**: `opened` is `{item key, step}`, and moving to another
  # item drops it, so a line is never open on an item it was not opened on.
  defp detail(socket) do
    item = QueuePass.current(socket.assigns.pass)

    socket =
      case {item, socket.assigns.opened} do
        {%{key: key}, {key, _step}} -> socket
        _moved -> assign(socket, opened: nil)
      end

    socket
    |> assign(
      item: item,
      detail: item && read_detail(item, socket),
      last_choice: item && last_choice(socket.assigns.current_scope.user, item)
    )
    |> way_state()
  end

  # The way forward's sheet belongs to the item it was opened on: another item, or the same ticket
  # in another state, folds it and drops its note and pick (`ForgeWeb.WayForward.key/1`).
  defp way_state(socket) do
    inputs = way_inputs(socket.assigns)
    key = inputs && WayForward.key(inputs)

    # The approval the item waits on, which `ForgeWeb.Operator.Decision` checks a press against and
    # says its refusal in.
    socket =
      assign(socket,
        way_inputs: inputs,
        ticket: inputs && inputs.ticket,
        decision: inputs && inputs[:decision],
        step: inputs && inputs[:step]
      )

    ForgeWeb.Operator.Decision.fold(socket, key)
  end

  # What the bar and sheet are drawn from: an approval, which the queue takes as the ticket's page
  # does (`ForgeWeb.Operator.Ways`), or a stuck ticket or one resting in a human state. The queue
  # offers no jump, and a way that approves or merges is a link to the ticket
  # (`ForgeWeb.WayForward.build/2`, `:queue`).
  defp way_inputs(%{item: %{kind: :approval, ticket: %{}}, detail: %{project: project} = detail}) do
    project
    |> ForgeWeb.Operator.Ways.read(detail.ticket)
    |> Map.merge(%{past: detail[:past]})
  end

  # A step's conversation with nothing left to answer: its Accept is the forward way, taken as it
  # is on the conversation's own page (`ForgeWeb.Operator.Decision`, which reads `step`). With
  # questions open the item is the question card, whose Send is the one primary button.
  defp way_inputs(%{
         item: %{kind: :chat, ticket: %{} = ticket, detail: %{chat_id: chat_id, questions: []}},
         detail: %{project: project} = detail
       }) do
    chat = Jobs.get!(chat_id)

    if Jobs.Job.step?(chat) do
      step = Forge.Steps.view(ticket, chat)

      project
      |> ForgeWeb.Operator.Ways.read(ticket)
      |> Map.merge(%{decision: ForgeWeb.Operator.Decision.step(step, []), step: step})
      |> Map.put(:past, detail[:past])
    end
  end

  defp way_inputs(%{item: %{kind: kind, ticket: %{} = ticket} = item, detail: detail})
       when kind in [:stuck, :review] and is_map(detail) do
    %{
      ticket: ticket,
      workflow: detail[:workflow],
      transitions: item.detail[:transitions] || [],
      retry: item.detail[:retry] == true,
      extend: item.detail[:extend],
      room: item.detail[:room],
      starts: item.detail[:starts],
      human_state: kind == :review,
      # A branch that moved under a job: its ways out are rows of the sheet, as on the ticket's page.
      moved: detail[:moved],
      past: detail[:past],
      ticket_path: ~p"/tickets/#{item.project}/#{ticket.number}"
    }
  end

  defp way_inputs(_assigns), do: nil

  # The choice last made for this item, offered first the next time (`docs/design/ui.md` § Snoozing).
  defp last_choice(user, %{ref: ref}),
    do: user |> Forge.Queue.Snoozes.last_choices([ref]) |> Map.get(ref)

  # What a proposal's sorting needs, read for the item on screen alone: the project's ordinary
  # types (asked only when there are several), its open milestones, and the tickets it may be made
  # to wait on, with which of those are open (what stops *Start now*).
  defp read_detail(%{kind: :proposal, project: name}, _socket) do
    project = Projects.by_name(name)

    %{
      project: project,
      types: Admission.choosable(Tickets.types(project)),
      milestones:
        Enum.filter(Forge.Milestones.list(project.id), &Forge.Milestones.Milestone.open?/1),
      options: Forge.Tickets.Dependencies.options(project.id)
    }
  end

  defp read_detail(%{ticket: nil}, _socket), do: %{}

  defp read_detail(%{ticket: stale} = item, socket) do
    user = socket.assigns.current_scope.user
    ticket = Tickets.get!(stale.id)
    project = Projects.get!(ticket.project_id)
    jobs = Jobs.for_ticket(ticket.id)
    looked = user |> Views.since([ticket.id]) |> Map.get(ticket.id)

    workflow =
      case Tickets.parsed_workflow(ticket) do
        {:ok, workflow} -> workflow
        {:error, _errors} -> nil
      end

    artifacts = Artifacts.list(ticket.id)
    past = Past.steps(ticket, workflow, jobs)

    %{
      ticket: ticket,
      project: project,
      workflow: workflow,
      facts: facts(ticket, jobs),
      looked: looked,
      since: Views.events_since(ticket.id, looked, @since),
      documents: documents(ticket, artifacts),
      # The ticket's pages, and the one its human state asks to be opened, if any
      # (`docs/design/ui.md` § The queue).
      pages: ForgeWeb.PageViews.links(page_where(project, ticket)),
      opens: opens(project, ticket, workflow),
      presented: presented?(ticket, artifacts),
      past: past,
      loops: Past.loops(ticket, workflow)
    }
    |> Map.merge(opened(item, ticket, past, socket.assigns.opened))
    |> Map.merge(
      kind_detail(item, %{project: project, ticket: ticket, past: past, workflow: workflow})
    )
  end

  # The line that is open, and what its latest run said — read for that one line alone.
  defp opened(item, ticket, past, {key, name}) when key == item.key do
    step = Enum.find(past, &(&1.name == name and QueuePast.openable?(&1, item)))
    run = step && Past.latest_run(ticket, step)
    %{opened: run && name, run: run}
  end

  defp opened(_item, _ticket, _past, _opened), do: %{opened: nil, run: nil}

  # Whether the ticket has a presentation with a version: the approval's way on leads to it.
  defp presented?(ticket, artifacts) do
    Enum.any?(artifacts, fn artifact ->
      artifact.kind == :presentation and Artifacts.latest(ticket.id, artifact.name) != nil
    end)
  end

  # Nothing spent is left out rather than drawn as `0 windows`: a fact that says nothing is a
  # token every card carries for no reason (UX pass, A11).
  defp facts(ticket, jobs) do
    spent = Format.spent(ticket.usage)
    jobs = Format.counted(length(jobs), "job")

    [
      "#{ticket.state} · visit #{Tickets.visit(ticket)}",
      if(spent, do: "#{jobs} · #{spent}", else: jobs),
      "admitted " <> Format.ago_phrase(ticket.inserted_at)
    ]
  end

  defp said_ago(at, now), do: Format.ago_phrase(at, now)

  defp page_where(project, ticket), do: %{project: project, ticket: ticket, chat: nil}

  # What a human state names to open while the ticket rests in it: a link when the page has a
  # version, and `href: nil` — drawn as *no version yet* — when it has none.
  defp opens(project, ticket, %Workflow{} = workflow) do
    case Workflow.state(workflow, ticket.state) do
      %{opens: name} when is_binary(name) ->
        ForgeWeb.PageViews.opens(page_where(project, ticket), name)

      _no_page ->
        nil
    end
  end

  defp opens(_project, _ticket, nil), do: nil

  defp documents(ticket, artifacts) do
    for artifact <- artifacts,
        artifact.kind == :document,
        not Workflow.proposal?(artifact.name),
        latest = Artifacts.latest(ticket.id, artifact.name),
        do: %{name: artifact.name, version: latest.version}
  end

  defp kind_detail(%{kind: :approval} = item, %{project: project, ticket: ticket}) do
    %{
      diff: changeset(project, ticket),
      commit: ForgeWeb.Operator.Decision.commit(ticket),
      pinned: pinned(project, ticket, item.approve)
    }
  end

  # A ticket ready to merge shows what an approval of a change shows, because what it would do is
  # the same: its way forward merges (`Forge.Engine.merge_decision?/2`, which asks the workflow
  # because a resting ticket has no pending approval to ask).
  defp kind_detail(%{kind: :review}, %{workflow: %Workflow{} = workflow} = ctx) do
    if Engine.merge_decision?(ctx.ticket, workflow) do
      %{
        diff: changeset(ctx.project, ctx.ticket),
        commit: ForgeWeb.Operator.Decision.commit_of(ctx.ticket)
      }
    else
      %{}
    end
  end

  defp kind_detail(%{kind: :questions, version: version}, _ctx) do
    case version.author do
      %{"kind" => "job", "id" => job_id} ->
        %{agent: Jobs.last_words(%Forge.Jobs.Job{id: job_id}), job_id: job_id}

      _other ->
        %{agent: nil, job_id: nil}
    end
  end

  # A job's request: the job's own page is the one place to see all it did, which the item links.
  defp kind_detail(%{kind: :access, detail: %{job_id: job_id}}, _ctx) do
    job = Jobs.get!(job_id)
    %{job: job, grant: Forge.Grants.in_force(job)}
  end

  defp kind_detail(%{kind: :stuck}, ctx) do
    %{
      attempt: attempt(Enum.find(ctx.past, & &1.current), ctx.ticket),
      budget: budget(ctx.workflow, ctx.ticket),
      # A branch that moved under a job: what arrived and the three ways out
      # (`docs/design/outside-work.md` § Keeping the job's work).
      moved: ForgeWeb.Components.TakeoverBand.moved(ctx.ticket, ctx.project)
    }
  end

  # The documents the step's conversation produces that have a version, at their latest.
  defp kind_detail(%{kind: :chat, detail: %{chat_id: chat_id}}, ctx) do
    chat = Jobs.get!(chat_id)

    with %Workflow{} = workflow <- ctx.workflow,
         %Workflow.State{produces: produces} <- chat.state && Workflow.state(workflow, chat.state) do
      %{produced: produced(ctx.ticket, produces)}
    else
      _none -> %{produced: []}
    end
  end

  defp kind_detail(_item, _ctx), do: %{}

  defp produced(ticket, produces) do
    for name <- produces,
        Workflow.document?(name) and not Workflow.presentation?(name),
        version = Artifacts.latest(ticket.id, name),
        do: %{name: name, version: version.version}
  end

  # Every document the approval pins, rendered exactly as the ticket's Docs view renders it.
  defp pinned(project, ticket, approve) do
    scope = Forge.References.ticket_scope(project.name, ticket)

    for {name, _version} <- approve,
        name != @changeset,
        version = Artifacts.latest(ticket.id, name),
        do: %{
          name: name,
          version: version.version,
          body: ForgeWeb.FileType.render_document(name, version, scope)
        }
  end

  # The last attempt of the step the ticket stuck in, by the step's kind: an agent's job, a
  # command step's batch, a conversation's reply. Nothing for a human step, which has no run.
  defp attempt(%{kind: :agent, job: nil}, _ticket), do: %{kind: :agent, job: nil}

  defp attempt(%{kind: :agent, job: job}, _ticket),
    do: %{kind: :agent, job: job, excerpt: excerpt(job), closing: Jobs.last_words(job)}

  defp attempt(%{kind: :command, runs: 0}, _ticket), do: %{kind: :command, batch: nil}

  defp attempt(%{kind: :command, name: name}, ticket),
    do: %{
      kind: :command,
      batch: Forge.Jobs.Commands.latest_batch(ticket.id, name, Past.tail_bytes())
    }

  defp attempt(%{kind: :conversation, job: chat}, _ticket),
    do: %{kind: :conversation, job: chat, reply: chat && Past.last_reply(chat)}

  defp attempt(_human_or_none, _ticket), do: nil

  # The change the merge would make, as files and lines, or nil when the branch is not there.
  defp changeset(project, ticket) do
    repo = Projects.repo_path(project)

    with {:ok, head} <- Forge.Git.resolve(repo, "refs/heads/" <> ticket.branch),
         %{files: files, added: added, removed: removed} <-
           Diff.build(repo, ticket.base_commit, head) do
      %{added: added, removed: removed, files: files}
    else
      _none -> nil
    end
  end

  # Why the last attempt ended, as the engine recorded it: its words, cut to what a glance reads.
  defp excerpt(job) do
    case Events.latest_for_job(job.id, "job.finished") do
      %{payload: %{"reason" => reason}} when is_binary(reason) and reason != "" ->
        String.slice(reason, 0, 400)

      _none ->
        nil
    end
  end

  # The step's allowance in turns, tokens and time, as the workflow map says it.
  defp budget(%Workflow{} = workflow, ticket) do
    case Workflow.state(workflow, ticket.state) do
      %Workflow.State{} = state -> WorkflowMap.budget(workflow, state)
      nil -> nil
    end
  end

  defp budget(nil, _ticket), do: nil

  # -- events ------------------------------------------------------------------------------------

  @impl true
  # This browser's push subscription: one head each, so the inventory can read them
  # (`authorization_inventory_test.exs`), all handled by `ForgeWeb.PushEvents`.
  def handle_event("push:subscribe" = event, params, socket), do: push(event, params, socket)
  def handle_event("push:unsubscribe" = event, params, socket), do: push(event, params, socket)
  def handle_event("push:error" = event, params, socket), do: push(event, params, socket)

  # A schedule's alert dismissed, by any member: the schedule is resolved from its id, and
  # `Operator.dismiss_schedule/4` asks `:use` of its project and refuses a non-member, so an id off
  # the wire reaches nothing it should not. What is refused is not drawn: the item is simply read
  # again, and is gone or is not.
  def handle_event("schedule:dismiss", %{"id" => id}, socket) when is_binary(id) do
    with %Forge.Schedules.Schedule{} = row <- Forge.Schedules.find(id) do
      project = Projects.get!(row.project_id)

      Forge.Operator.dismiss_schedule(
        project,
        socket.assigns.current_scope.user,
        row.ticket_type,
        row.name
      )
    end

    {:noreply, socket |> update(:pass, &QueuePass.decide/1) |> load()}
  end

  def handle_event(event, params, socket), do: dispatch(event, params, socket)

  # Later opens a menu (`docs/design/ui.md` § Snoozing): *Skip for this pass* sends the item to the
  # end of the pass, as Later always did and with nothing recorded, and the rest is the snooze,
  # which is kept by forge and is this person's alone. The menu's state is the page's.
  defp dispatch("snooze:open", _params, socket) do
    case socket.assigns.item do
      %{ref: ref} when is_binary(ref) ->
        {:noreply, Snoozing.toggle(socket, {:item, ref})}

      _no_item ->
        {:noreply, socket}
    end
  end

  defp dispatch("snooze:close", _params, socket), do: {:noreply, Snoozing.close(socket)}
  defp dispatch("snooze:pick", _params, socket), do: {:noreply, Snoozing.pick(socket)}

  # What the form holds, kept so a rejoin gives it back — and a rejoin lands on the item the form
  # names, with the menu open, where the page that mounted again shows the first.
  defp dispatch("snooze:change", params, socket) do
    socket = Snoozing.change(socket, params)

    socket =
      case socket.assigns.snooze_menu do
        %{scope: {:item, ref}} -> show_item(socket, ref)
        _other -> socket
      end

    {:noreply, socket}
  end

  # *All N proposals* is a choice of its own on a proposal's menu: the refs are what the page drew,
  # and one decided meanwhile is passed over (`Forge.Operator.snooze_proposals/4`).
  defp dispatch("snooze:choose", %{"choice" => "all:skip"}, socket) do
    keys =
      for ref <- socket.assigns.proposal_refs, key = key_of(socket.assigns.pass, ref), do: key

    {:noreply,
     socket
     |> Snoozing.close()
     |> update(:pass, &QueuePass.later_all(&1, keys))
     |> detail()}
  end

  defp dispatch("snooze:choose", %{"choice" => "all:" <> choice} = params, socket) do
    refs = socket.assigns.proposal_refs

    case Snoozing.choose_all(socket, refs, choice, params["until"]) do
      {:snoozed, _n, socket} ->
        pass = snoozed_all(socket.assigns.pass, refs)
        {:noreply, socket |> assign(pass: pass, bring_refusal: nil) |> load()}

      {:refused, socket} ->
        {:noreply, socket}
    end
  end

  defp dispatch("snooze:choose", params, socket) do
    case Snoozing.choose(socket, params, nil) do
      {:skip, socket} ->
        {:noreply, socket |> update(:pass, &QueuePass.later/1) |> detail()}

      {:snoozed, _n, socket} ->
        pass = snoozed_pass(socket.assigns.pass, params["item"])
        {:noreply, socket |> assign(pass: pass, bring_refusal: nil) |> load()}

      {:refused, socket} ->
        {:noreply, socket}
    end
  end

  defp dispatch("snooze:bring-back", params, socket) do
    case Snoozing.bring_back(socket, params["ref"], nil) do
      {:ok, socket} -> {:noreply, socket |> assign(bring_refusal: nil) |> load()}
      {:refused, socket, words} -> {:noreply, assign(socket, bring_refusal: words)}
    end
  end

  # The way forward's sheet: opened, folded and changed, which commits nothing (`way:take` does,
  # through the operation each way is). What is typed under Extend and Run again is held with the
  # pick in the page's drafts, so that a rejoin gives it back.
  #
  # **A press names its ticket**: the item on screen is whatever the last tap on the list left, and a
  # press drawn on another one can arrive after it (an approval's `shown` is the same string for
  # two tickets waiting on the same edge at the same versions). One that is not for the item shown
  # is dropped, and the person sees the item they are on.
  defp dispatch("way:take", params, socket) do
    with %{ticket: %{id: id} = ticket} <- socket.assigns.item,
         # An item that draws no bar has nothing to press, whatever is sent.
         %{} <- Map.get(socket.assigns, :way_inputs),
         ^id <- params["ticket"],
         taken when taken != nil <- WayForward.action(params["way"], params, ticket) do
      take(taken, socket)
    else
      _nothing -> {:noreply, socket}
    end
  end

  defp dispatch("way:" <> _ = event, params, socket),
    do: {:noreply, WayForward.state(event, params, socket)}

  # A request for access: the sheet (opened, changed, folded, submitted), the word that goes with a
  # refusal and the refusal itself (`ForgeWeb.Granting`). The job is named by the press and resolved
  # against the viewer's membership; what is decided moves the pass on in place.
  defp dispatch("grant:" <> _ = event, params, socket), do: granting(event, params, socket)
  defp dispatch("access:" <> _ = event, params, socket), do: granting(event, params, socket)

  # **The queue approves only through the bar** (`way:take`: an approval's Approve and Reject, a
  # step's Accept, each re-read and checked as on the ticket's page). A *transition* that records an
  # approval or enters a merging state is never taken here, whichever way the event arrives — a row
  # of this page, one drawn before this rule, a crafted one: it is refused at the operation
  # (`Forge.Engine.choose/4`, `approving: false`), in words, and nothing is written. A page that is
  # not the queue takes it with no such option.
  defp dispatch("transition", params, socket), do: deciding("transition", params, socket)

  # A proposal decided from the queue. The press names the version it was drawn on, and one that is
  # not the item on screen's is dropped: the item the person is on is the one they see. The decision is
  # `Forge.Operator`'s as for the project's Proposals view, so a rewrite that landed meanwhile is
  # refused (`:proposal_changed`) and the item, read again, shows the new version.
  defp dispatch("queue:proposal", %{"version_id" => version_id} = params, socket) do
    with %{kind: :proposal, detail: %{version_id: ^version_id}} <- socket.assigns.item,
         {:ok, _decided} <- decide_proposal(params, socket) do
      socket = Drafts.forget(socket, params["draft"])
      pass = QueuePass.decide(socket.assigns.pass)
      {:noreply, socket |> assign(pass: pass, declining: nil, refusal: nil) |> load()}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> Actions.refuse("queue:proposal", "Failed: " <> Actions.describe(reason))
         |> load()}

      _not_this_item ->
        {:noreply, socket}
    end
  end

  defp dispatch("queue:decline_open", _params, socket) do
    key = socket.assigns.item && socket.assigns.item.key
    {:noreply, assign(socket, declining: key, refusal: nil)}
  end

  defp dispatch("queue:decline_cancel", _params, socket),
    do: {:noreply, assign(socket, declining: nil, refusal: nil)}

  # A chip of a proposal's dependencies taken off: the draft's `depends` field without it. What a
  # proposal suggests is only on a proposal's item: the event is the browser's, and the chip it names
  # may be drawn for one that is not.
  defp dispatch("queue:depends_remove", %{"form" => form, "number" => number}, socket)
       when is_binary(form) and is_binary(number) do
    held =
      case Drafts.field(socket.assigns.drafts, form, "depends", nil) do
        nil -> suggested_depends(socket.assigns.item)
        text -> ForgeWeb.Components.DependsOn.parse(text)
      end

    {:noreply,
     ForgeWeb.Components.DependsOn.set(
       socket,
       form,
       held -- ForgeWeb.Components.DependsOn.parse(number)
     )}
  end

  # A change of a proposal's form. **After a reconnect it is the replay of what was typed**, on a
  # page that shows the first item again: the proposal the form names is shown, and its reason box
  # opened where the replay carries one — the textarea is in the form only while the box is open.
  defp dispatch("draft:change", %{"draft" => "qprop-" <> artifact_id} = params, socket) do
    key = "proposal-" <> artifact_id

    socket =
      if socket.assigns.item && socket.assigns.item.key != key,
        do: socket |> update(:pass, &QueuePass.jump(&1, key)) |> detail(),
        else: socket

    socket =
      if Map.has_key?(params, "comment"), do: assign(socket, declining: key), else: socket

    generic("draft:change", ForgeWeb.Components.DependsOn.fold(params), socket)
  end

  # A pick of the inline dependency select arrives as a change of the form; it is folded into the
  # draft's `depends` before the draft is held (`ForgeWeb.Components.DependsOn.fold/1`).
  defp dispatch("draft:change", params, socket),
    do: generic("draft:change", ForgeWeb.Components.DependsOn.fold(params), socket)

  # A step's line opened or closed (`ForgeWeb.QueuePast`). The form carries every box that is
  # checked, so the one just opened is the value that is not already open; none checked closes it.
  # A form that is not about the item on screen opens nothing there: `detail/1` drops a line opened
  # on any other item, and `opened/4` opens only a step the item can show.
  defp dispatch("queue:step", %{"item" => key} = params, socket) do
    opened = step_opened(socket.assigns.opened, key, params)
    {:noreply, socket |> assign(opened: opened) |> detail()}
  end

  defp dispatch(event, params, socket) when event in ["questions:send", "chat:questions:send"],
    do: deciding(event, params, socket)

  # A chat's questions are answered here with the card its page draws, sent as one message by
  # `Operator.answer_chat/4` — which resolves the chat off the wire and refuses a non-member, the
  # hole a review once found in this page's answer buttons. Nothing is written to `answers`: the
  # transcript is already the record.
  defp dispatch(event, params, socket), do: generic(event, params, socket)

  defp suggested_depends(%{kind: :proposal, detail: %{depends: depends}}), do: depends
  defp suggested_depends(_item), do: []

  defp generic(event, params, socket) do
    case Actions.handle(event, params, socket) do
      {:handled, socket} -> {:noreply, load(socket)}
      {:state, socket} -> {:noreply, socket}
      :unknown -> {:noreply, socket}
    end
  end

  # The accept or decline a proposal's form sent, through `Forge.Operator`.
  defp decide_proposal(%{"version_id" => id, "admit" => how} = params, socket)
       when how in ["start", "hold"] do
    Forge.Operator.accept_proposal(
      id,
      socket.assigns.current_scope.user,
      blank(params["comment"]),
      blank(params["ticket_type"]),
      on_hold: how == "hold",
      milestone_id: blank(params["milestone_id"]),
      priority: params["priority"],
      depends: ForgeWeb.Components.DependsOn.parse(params["depends"])
    )
  end

  defp decide_proposal(%{"version_id" => id, "decision" => "declined"} = params, socket),
    do:
      Forge.Operator.decline_proposal(
        id,
        socket.assigns.current_scope.user,
        blank(params["comment"])
      )

  # Enter in a box sends neither verb, and decides nothing.
  defp decide_proposal(_params, _socket), do: {:error, :start_or_hold}

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  # An approval or a reject, through the page's one decision (`ForgeWeb.Operator.Decision`): it
  # reads the ticket again, checks the press against what it drew and goes through
  # `Forge.Operator.decide/6`, which asks for the person's standing as it is now. The pass moves on
  # when it was made, and the item stays, with the refusal in its sheet, when it was not.
  defp take({:decision, event, params}, socket) do
    {:noreply, socket} =
      ForgeWeb.Operator.Decision.handle_event(event, params, socket, &load/1)

    if socket.assigns.decision_error,
      do: {:noreply, socket},
      else: {:noreply, socket |> update(:pass, &QueuePass.decide/1) |> detail()}
  end

  # The same operation the ticket's page takes, through `Actions`, which resolves the ticket off the
  # wire and refuses a non-member (`Forge.Operator`); a way that approves is not one of these.
  defp take({:action, event, params}, socket) do
    {:noreply, socket} = deciding(event, params, socket)
    {:noreply, ForgeWeb.Operator.Decision.settle(socket)}
  end

  defp granting(event, params, socket) do
    case Granting.handle(event, params, socket) do
      {:decided, socket} -> {:noreply, socket |> update(:pass, &QueuePass.decide/1) |> load()}
      {:state, socket} -> {:noreply, socket}
    end
  end

  # An event that decides the item on screen. Taken, the item is decided and the pass moves on in
  # place; refused, the item stays with the refusal in words, drawn where it was sent from.
  # `Actions` leaves `:refusal` for a refusal and only for one, clearing it first.
  defp deciding(event, params, socket) do
    case Actions.handle(event, params, socket, approving: false, jump: false) do
      {:handled, socket} ->
        socket =
          if socket.assigns.refusal,
            do: socket,
            else: update(socket, :pass, &QueuePass.decide/1)

        {:noreply, load(socket)}

      {:state, socket} ->
        {:noreply, socket}

      :unknown ->
        {:noreply, socket}
    end
  end

  # Snoozed from the item on screen, the pass moves on in place and the item leaves it; one named
  # that is not the one on screen (a rejoined form's) is only read again.
  defp snoozed_pass(pass, ref) do
    case QueuePass.current(pass) do
      %{ref: ^ref} -> QueuePass.drop(pass)
      _other -> pass
    end
  end

  defp key_of(pass, ref),
    do: Enum.find_value(pass.items, fn {key, item} -> item[:ref] == ref && key end)

  # All of them snoozed at once: whichever the pass would show next among them leaves it too, or it
  # would stay drawn as the item on screen.
  defp snoozed_all(pass, refs) do
    with %{ref: ref} <- QueuePass.current(pass),
         true <- ref in refs do
      pass |> QueuePass.drop() |> snoozed_all(refs)
    else
      _other -> pass
    end
  end

  # A form replayed after a reconnect names its item by reference: that item is shown, when it is
  # still among the pass's.
  defp show_item(socket, ref) do
    case Enum.find(Map.values(socket.assigns.pass.items), &(&1[:ref] == ref)) do
      %{key: key} -> socket |> update(:pass, &QueuePass.jump(&1, key)) |> detail()
      nil -> socket
    end
  end

  defp step_opened(opened, key, params) do
    was =
      case opened,
        do: (
          {^key, step} -> step
          _other -> nil
        )

    case Enum.reject(List.wrap(params["open"]), &(&1 == was)) do
      [step | _] when is_binary(step) -> {key, step}
      # A crafted `open` that is not a list of names opens nothing rather than crashing the page.
      [_other | _] -> nil
      [] -> if was in List.wrap(params["open"]), do: opened, else: nil
    end
  end

  # -- drawing -----------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    pass = assigns.pass
    left = QueuePass.left(pass)

    assigns =
      assign(assigns,
        rows: Enum.map(pass.order, &Map.fetch!(pass.items, &1)),
        left: left,
        way: assigns.way_inputs && WayForward.model(assigns.way_inputs, :queue)
      )

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title="Queue"
      subline={subline(@pass, @decisions)}
      top_level={:queue}
      context={@rows != [] && {"All #{length(@rows)}", open_sheet("queue-all")}}
      measure="38rem"
    >
      <:list>
        <div id="queue-list" class="queue-list">
          <%!-- The header's switch, its Queue link and the title row already say Queue: the
                column names what it lists, with no fourth "Queue" (UX pass, A6). --%>
          <div class="queue-list-head">
            <span class="queue-list-count">{@decisions} {noun(@decisions, "decision")}</span>
            <button
              :if={@push_key}
              id="push-toggle"
              type="button"
              class="queue-notify"
              phx-hook="PushSubscribe"
              data-vapid-key={@push_key}
            >
              <span data-label>Notify me</span>
            </button>
          </div>
          <.error_note :if={@push_error} id="push-error">{@push_error}</.error_note>
          <div id="queue-decisions" class="queue-rows">
            <.row :for={item <- @rows} id={"item-#{item.key}"} item={item} pass={@pass} now={@now} />
          </div>
          <.snoozed_group
            id="queue-snoozed"
            prefix=""
            snoozed={@snoozed}
            now={@now}
            refusal={@bring_refusal}
          />
          <.digest id="queue-digest" prefix="" digest={@digest} now={@now} />
          <.open_tickets id="queue-open" open={@open} projects={@projects} now={@now} />
          <.held_tickets id="queue-held" held={@held} projects={@projects} now={@now} />
        </div>
      </:list>

      <:aside :if={@item && @item.ticket}>
        <div id="queue-aside" class="queue-aside">
          <.context item={@item} detail={@detail} me={@current_scope.user.id} wide />
        </div>
      </:aside>

      <:composer :if={@item}>
        <.dock
          item={@item}
          detail={@detail}
          forms={@forms}
          way={@way}
          way_open={@decision_open}
          way_error={@decision_error}
          refusal={@refusal}
          drafts={@drafts}
          declining={@declining == @item.key}
          proposals={length(@proposal_refs)}
          menu={@snooze_menu}
          last={@last_choice}
          bring_refusal={@bring_refusal}
          access_error={@access_error}
          access_words={@access_words}
          now={@now}
        />
        <%!-- Beside the dock, never in it: the card of questions in the dock is a form. --%>
        <Snooze.form
          id="queue-later"
          open={match?(%{scope: {:item, _}}, @snooze_menu)}
          ref={@item.ref}
          picking={match?(%{picking: true}, @snooze_menu)}
        />
      </:composer>

      <:sheet :if={(@way && way_offered?(@way)) || @grant_sheet}>
        <GrantSheet.sheet sheet={@grant_sheet} />
        <WayForward.sheet
          :if={@way && way_offered?(@way)}
          way={@way}
          inputs={@way_inputs}
          open={@decision_open}
          note={@decision_note}
          pick={@decision_pick}
          other={@decision_other}
          error={@decision_error}
          refusal={@refusal}
          drafts={@drafts}
          project={@item.project}
          refused_at={~w(retry extend transition)}
        />
      </:sheet>

      <div class="queue-page">
        <.item
          :if={@item}
          item={@item}
          detail={@detail}
          now={@now}
          me={@current_scope.user.id}
          bring_refusal={@bring_refusal}
          position={place(@item, @pass)}
        />
        <%!-- A press refused with nothing on screen to say it (the approval was decided elsewhere
              and the item went with it, or the item draws no bar): said where the item stood
              (criterion 18, in words). With the bar drawn, it says it itself. --%>
        <.error_note
          :if={@decision_error && !(@item && @way && way_offered?(@way))}
          id="way-refusal"
          class="way-refusal"
        >
          {@decision_error}
        </.error_note>
        <%!-- A way taken from an item that has gone since: said where the item stood. --%>
        <Actions.refused
          :if={!@item}
          id="queue-refusal"
          refusal={@refusal}
          at={~w(retry extend transition)}
        />
        <.ending :if={!@item} pass={@pass} left={@left} snoozed={@snoozed} now={@now} />
        <%!-- Below 1440px the three quiet groups are drawn here, after the end of the pass, and not in
              the list column; from 1440px the column's are drawn and these are not (`queue.css`).
              Never while an item is on screen. --%>
        <.snoozed_group
          :if={!@item}
          id="queue-end-snoozed"
          prefix="end-"
          snoozed={@snoozed}
          now={@now}
          refusal={@bring_refusal}
        />
        <.digest :if={!@item} id="queue-end-digest" prefix="end-" digest={@digest} now={@now} />
        <.open_tickets
          :if={!@item}
          id="queue-end-open"
          open={@open}
          projects={@projects}
          now={@now}
        />
        <.held_tickets
          :if={!@item}
          id="queue-end-held"
          held={@held}
          projects={@projects}
          now={@now}
        />
      </div>

      <.sheet id="queue-all" label="Every item in the queue" title={sheet_title(@rows, @decisions)}>
        <div class="queue-sheet">
          <.row
            :for={item <- @rows}
            id={"all-item-#{item.key}"}
            item={item}
            pass={@pass}
            now={@now}
          />
          <.link :if={@snoozed != []} patch={~p"/?item=end"} class="queue-sheet-quiet">
            Snoozed · {length(@snoozed)}
          </.link>
          <.link :if={@open != []} patch={~p"/?item=end"} class="queue-sheet-quiet">
            Open tickets · {length(@open)}
          </.link>
          <.link :if={@digest != []} patch={~p"/?item=end"} class="queue-sheet-quiet">
            Not waiting on you · {length(@digest)}
          </.link>
          <.link :if={@held != []} patch={~p"/?item=end"} class="queue-sheet-quiet">
            On hold · {length(@held)}
          </.link>
        </div>
      </.sheet>
    </Layouts.app>
    """
  end

  # An empty pass is nothing waiting: accounts waiting on a node admin are an item of their own.
  defp subline(%QueuePass{order: [], current: nil}, _decisions), do: "nothing waiting"

  defp subline(%QueuePass{current: nil}, decisions),
    do: "done · #{decisions} #{noun(decisions, "decision")} left"

  # A snoozed item opened from the Snoozed group has no place in the pass to say.
  defp subline(%QueuePass{order: order} = pass, decisions) do
    case QueuePass.position(pass) do
      nil -> "snoozed · #{decisions} #{noun(decisions, "decision")}"
      position -> "#{position} of #{length(order)} · #{decisions} #{noun(decisions, "decision")}"
    end
  end

  defp sheet_title(rows, decisions),
    do:
      "#{length(rows)} #{noun(length(rows), "item")} · #{decisions} #{noun(decisions, "decision")}"

  attr :id, :string, required: true
  attr :item, :map, required: true
  attr :pass, :map, required: true
  attr :now, :any, required: true

  # One item as a row of the whole queue — the list column and the *All* sheet draw the same —
  # leading to it in the pass. Decided ones stay, dimmed, with `✓`; the one on screen is marked.
  defp row(assigns) do
    assigns =
      assign(assigns,
        decided: QueuePass.decided?(assigns.pass, assigns.item.key),
        on: assigns.pass.current == assigns.item.key
      )

    ~H"""
    <.list_row
      id={@id}
      patch={~p"/?item=#{@item.key}"}
      title={row_title(@item)}
      kicker={QueueItems.kind(@item)}
      age={Format.ago(@item.since, @now)}
      latest={row_latest(@item)}
      latest_tone={if @item.kind == :stuck, do: "accent"}
      edge={if !@decided, do: "accent"}
      selected={@on}
      data-decided={@decided}
    >
      <:meta>{row_meta(@item)}</:meta>
      <:trailing :if={@decided}>
        <span class="queue-row-tick" aria-label="decided">✓</span>
      </:trailing>
    </.list_row>
    """
  end

  defp row_title(%{kind: kind} = item) when kind in [:chat, :accounts, :schedule],
    do: sentence(item)

  defp row_title(%{kind: :proposal, detail: detail}), do: detail.title || "Could not be read"
  defp row_title(item), do: item.ticket.title

  defp row_meta(%{kind: :accounts}), do: "this node"

  defp row_meta(%{kind: :schedule, project: project, detail: detail}),
    do: "#{project} · #{detail.ticket_type || "workflow"}"

  defp row_meta(%{kind: :proposal, project: project}), do: "#{project} · proposal"
  defp row_meta(%{ticket: nil, project: project}), do: "#{project} · chat"

  defp row_meta(%{ticket: ticket, project: project}),
    do: "#{project}##{ticket.number} · #{ticket.state}"

  defp row_latest(%{kind: :stuck, detail: %{reason: reason}}) when is_binary(reason), do: reason
  defp row_latest(%{kind: :approval} = item), do: "→ #{item.detail["to"]}"
  defp row_latest(%{kind: :access, detail: d}), do: "#{d.state} ##{d.attempt} asks for access"

  defp row_latest(%{kind: :questions, version: version}),
    do: "#{version.artifact.name} v#{version.version}"

  defp row_latest(%{kind: :proposal, detail: %{source: %{words: words}}}), do: "from #{words}"
  defp row_latest(_item), do: nil

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :now, :any, required: true
  attr :me, :string, required: true
  attr :bring_refusal, :string, default: nil
  attr :position, :string, default: nil, doc: "a proposal's place among those waiting"

  defp item(assigns) do
    ~H"""
    <article id="queue-item" data-key={@item.key} class="queue-item">
      <%!-- A snoozed item opened from the Snoozed group, or snoozed on another device while on
            screen: the neutral band says so and brings it back (`docs/design/ui.md` § Snoozing). --%>
      <Snooze.band
        :if={@item[:snooze]}
        id="queue-snoozed-band"
        until={@item.snooze.until}
        now={@now}
        ref={@item.ref}
        refusal={@bring_refusal}
      />
      <div class="queue-eyebrow">
        <.eyebrow tone="accent">{kind_label(@item)}{@position}</.eyebrow>
        <span class="queue-age">waiting {Format.lasted(@item.since, @now)}</span>
      </div>

      <p class="queue-sentence">{sentence(@item)}</p>

      <%!-- Answered on another device or decided from the ticket while on screen: it stays drawn
            until the person moves on, and what it offers is refused in words if sent
            (`docs/design/ui.md` § The queue). --%>
      <.notice :if={@item[:gone]} id="queue-gone" tone="neutral" title="No longer waiting on you">
        It was answered or decided somewhere else. Later moves on.
      </.notice>

      <%!-- What the agent said comes before the ticket's card: it is the passage the questions are
            about, and on a phone the card under it would push it beneath the question card's
            split pane (UX pass, A1). --%>
      <.agent :if={@item.kind == :questions} item={@item} detail={@detail} now={@now} />

      <div :if={@item.ticket} class="queue-band">
        <.context item={@item} detail={@detail} me={@me} />
      </div>

      <%!-- The ticket's past is the item's own, at every width: the context column beside it
            carries the card and what happened since, never this. --%>
      <QueuePast.past :if={@item.ticket} item={@item} detail={@detail} />

      <.approval :if={@item.kind in [:approval, :review]} item={@item} detail={@detail} />
      <.stuck :if={@item.kind == :stuck} item={@item} detail={@detail} me={@me} />
      <.chat_reply :if={@item.kind == :chat} item={@item} detail={@detail} />
      <.schedule_alert :if={@item.kind == :schedule} item={@item} />
      <.proposal_card :if={@item.kind == :proposal} item={@item} />
      <.access_ask :if={@item.kind == :access} item={@item} detail={@detail} />
    </article>
    """
  end

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :me, :string, required: true, doc: "the viewer's id: their own words are `you`"
  attr :wide, :boolean, default: false

  # The ticket the item is about (`data/ContextCard`): its number and title, its type, its track
  # with the step the decision leads to, and its facts — then, from 768px, what happened since this
  # person last looked and the documents in play. Drawn in the item below 1440px and in the
  # context column from there; only the item's copy carries ids.
  defp context(assigns) do
    ~H"""
    <.context_card
      ref={"#{@item.project}##{@item.ticket.number}"}
      title={@item.ticket.title}
      type={@item.ticket.ticket_type}
      steps={@item.track && @item.track.steps}
      current={(@item.track && @item.track.current) || 0}
      next={@item.track && @item.track.to}
      facts={@detail[:facts] || []}
      navigate={~p"/tickets/#{@item.project}/#{@item.ticket.number}"}
      waiting
    />

    <section id={!@wide && "queue-since"} class="queue-since">
      <div class="queue-since-head">
        <.eyebrow>Since you last looked</.eyebrow>
        <span :if={@detail[:looked]} class="queue-since-at">{Format.ago(@detail.looked)}</span>
      </div>
      <p :if={@detail[:since] == []} class="queue-quiet">Nothing has happened since.</p>
      <ol class="queue-since-list">
        <li :for={event <- @detail[:since] || []} class="queue-since-line">
          <span class="queue-since-age">{Format.ago(event.inserted_at)}</span>
          <span>{since_line(event, @me)}</span>
        </li>
      </ol>
    </section>

    <section
      :if={(@detail[:documents] || []) != [] or (@detail[:pages] || []) != []}
      class="queue-docs"
    >
      <.eyebrow>Documents</.eyebrow>
      <%!-- A page opens on a screen of its own, so it is a full page load and not a patch. --%>
      <.link :for={page <- @detail[:pages] || []} href={page.href} class="queue-doc">
        <span class="queue-doc-name">{page.name}</span>
        <span class="queue-doc-version">v{page.version}</span>
        <span class="queue-doc-read">Open ›</span>
      </.link>
      <%!-- A document is read where it is, its bytes one button further (`ui.md` § Reading an
            artifact); the column and the item each draw it, so each has ids of its own. --%>
      <ForgeWeb.Peek.peek
        :for={doc <- @detail[:documents] || []}
        id={
          ForgeWeb.Peek.id(
            "#{if(@wide, do: "queue-wide-doc", else: "queue-doc")}-#{@item.ticket.id}",
            doc.name
          )
        }
        where={ForgeWeb.ArtifactRead.ticket(@item.project, @item.ticket)}
        name={doc.name}
        version={doc.version}
        kind={:document}
        class="queue-doc"
      >
        <span class="queue-doc-name">{doc.name}</span>
        <span class="queue-doc-version">v{doc.version}</span>
        <span class="queue-doc-read">Read</span>
      </ForgeWeb.Peek.peek>
    </section>
    """
  end

  # One line of what happened, in the product's words: who said what in a conversation, where the
  # ticket went, how a job ended, the summary `Forge.Events` writes for a decision or a stick —
  # and for anything else its name alone, never a payload dumped as keys and values.
  defp since_line(%{type: "chat.message", actor: actor} = event, me),
    do: "#{who(actor, me)}: “#{excerpt_text(Events.summary(event))}”"

  defp since_line(%{type: "transition.taken", payload: %{"from" => from, "to" => to} = p}, _me),
    do: if(p["jump"], do: "jumped #{from} → #{to}", else: "#{from} → #{to}")

  defp since_line(%{type: "job.finished", payload: payload}, _me),
    do: "a job ended #{payload["outcome"] || "without an outcome"}"

  defp since_line(%{type: "artifact.version_written", actor: actor, payload: payload}, me),
    do: "#{who(actor, me)} wrote #{payload["artifact"]} v#{payload["version"]}"

  # An update step's visit says what it did, in its own sentence: the event's name alone would read
  # *branch updated* over a conflict that sent the ticket to a job.
  defp since_line(%{type: "ticket.branch_updated"} = event, _me),
    do: excerpt_text(Events.summary(event))

  defp since_line(
         %{type: "ticket.admitted", payload: %{"schedule" => %{"name" => name}} = payload},
         _me
       ),
       do: "admitted by the schedule #{name} into #{payload["state"]}"

  defp since_line(%{type: "ticket.admitted", payload: payload}, _me),
    do: "admitted into #{payload["state"]}"

  defp since_line(%{type: type} = event, _me)
       when type in ~w(ticket.stuck approval.approved approval.rejected ticket.merged
                       merge_queue.entered merge_queue.left ticket.renamed),
       do: "#{humane(type)}: #{excerpt_text(Events.summary(event))}"

  defp since_line(%{type: type}, _me), do: humane(type)

  # Who it was, as the viewer reads it: their own words are theirs.
  defp who(%{"kind" => "user", "id" => me}, me), do: "you"
  defp who(%{"kind" => "user"}, _me), do: "someone"
  defp who(%{"kind" => "job"}, _me), do: "agent"
  defp who(_actor, _me), do: "forge"

  @humane %{
    "merge_queue.entered" => "entered the merge queue",
    "merge_queue.left" => "left the merge queue",
    "ticket.retried" => "run again",
    "ticket.merge_conflicted" => "conflicts with the default branch",
    "approval.requested" => "waits for approval",
    "step.accepted" => "step accepted"
  }

  # What happened, in a word or two: the event's own name where that reads, *stuck*, *merged*.
  defp humane(type),
    do: @humane[type] || type |> String.split(".") |> List.last() |> String.replace("_", " ")

  defp excerpt_text(text),
    do: text |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 140)

  attr :item, :map, required: true
  attr :detail, :map, required: true

  # 18a: enough to know what you are walking into — the changeset's size and files, and the
  # message the merge will write, or every document the approval pins. Never the decision itself:
  # that is the row on the ticket.
  defp approval(assigns) do
    ~H"""
    <%!-- Each pinned document under its name and version, in a box that scrolls inside itself, so
          one long plan does not push the rest below the fold (`ui.md` § What each kind shows). --%>
    <section
      :for={doc <- @detail[:pinned] || []}
      id={"queue-pinned-#{doc.name}"}
      class="queue-block"
    >
      <div class="queue-block-head">
        <span class="queue-block-name">{doc.name}</span>
        <span class="queue-doc-version">v{doc.version}</span>
      </div>
      <div class="queue-pinned">
        <ForgeWeb.FileType.document_body body={doc.body} />
      </div>
    </section>

    <section :if={@detail[:diff]} id="queue-changeset" class="queue-block">
      <div class="queue-block-head">
        <span class="queue-block-name">changeset</span>
        <.diff_stat
          added={@detail.diff.added}
          removed={@detail.diff.removed}
          files={length(@detail.diff.files)}
        />
      </div>
      <ul class="queue-files">
        <li :for={{path, added, removed} <- Enum.take(@detail.diff.files, 8)} class="queue-file">
          <span class="queue-file-path">{path}</span>
          <.diff_stat added={lines(added)} removed={lines(removed)} />
        </li>
      </ul>
    </section>

    <%!-- The merge's message as the approval's panel draws it, read the same way (`ui.md`
          § Changes): nothing for an approval that does not merge. --%>
    <div :if={@detail[:commit]} class="queue-block">
      <ForgeWeb.Operator.Decision.commit_block commit={@detail.commit} id="queue-commit-message" />
    </div>
    """
  end

  defp lines(:binary), do: 0
  defp lines(n), do: n

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :now, :any, required: true

  # 13b: what the agent said when it stopped, before the card that answers it. Below 768px a long
  # passage is clamped to four lines with *more* at its end, which unclamps it in the browser —
  # sticky across patches, as a JS class is (UX pass, A1). The links are drawn at every width:
  # the whole job it said it in, and the document version the questions are about, which no job
  # need have written.
  defp agent(assigns) do
    ~H"""
    <section id="queue-agent" class="queue-block">
      <div :if={@detail[:agent]}>
        <.eyebrow>The agent, {said_ago(@item.version.inserted_at, @now)}</.eyebrow>
        <QueuePast.clamped id="queue-said" text={@detail.agent} />
      </div>
      <div class="queue-links">
        <.link
          :if={@detail[:job_id]}
          navigate={~p"/tickets/#{@item.project}/#{@item.ticket.number}/jobs/#{@detail.job_id}"}
          class="queue-link"
        >
          The whole job ›
        </.link>
        <ForgeWeb.Peek.peek
          id={"queue-read-version-#{@item.ticket.id}"}
          where={ForgeWeb.ArtifactRead.ticket(@item.project, @item.ticket)}
          name={@item.version.artifact.name}
          version={@item.version.version}
          kind={@item.version.artifact.kind}
          class="queue-link"
        >
          Read {@item.version.artifact.name} v{@item.version.version}
        </ForgeWeb.Peek.peek>
      </div>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :me, :string, required: true

  # 13c: why, in words; the last attempt by the kind of step it stuck in — an agent's job with its
  # error and closing words, a command step's batch, a conversation's reply — and how much of the
  # step's allowance it had. A human step has no attempt to show.
  defp stuck(assigns) do
    ~H"""
    <ForgeWeb.Components.TakeoverBand.moved_branch
      :if={@detail[:moved]}
      moved={@detail.moved}
      me={@me}
      addresses={%{}}
    />
    <section :if={@detail[:attempt] || @detail[:budget]} id="queue-attempt" class="queue-block">
      <.eyebrow :if={@detail[:attempt]}>Last attempt</.eyebrow>
      <.attempt :if={@detail[:attempt]} item={@item} attempt={@detail.attempt} />
      <p :if={@detail[:budget]} class="queue-budget">budget {@detail.budget} per run</p>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :attempt, :map, required: true

  defp attempt(%{attempt: %{kind: :agent, job: nil}} = assigns) do
    ~H"""
    <p class="queue-quiet">{@item.ticket.state} has not run yet.</p>
    """
  end

  defp attempt(%{attempt: %{kind: :agent}} = assigns) do
    ~H"""
    <div class="queue-attempt">
      <span class="queue-attempt-head">
        #{@attempt.job.attempt}
        <span class="queue-attempt-outcome">{@attempt.job.outcome || @attempt.job.status}</span>
        · {Format.counted(@attempt.job.turns, "turn")} · {Format.duration(@attempt.job)}
      </span>
      <pre :if={@attempt.excerpt} class="queue-excerpt">{@attempt.excerpt}</pre>
      <p :if={@attempt.closing} class="queue-said">agent: “{@attempt.closing}”</p>
    </div>
    """
  end

  defp attempt(%{attempt: %{kind: :command, batch: nil}} = assigns) do
    ~H"""
    <p class="queue-quiet">{@item.ticket.state} has not run yet.</p>
    """
  end

  defp attempt(%{attempt: %{kind: :command}} = assigns) do
    ~H"""
    <div id="queue-attempt-batch" class="queue-attempt">
      <QueuePast.batch item={@item} batch={@attempt.batch} />
    </div>
    """
  end

  defp attempt(%{attempt: %{kind: :conversation}} = assigns) do
    ~H"""
    <div class="queue-attempt">
      <QueuePast.clamped :if={@attempt.reply} id="queue-attempt-said" text={@attempt.reply} />
      <p :if={!@attempt.reply} class="queue-quiet">{@item.ticket.state} has not run yet.</p>
    </div>
    """
  end

  # Where the ways that decide are taken: a way whose edge approves or merges is not one the queue
  # takes (`Forge.Engine.decision_edge?/2`, asked of the edge `ForgeCore.Engine.choose/4` resolves
  # for it — the one `Forge.Engine.choose/4` takes and refuses), so it is a link to its ticket. A
  # target that resolves to nothing, or ambiguously (an open proposal's), is a way as it was, and
  # so is every way when the pin cannot be read (`ForgeWeb.WayForward`).
  defp links_of(%{kind: kind, ticket: ticket} = item, detail) when kind in [:stuck, :review] do
    for to <- item.detail[:transitions] || [],
        edge = decision_edge(detail[:workflow], ticket, to),
        do: edge_link(item, detail, edge),
        uniq: true
  end

  defp links_of(_item, _detail), do: []

  defp decision_edge(nil, _ticket, _to), do: nil

  defp decision_edge(workflow, ticket, to) do
    with {:ok, edge} <- ForgeCore.Engine.choose(workflow, ticket.state, to),
         true <- Engine.decision_edge?(workflow, edge) do
      edge
    else
      _plain -> nil
    end
  end

  # Where a way that decides is taken: the ticket's Changes for a merge or a changeset, its Docs
  # for documents only.
  defp edge_link(%{project: project, ticket: ticket}, detail, edge) do
    change? = Workflow.merges_on_enter?(detail.workflow, edge.to) or @changeset in edge.approve

    pins =
      for name <- edge.approve,
          version = Artifacts.latest(ticket.id, name),
          do: {name, version.version}

    review_link(project, ticket, change?, pins, detail[:presented])
  end

  # **A merge decision leads to the change**, whatever it pins: what makes it one is the state it
  # enters, and a merge taken without the diff in front of the person is what the link exists to
  # prevent. Opened on the presentation when there is one, since that is what is read to decide.
  # Anything else leads to what it pins — documents, on Docs. The way forward is on every view, so
  # the person decides from where they land.
  defp review_link(project, ticket, true, _pins, presented) do
    sub = if presented, do: "presentation", else: "files"

    %{
      label: if(presented, do: "Read the presentation", else: "Review the changeset"),
      href: ~p"/tickets/#{project}/#{ticket.number}?tab=changes&sub=#{sub}"
    }
  end

  defp review_link(project, ticket, false, pins, _presented) do
    label =
      case pins do
        [{doc, version}] -> "Review #{doc} v#{version}"
        pins -> "Review #{length(pins)} versions"
      end

    %{label: label, href: ~p"/tickets/#{project}/#{ticket.number}?tab=docs"}
  end

  # The way forward picked, or nil: nothing is preselected (plan § 6, as Accept and the ticket's
  # Ways forward), so the dock's button names no way and is disabled until one is picked. An item
  # with no ticket — the accounts waiting — has no way to pick.
  attr :item, :map, required: true
  attr :detail, :map, required: true

  # A conversation that asked for access shows the request in place of its reply, as its questions
  # are (`docs/design/ui.md` § Access).
  defp chat_reply(%{item: %{detail: %{access: %{}}}} = assigns) do
    ~H"""
    <section id="queue-reply" class="queue-block">
      <Access.request
        id="queue-access-card"
        request={@item.detail.access}
        project={@item.project}
        grant={nil}
      />
      <div class="queue-links">
        <.link navigate={~p"/chats/#{@item.detail.chat_id}"} class="queue-link">
          Open the chat ›
        </.link>
      </div>
    </section>
    """
  end

  defp chat_reply(assigns) do
    ~H"""
    <section id="queue-reply" class="queue-block">
      <%!-- With questions, what it asked is the sentence and the card; the reply drawn whole
            would repeat them. Without, the whole reply is what is being decided about. --%>
      <.eyebrow :if={@item.detail.questions == []}>The agent said</.eyebrow>
      <QueuePast.clamped
        :if={@item.detail.questions == [] and @item.detail.text}
        id="queue-reply-said"
        text={ForgeWeb.Transcript.asked(@item.detail.text)}
      />
      <div class="queue-links">
        <ForgeWeb.Peek.peek
          :for={doc <- @detail[:produced] || []}
          id={ForgeWeb.Peek.id("queue-produced-#{@item.ticket.id}", doc.name)}
          where={ForgeWeb.ArtifactRead.ticket(@item.project, @item.ticket)}
          name={doc.name}
          version={doc.version}
          kind={:document}
          class="queue-link"
        >
          Read {doc.name} v{doc.version}
        </ForgeWeb.Peek.peek>
        <.link navigate={~p"/chats/#{@item.detail.chat_id}"} class="queue-link">
          Open the chat ›
        </.link>
      </div>
    </section>
    """
  end

  defp schedule_path(%{project: project, detail: detail}),
    do: ForgeWeb.SchedulesView.path(%{name: project}, detail)

  attr :item, :map, required: true
  attr :detail, :map, required: true

  # A job's request for access (`docs/design/ui.md` § The queue, § Access): why, in the agent's own
  # words and as text, what it asks for in the token list's words, and a link to the whole job.
  defp access_ask(assigns) do
    ~H"""
    <section id="queue-access" class="queue-block">
      <Access.request
        id="queue-access-card"
        request={@item.detail.request}
        project={@item.project}
        grant={@detail[:grant]}
      />
      <div class="queue-links">
        <.link
          :if={@detail[:job]}
          id="queue-access-job"
          navigate={~p"/tickets/#{@item.project}/#{@item.ticket.number}/jobs/#{@item.detail.job_id}"}
          class="queue-link"
        >
          The whole job ›
        </.link>
      </div>
    </section>
    """
  end

  attr :item, :map, required: true

  # A schedule that failed or switched itself off: which one, where it is declared, and the way to
  # it. What it says is in the sentence above; the reason is also the schedule's own on the Workflow
  # view, where it stays after this item is dismissed.
  defp schedule_alert(assigns) do
    ~H"""
    <section id="queue-schedule" class="queue-block">
      <p class="queue-quiet">
        Declared in {if @item.detail.ticket_type,
          do: "the #{@item.detail.ticket_type} type's workflow file",
          else: "the project's workflow file"}.
        Dismissing it only clears this item: the schedule's own page keeps what went wrong.
      </p>
      <div class="queue-links">
        <.link
          navigate={schedule_path(@item)}
          class="queue-link"
        >
          Open the schedule ›
        </.link>
      </div>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :forms, :map, required: true
  attr :way, :map, default: nil, doc: "`ForgeWeb.WayForward.model/2`, or nil"
  attr :way_open, :boolean, default: false, doc: "the way forward's sheet is open"

  attr :way_error, :string,
    default: nil,
    doc: "what a press of the bar or the sheet was refused with"

  attr :refusal, :map, default: nil
  attr :drafts, :map, default: %{}
  attr :declining, :boolean, default: false, doc: "a proposal's reason box is open"
  attr :proposals, :integer, default: 0, doc: "how many proposals are waiting"
  attr :menu, :any, default: nil, doc: "the open snooze menu (`ForgeWeb.Snoozing`), or nil"
  attr :last, :atom, default: nil, doc: "the choice last made for this item"
  attr :bring_refusal, :string, default: nil
  attr :access_error, :string, default: nil, doc: "what a request's decision was refused with"
  attr :access_words, :map, default: %{}, doc: "the word typed for each request, by its id"
  attr :now, :any, required: true

  # Anything to press or to be told: a way, or a link to where the ticket decides.
  defp way_offered?(way), do: way.ways != [] or way.links != []

  # The foot of the item: Later, and its way on. Questions are the card in its split pane, with
  # Later in the card's own foot beside Send.
  # A request for access, a job's or a chat's: a word for the job above Later, Refuse and Review and
  # grant (`docs/design/ui.md` § The queue, § Access). Refuse sends the word as its comment; Review
  # and grant opens the sheet, which decides it. **The word is the page's, typed or not, and is data to
  # the job**: it is never read as an instruction by anything here.
  defp dock(%{item: %{kind: kind, detail: detail}} = assigns)
       when kind == :access or
              (kind == :chat and is_map_key(detail, :access) and detail.access != nil) do
    request = if kind == :access, do: detail.request, else: detail.access

    assigns =
      assign(assigns,
        request: request,
        job_id: if(kind == :access, do: detail.job_id, else: detail.chat_id)
      )

    ~H"""
    <div id="queue-dock" class="queue-dock">
      <.error_note :if={@access_error} id="queue-access-error">{@access_error}</.error_note>
      <form
        id="access-word-form"
        phx-change="access:word"
        phx-submit="access:refuse"
        class="access-word"
      >
        <input type="hidden" name="job" value={@job_id} />
        <input type="hidden" name="request" value={@request.id} />
        <.input
          id="access-word"
          name="comment"
          type="textarea"
          label="A word to the job"
          value={@access_words[@request.id]}
          placeholder="Sent with a refusal"
          rows="2"
          maxlength="2000"
        />
      </form>
      <.later item={@item} menu={@menu} last={@last} />
      <.button
        id="access-refuse"
        type="submit"
        form="access-word-form"
        variant="outline"
        fill
        phx-disable-with="Refusing…"
      >
        Refuse
      </.button>
      <.button
        id="access-review"
        type="button"
        variant="decision"
        fill
        phx-click="grant:open"
        phx-value-job={@job_id}
        phx-value-from="request"
      >
        Review and grant
      </.button>
      <.button
        :if={@item.kind == :chat}
        id="access-open-chat"
        variant="outline"
        fill
        chevron
        navigate={~p"/chats/#{@item.detail.chat_id}"}
      >
        Open the chat
      </.button>
    </div>
    """
  end

  defp dock(%{item: %{kind: :questions}} = assigns) do
    ~H"""
    <.split_pane id="queue-pane">
      <.question_form
        id={@item.version.id}
        questions={@item.questions}
        forms={@forms}
        refusal={@refusal}
        submit="questions:send"
        project={@item.project}
        hidden={[{"ticket", @item.ticket.id}, {"version", @item.version.id}]}
      >
        <:dock><.later item={@item} menu={@menu} last={@last} /></:dock>
      </.question_form>
    </.split_pane>
    """
  end

  defp dock(%{item: %{kind: :chat, detail: %{questions: [_ | _]}}} = assigns) do
    ~H"""
    <.split_pane id="queue-pane">
      <.question_form
        id={"chat-#{@item.detail.chat_id}-#{@item.detail.reply}"}
        questions={@item.detail.questions}
        forms={@forms}
        refusal={@refusal}
        submit="chat:questions:send"
        project={@item.project}
        hidden={[{"chat", @item.detail.chat_id}, {"reply", @item.detail.reply}]}
      >
        <:dock><.later item={@item} menu={@menu} last={@last} /></:dock>
      </.question_form>
    </.split_pane>
    """
  end

  defp dock(%{item: %{kind: :proposal}} = assigns) do
    ~H"""
    <.proposal_dock
      item={@item}
      detail={@detail}
      drafts={@drafts}
      declining={@declining}
      refusal={@refusal}
      menu={@menu}
      last={@last}
      proposals={@proposals}
    />
    """
  end

  defp dock(assigns) do
    assigns =
      assign(assigns,
        links: links_of(assigns.item, assigns.detail),
        bar: assigns.way != nil and way_offered?(assigns.way)
      )

    ~H"""
    <Actions.refused
      id="queue-refusal"
      refusal={@refusal}
      at={~w(retry extend transition keep-work take-over)}
    />
    <div id="queue-dock" class="queue-dock">
      <%!-- A link to the page a human state asks to be opened, first and never a decision
            (`docs/design/ui.md` § The queue). --%>
      <.button
        :if={@detail[:opens] && @detail.opens.href}
        id="queue-open-page"
        variant="outline"
        fill
        chevron
        href={@detail.opens.href}
      >
        Open {@detail.opens.name}
      </.button>
      <.button
        :if={@detail[:opens] && !@detail.opens.href}
        id="queue-open-page"
        variant="outline"
        fill
        disabled
      >
        Open {@detail.opens.name} · no version yet
      </.button>
      <.later :if={!@bar} item={@item} menu={@menu} last={@last} />
      <%!-- What an approval pins is read on its ticket: this opens it. The way forward is the bar
            above (`docs/design/ui.md` § The way forward); a transition that approves or merges
            is a link to the ticket in its sheet, never a button here. --%>
      <.button
        :if={@item.kind == :approval}
        id={"review-#{@item.ticket.id}"}
        variant="outline"
        fill
        chevron
        navigate={review_href(@item, @detail)}
      >
        {review_label(@item, @detail)}
      </.button>
      <.button
        :for={{link, index} <- Enum.with_index(@links)}
        id={"review-#{@item.ticket.id}-#{index}"}
        variant="outline"
        fill
        chevron
        navigate={link.href}
      >
        {link.label}
      </.button>
      <.button
        :for={{page, index} <- Enum.with_index(other_pages(@detail))}
        id={"queue-page-#{index}"}
        variant="outline"
        fill
        chevron
        href={page.href}
      >
        Open {page.name}
      </.button>
      <WayForward.bar
        :if={@bar}
        way={@way}
        open={@way_open}
        error={@way_error}
      >
        <:later><.later item={@item} menu={@menu} last={@last} /></:later>
      </WayForward.bar>
      <.button
        :if={@item.kind == :chat}
        variant="outline"
        fill
        chevron
        navigate={~p"/chats/#{@item.detail.chat_id}"}
      >
        Open the chat
      </.button>
      <.button
        :if={@item.kind == :schedule}
        id="queue-schedule-dismiss"
        type="button"
        variant="primary"
        fill
        phx-click="schedule:dismiss"
        phx-value-id={@item.detail.id}
        phx-disable-with="Dismissing…"
      >
        Dismiss
      </.button>
      <.button
        :if={@item.kind == :schedule}
        id="queue-schedule-open"
        variant="outline"
        fill
        chevron
        navigate={schedule_path(@item)}
      >
        Open the schedule
      </.button>
      <.button
        :if={@item.kind == :accounts}
        id="queue-accounts"
        variant="outline"
        fill
        chevron
        navigate={~p"/accounts"}
      >
        Review the accounts
      </.button>
    </div>
    """
  end

  attr :item, :map, required: true

  # A proposal at reading size (`docs/design/ui.md` § The queue, *proposal*): where it came from, its
  # title and its first paragraph, what it suggests, and the whole of it one disclosure further.
  # Its words are an agent's, so they are drawn as text and as Markdown, never as markup of ours.
  defp proposal_card(assigns) do
    assigns = assign(assigns, :d, assigns.item.detail)

    ~H"""
    <section id="queue-proposal" class="queue-block queue-proposal">
      <h2 id="queue-proposal-title" class="queue-proposal-title">
        {@d.title || "Could not be read"}
      </h2>
      <p :if={@d.lead} id="queue-proposal-lead" class="queue-proposal-lead">{@d.lead}</p>
      <.notice :if={not @d.readable} tone="danger" title="This cannot be read as a proposal">
        It cannot be admitted. Decline it. {@d.reason}
      </.notice>
      <p :if={not @d.readable} id="queue-proposal-raw" class="queue-said">{@d.body}</p>
      <p :if={@d.ticket_type || @d.priority || @d.depends != []} class="queue-quiet">
        Suggests{suggested(@d)}.
      </p>
      <details :if={@d.readable and @d.body != ""} id="queue-proposal-all" class="queue-proposal-all">
        <summary class="ms-edit-summary">Read all of it ›</summary>
        <div class="doc">{ForgeWeb.Markdown.to_html(@d.body, %{})}</div>
      </details>
    </section>
    """
  end

  defp suggested(d) do
    parts =
      Enum.reject(
        [
          d.ticket_type && " type #{d.ticket_type}",
          d.priority && " #{d.priority} priority",
          d.depends != [] && " waiting on #{Enum.map_join(d.depends, ", ", &"##{&1}")}"
        ],
        &(&1 in [nil, false])
      )

    Enum.join(parts, ",")
  end

  attr :item, :map, required: true
  attr :detail, :map, required: true
  attr :drafts, :map, required: true
  attr :declining, :boolean, default: false
  attr :refusal, :map, default: nil
  attr :menu, :any, default: nil
  attr :last, :atom, default: nil
  attr :proposals, :integer, default: 0

  # The proposal's foot (`docs/design/ui.md` § The queue): where it goes (milestone, priority, a type
  # only where the project has several), what it waits on, and the decision. *Put on hold* is the face
  # of the split button and *Start now* its menu's item, disabled with its reason while the ticket
  # would wait on an open ticket or a type is not chosen. **Decline** opens a box for an optional
  # reason and its buttons become *Cancel* and *Decline*. What is typed is the page's draft, so a
  # reconnect gives it back.
  defp proposal_dock(assigns) do
    d = assigns.item.detail
    form = "qprop-#{d.artifact_id}"
    detail = assigns.detail

    depends = proposal_depends(assigns.drafts, form, d, detail.options)
    open_waits = Enum.filter(depends, &(&1.status in Forge.Tickets.Ticket.open_statuses()))
    chosen_type = Drafts.field(assigns.drafts, form, "ticket_type", d.ticket_type)
    typeless = detail.types != [] and not Enum.any?(detail.types, &(&1.name == chosen_type))

    assigns =
      assign(assigns,
        d: d,
        form: form,
        depends: depends,
        chosen_type: chosen_type,
        typeless: typeless,
        start_why:
          cond do
            typeless ->
              "Choose a type to start it."

            open_waits != [] ->
              "It waits on #{Enum.map_join(open_waits, ", ", &"##{&1.number}")}, still open."

            true ->
              nil
          end,
        priority:
          case Drafts.field(assigns.drafts, form, "priority", nil) do
            nil -> d.priority || "normal"
            chosen -> chosen
          end
      )

    ~H"""
    <Actions.refused id="queue-proposal-refusal" refusal={@refusal} at={["queue:proposal"]} />
    <form
      id="queue-proposal-form"
      phx-change="draft:change"
      phx-submit="queue:proposal"
      class="queue-proposal-form"
    >
      <input type="hidden" name="draft" value={@form} />
      <input type="hidden" name="version_id" value={@d.version_id} />
      <input
        type="hidden"
        name="depends"
        value={ForgeWeb.Components.DependsOn.join(Enum.map(@depends, & &1.number))}
      />
      <%!-- Hidden and not removed while the reason box is open: a change of the form then still
            carries what was picked, and the draft keeps it. --%>
      <div :if={@d.readable} class="queue-proposal-fields" hidden={@declining}>
        <label :if={@detail.milestones != []} class="ms-field">
          <span class="ui-field-label">Milestone</span>
          <select name="milestone_id" class="ui-field-input" aria-label="Milestone">
            <option value="">None</option>
            <option
              :for={m <- @detail.milestones}
              value={m.id}
              selected={m.id == Drafts.field(@drafts, @form, "milestone_id", nil)}
            >
              {m.name}
            </option>
          </select>
        </label>
        <label class="ms-field">
          <span class="ui-field-label">Priority</span>
          <select name="priority" class="ui-field-input" aria-label="Priority">
            <option :for={p <- ~w(high normal low)} value={p} selected={p == @priority}>
              {String.capitalize(p)}
            </option>
          </select>
        </label>
        <label :if={@detail.types != []} class="ms-field">
          <span class="ui-field-label">Type</span>
          <select name="ticket_type" class="ui-field-input" aria-label="Ticket type">
            <option value="">Choose a type</option>
            <option :for={t <- @detail.types} value={t.name} selected={t.name == @chosen_type}>
              {if t.parses, do: t.name, else: "#{t.name} — does not parse"}
            </option>
          </select>
        </label>
        <ForgeWeb.Components.DependsOn.picker
          id="queue-proposal-depends"
          chosen={@depends}
          options={@detail.options}
          add="draft:change"
          remove="queue:depends_remove"
          values={%{"form" => @form}}
          inline
        />
      </div>

      <label :if={@declining} class="ms-field">
        <span class="ui-field-label">Reason, optional</span>
        <textarea
          name="comment"
          rows="3"
          class="ui-field-input"
          id="queue-proposal-reason"
        >{Drafts.field(@drafts, @form, "comment")}</textarea>
      </label>

      <p :if={@start_why != nil and not @declining} id="queue-proposal-start-why" class="queue-quiet">
        {@start_why}
      </p>

      <div class="queue-proposal-buttons">
        <%!-- Cancel and Decline once the reason box is open; Decline alone otherwise. --%>
        <.button
          :if={@declining}
          type="button"
          variant="outline"
          size="lg"
          phx-click="queue:decline_cancel"
        >
          Cancel
        </.button>
        <.button
          :if={@declining}
          type="submit"
          name="decision"
          value="declined"
          variant="secondary"
          size="lg"
          phx-disable-with="Declining…"
        >
          Decline
        </.button>
        <.button
          :if={not @declining}
          id="queue-proposal-decline"
          type="button"
          variant="outline"
          size="lg"
          phx-click="queue:decline_open"
        >
          Decline
        </.button>
        <.split_submit
          :if={@d.readable and not @declining}
          id="queue-proposal-admit"
          face={%{label: "◆ Put on hold", name: "admit", value: "hold"}}
          items={[
            %{
              id: "queue-proposal-start",
              label: "Start now",
              name: "admit",
              value: "start",
              disabled: @start_why != nil,
              title: @start_why
            }
          ]}
          disabled={@typeless}
          size="lg"
          up
          busy="Admitting…"
        />
        <.later
          :if={not @declining}
          item={@item}
          menu={@menu}
          last={@last}
          all={if @proposals > 1, do: @proposals}
        />
      </div>
    </form>
    """
  end

  # What a proposal waits on as its dock draws it: the draft's `depends` field, else what it suggests
  # that names a ticket here, each with the ticket's status.
  defp proposal_depends(drafts, form, d, options) do
    numbers =
      case Drafts.field(drafts, form, "depends", nil) do
        nil -> d.depends
        text -> ForgeWeb.Components.DependsOn.parse(text)
      end

    by_number = Map.new(options, &{&1.number, &1})
    for n <- numbers, option = by_number[n], do: option
  end

  # The ticket's pages but the one its state asks to be opened, which leads the dock.
  defp other_pages(detail) do
    opened = detail[:opens] && detail.opens.name
    for page <- detail[:pages] || [], page.name != opened, do: page
  end

  attr :item, :map, required: true
  attr :menu, :any, default: nil
  attr :last, :atom, default: nil
  attr :all, :integer, default: nil, doc: "a proposal's: how many the menu's *all* rows snooze"

  # Later opens a menu above itself: *Skip for this pass*, which is today's skip, and the snooze's
  # times (`docs/design/ui.md` § Snoozing). An item opened from the Snoozed group is the same.
  defp later(assigns) do
    assigns =
      case assigns.menu do
        %{scope: {:item, _}} = menu ->
          assign(assigns, open: true, picking: menu.picking, at: menu.at, refusal: menu.refusal)

        _folded ->
          assign(assigns, open: false, picking: false, at: "", refusal: nil)
      end

    ~H"""
    <Snooze.anchor
      id="queue-later"
      open={@open}
      ref={@item.ref}
      picking={@picking}
      at={@at}
      refusal={@refusal}
      last={@last}
      all={@all}
    />
    """
  end

  # *· 2 of 5* after a proposal's eyebrow, its place in the pass; nothing for any other item, or
  # one opened from the Snoozed group, which has no place in it.
  defp place(%{kind: :proposal}, %QueuePass{} = pass) do
    case QueuePass.position(pass) do
      nil -> nil
      position -> " · #{position} of #{length(pass.order)}"
    end
  end

  defp place(_item, _pass), do: nil

  # The approval's way on, by the same rule as a way forward's (`review_link/5`): what it pins
  # decides where it leads.
  defp review_href(item, detail), do: approval_link(item, detail).href
  defp review_label(item, detail), do: approval_link(item, detail).label

  defp approval_link(%{project: project, ticket: ticket} = item, detail),
    do: review_link(project, ticket, change?(item), item.approve, detail[:presented])

  defp change?(%{ticket: ticket, approve: approve}),
    do: List.keymember?(approve, @changeset, 0) or Engine.approval_merges?(ticket)

  attr :pass, :map, required: true
  attr :left, :list, required: true
  attr :snoozed, :list, required: true
  attr :now, :any, required: true

  # 13d: the pass ends somewhere definite — what was decided, what is left with a way back to it —
  # and then the quiet groups, which are the list column's and follow this on a phone. **Green
  # and *End of queue* only when nothing is left**: over items left for later they said done when
  # nothing was (UX pass, A9). What is left is drawn as the *All* sheet draws it, each row the way
  # back to its item. **Only snoozed items left is the empty queue's** (`docs/design/ui.md`
  # § Snoozing): it says so, and when the first is back.
  defp ending(assigns) do
    assigns =
      assign(assigns,
        decided: MapSet.size(assigns.pass.decided),
        done: assigns.left == [],
        first: first_back(assigns.snoozed),
        tail: snoozed_tail(assigns.snoozed)
      )

    ~H"""
    <section id="queue-end" class="queue-end">
      <.eyebrow :if={@done} tone="success">End of queue</.eyebrow>
      <.eyebrow :if={!@done}>End of the pass</.eyebrow>
      <p :if={@left != []} class="queue-sentence">{length(@left)} left for later.</p>
      <p :if={@left == [] and @snoozed == []} class="queue-sentence">
        Nothing needs you. Work continues without you.
      </p>
      <p :if={@left == [] and @snoozed != []} id="queue-end-snoozed-line" class="queue-sentence">
        Nothing needs you now. {length(@snoozed)} snoozed{@tail}<.back_at
          :if={@first}
          id="queue-end-first"
          until={@first}
          now={@now}
          prefix="back at "
        />.
      </p>
      <p :if={@decided > 0} class="queue-tally">{@decided} decided</p>
      <div :if={@left != []} id="queue-left" class="queue-left">
        <.row :for={item <- @left} id={"back-#{item.key}"} item={item} pass={@pass} now={@now} />
      </div>
    </section>
    """
  end

  # What follows the count in the end's sentence when the first to come back has no time to say.
  defp snoozed_tail(snoozed) do
    if first_back(snoozed),
      do: ", the first ",
      else: " until you bring #{if length(snoozed) == 1, do: "it", else: "them"} back"
  end

  # The earliest end among the snoozes that have one, or nil when every one waits to be brought back.
  defp first_back(snoozed) do
    snoozed
    |> Enum.map(& &1.snooze.until)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  attr :id, :string, required: true
  attr :prefix, :string, required: true, doc: "for the ids of the rows: the group is drawn twice"
  attr :snoozed, :list, required: true
  attr :now, :any, required: true
  attr :refusal, :string, default: nil

  # What this person snoozed, as a group of its own (`docs/design/ui.md` § The end of the pass, and
  # *All*): the first of the quiet groups, never amber, with no count bubble and counted nowhere.
  # Each row opens the item in the pass; **Bring back** is a button beside the row, never inside
  # it, because a row that leads somewhere encloses nothing that commits (§ The affordance rule).
  # The titles are text: a ticket's, a conversation's or a schedule's own words are never markup.
  defp snoozed_group(assigns) do
    ~H"""
    <section :if={@snoozed != []} id={@id} class="queue-quiet-group queue-snoozed">
      <.eyebrow>Snoozed</.eyebrow>
      <p class="queue-quiet">
        {length(@snoozed)} snoozed. Each comes back on its own; nothing counts them until then.
      </p>
      <.error_note :if={@refusal} id={@id <> "-refusal"} class="snooze-refusal">
        {@refusal}
      </.error_note>
      <ul class="queue-snoozed-rows">
        <li :for={item <- @snoozed} class="queue-snoozed-row">
          <.list_row
            id={"#{@prefix}snoozed-#{item.key}"}
            patch={~p"/?item=#{item.key}"}
            title={row_title(item)}
            kicker={QueueItems.kind(item)}
          >
            <:aged>
              <.back_at
                id={"#{@prefix}snoozed-#{item.key}-back"}
                until={item.snooze.until}
                now={@now}
                prefix="back "
              />
            </:aged>
            <:meta>{row_meta(item)}</:meta>
          </.list_row>
          <.button
            id={"#{@prefix}bring-back-#{item.key}"}
            type="button"
            variant="outline"
            size="md"
            phx-click="snooze:bring-back"
            phx-value-ref={item.ref}
          >
            Bring back
          </.button>
        </li>
      </ul>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :prefix, :string, required: true, doc: "for the ids of the lines: the group is drawn twice"
  attr :digest, :list, required: true
  attr :now, :any, required: true

  # Prose, not items: no mark, no answer rows, no accent, because nothing here is waiting on
  # anyone. Each line leads to its ticket, where the question is answered — see docs/design/ui.md
  # § Not waiting on you.
  defp digest(assigns) do
    ~H"""
    <section :if={@digest != []} id={@id} class="queue-quiet-group">
      <.eyebrow>Not waiting on you</.eyebrow>
      <p class="queue-quiet">{digest_sentence(@digest)}</p>
      <ul>
        <li :for={item <- @digest} id={"#{@prefix}assumption-#{item.question.id}"}>
          <.link navigate={destination(item)} class="queue-quiet-line">
            <span class="queue-quiet-head">
              <span>{item.question.text}</span>
              <span class="queue-quiet-age">{Format.ago(item.since, @now)}</span>
            </span>
            <span>Assumed: {item.question.assumption}</span>
            <span class="queue-quiet-ref">{item.project}#{item.ticket.number}</span>
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :open, :list, required: true
  attr :projects, :map, required: true
  attr :now, :any, required: true

  # The Tickets list's own rows (`ForgeWeb.ProjectTickets.list/1`), each naming its project and
  # linking into it, usage whenever there is one. One list, newest change first, with no cap: the
  # rows come ordered from `ProjectTickets.rows/2`, and nothing here decides which are shown.
  defp open_tickets(assigns) do
    ~H"""
    <section :if={@open != []} id={@id} class="queue-quiet-group">
      <.eyebrow>Open tickets</.eyebrow>
      <ProjectTickets.list
        id={"#{@id}-rows"}
        rows={@open}
        named={@projects}
        usage_always
        now={@now}
      />
    </section>
    """
  end

  attr :id, :string, required: true
  attr :held, :list, required: true
  attr :projects, :map, required: true
  attr :now, :any, required: true

  # The tickets on hold with a decision waiting, as the Tickets list draws a held ticket: quiet,
  # never amber, its latest line naming what waits (`ProjectTickets.rows/2`, `held:`). The decision
  # is made on the ticket's page, which each row leads to; nothing here is an item or is counted.
  defp held_tickets(assigns) do
    ~H"""
    <section :if={@held != []} id={@id} class="queue-quiet-group">
      <.eyebrow>On hold</.eyebrow>
      <ProjectTickets.list
        id={"#{@id}-rows"}
        rows={@held}
        named={@projects}
        usage_always
        now={@now}
      />
    </section>
    """
  end

  defp destination(%{kind: :chat} = item), do: ~p"/chats/#{item.detail.chat_id}"
  defp destination(item), do: ~p"/tickets/#{item.project}/#{item.ticket.number}"

  # The item's eyebrow: its kind and where it is. An assumption in the same card is named apart
  # rather than added to what is waiting.
  defp kind_label(%{kind: :questions, questions: questions, version: version} = item) do
    optional = Enum.count(questions, &(not &1.blocking))

    label =
      if optional == 0,
        do: QueueItems.kind(item),
        else: "#{QueueItems.kind(item)} · #{optional} optional"

    "#{label} · #{version.artifact.name} v#{version.version}"
  end

  defp kind_label(%{kind: :approval} = item),
    do: "approval · #{item.ticket.state} → #{item.detail["to"]}"

  defp kind_label(%{kind: :access} = item),
    do: "access asked · #{item.detail.state} ##{item.detail.attempt}"

  defp kind_label(%{kind: :proposal}), do: "proposal"
  defp kind_label(item), do: QueueItems.kind(item)

  defp sentence(%{kind: :questions, questions: [question]}), do: question.text

  defp sentence(%{kind: :questions} = item),
    do:
      "#{length(item.questions)} questions about #{item.version.artifact.name} v#{item.version.version}."

  # What it said, not what it is: a conversation waiting on you is waiting with its last reply
  # on screen, and that reply is the thing you are deciding about.
  defp sentence(%{kind: :access, detail: %{request: request}}),
    do: ForgeWeb.AccessWords.sentence(request)

  defp sentence(%{kind: :chat, detail: %{access: %{} = request}}),
    do: ForgeWeb.AccessWords.chat_sentence(request)

  defp sentence(%{kind: :chat} = item) do
    case item.detail.questions do
      [] -> first_line(item.detail.text)
      [question] -> question.text
      questions -> "#{length(questions)} questions: #{hd(questions).text}"
    end
  end

  defp sentence(%{kind: :approval} = item),
    do: "#{item.ticket.title} is ready to move to #{item.detail["to"]}."

  defp sentence(%{kind: :stuck, detail: %{reason: reason}} = item) when is_binary(reason),
    do: "#{item.ticket.title} is stuck: #{reason}."

  defp sentence(%{kind: :stuck} = item),
    do: "#{item.ticket.title} is stuck and needs a way forward."

  defp sentence(%{kind: :review} = item), do: "#{item.ticket.title} is waiting for your review."

  # A schedule's alert says which schedule, what happened and why, as the Workflow view does. The
  # words come from a repository, so they are text and nothing else.
  defp sentence(%{kind: :schedule, detail: %{problem_kind: :switched_off} = d}),
    do: "Schedule #{d.name} switched itself off: #{d.reason}."

  defp sentence(%{kind: :schedule, detail: d}),
    do: "Schedule #{d.name} could not admit its ticket: #{d.reason}."

  # Where it came from: a ticket with its title and state, or the conversation by its opening.
  defp sentence(%{kind: :proposal, detail: %{source: %{kind: "ticket", ticket: %{} = ticket}}}),
    do: "From ticket ##{ticket.number} · #{ticket.title} · #{ticket.state}."

  defp sentence(%{kind: :proposal, detail: %{source: %{words: words}}}), do: "From #{words}."

  defp sentence(%{kind: :accounts, count: 1}), do: "1 account waits to be approved."
  defp sentence(%{kind: :accounts, count: count}), do: "#{count} accounts wait to be approved."

  defp first_line(nil), do: "It is waiting for you."

  defp first_line(text) do
    text
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.slice(0, 160)
  end

  defp digest_sentence([_one]), do: "1 assumption was stated and work continued."

  defp digest_sentence(digest),
    do: "#{length(digest)} assumptions were stated and work continued."

  defp push(event, params, socket), do: {:noreply, PushEvents.handle(event, params, socket)}
end
