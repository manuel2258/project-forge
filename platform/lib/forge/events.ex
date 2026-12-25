defmodule Forge.Events do
  @moduledoc """
  The event log, append-only by trigger but for the harness's own stream, which the sweep deletes
  once a job is old (`docs/design/storage.md` § Retention and archiving). Every mutation in the platform writes
  an event in the same transaction; contexts build an `Ecto.Multi` and call `log/4` on it.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.Events.Event
  alias Forge.Repo

  @type actor ::
          :system
          | {:user, String.t()}
          | {:user, String.t(), Forge.Actor.via()}
          | {:job, String.t()}
          | {:api, String.t(), String.t()}

  @doc """
  Adds an event insert to `multi` under `name`. `attrs` may hold `:project_id`, `:ticket_id`,
  `:job_id` and `:payload`; `payload` may also be a function of the multi's changes so far, for
  events that reference rows inserted earlier in the same transaction.

  `project_id` is filled in from the ticket or the job when the caller does not pass it, so
  reads can be scoped to membership without thirty call sites having to remember. A caller with
  neither is a node-wide event and stays null.
  """
  @spec log(Multi.t(), atom(), String.t(), actor(), map() | (map() -> map())) :: Multi.t()
  def log(%Multi{} = multi, name, type, actor, attrs \\ %{}) do
    Multi.insert(multi, name, fn changes ->
      attrs = if is_function(attrs, 1), do: attrs.(changes), else: attrs

      Event.changeset(
        %Event{},
        attrs |> with_project() |> Map.merge(%{type: type, actor: encode_actor(actor)})
      )
    end)
  end

  @doc "Inserts one event outside any other transaction."
  @spec append(String.t(), actor(), map()) :: {:ok, Event.t()} | {:error, Ecto.Changeset.t()}
  def append(type, actor, attrs \\ %{}) do
    %Event{}
    |> Event.changeset(
      attrs
      |> with_project()
      |> Map.merge(%{type: type, actor: encode_actor(actor)})
    )
    |> Repo.insert()
  end

  # Derived once, here, rather than at every call site. Both lookups run inside the caller's
  # transaction, so a ticket or job inserted earlier in the same multi is already visible.
  defp with_project(attrs) do
    case {project_key(attrs), attrs[:ticket_id] || attrs["ticket_id"],
          attrs[:job_id] || attrs["job_id"]} do
      {nil, ticket_id, _job_id} when is_binary(ticket_id) ->
        Map.put(attrs, :project_id, lookup(Forge.Tickets.Ticket, ticket_id))

      {nil, _ticket_id, job_id} when is_binary(job_id) ->
        Map.put(attrs, :project_id, lookup(Forge.Jobs.Job, job_id))

      _already_set_or_node_wide ->
        attrs
    end
  end

  defp project_key(attrs), do: attrs[:project_id] || attrs["project_id"]

  defp lookup(schema, id) do
    Repo.one(from(r in schema, where: r.id == ^id, select: r.project_id))
  end

  # **Recorded, and not listed.** A job that opens three hundred files writes three hundred of
  # these, and every list of events here is something an operator reads: the job page, the ticket's
  # latest events, a project's feed, a chat. `docs/design/archive.md` § What is recorded says the
  # operator sees the count and nothing else (the job page's, and no list), so the lists leave them
  # out and `archive_reads/1` is the one way to read them.
  #
  # **A command's steps are left out for the same reason** (`Forge.Jobs.Steps`): one event a step,
  # drawn as a table on the command's page and read by `command_step_events/1`.
  @unlisted ["job.archive_read", "command.step", "command.steps_unrecorded"]

  @doc "The events of one job that record which archive versions it opened, oldest first."
  @spec archive_reads(String.t()) :: [Event.t()]
  def archive_reads(job_id) do
    Repo.all(
      from(e in Event,
        where: e.job_id == ^job_id and e.type == "job.archive_read",
        order_by: e.seq
      )
    )
  end

  @doc "The step events of one command, oldest first (`Forge.Jobs.Steps`)."
  @spec command_step_events(String.t()) :: [Event.t()]
  def command_step_events(job_id), do: command_step_events_many([job_id])

  @doc "The step events of several commands, oldest first."
  @spec command_step_events_many([String.t()]) :: [Event.t()]
  def command_step_events_many(job_ids) do
    Repo.all(
      from(e in Event,
        where: e.job_id in ^job_ids and e.type in ["command.step", "command.steps_unrecorded"],
        order_by: e.seq
      )
    )
  end

  @doc """
  The newest `limit` listed events of a ticket, newest first: a page that shows the last few asks
  for them, and not for the log to take them from (`docs/design/storage.md` § Retention and archiving).
  """
  @spec newest_for_ticket(String.t(), pos_integer()) :: [Event.t()]
  def newest_for_ticket(ticket_id, limit) do
    Repo.all(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type not in ^@unlisted,
        order_by: [desc: e.seq],
        limit: ^limit
      )
    )
  end

  @doc "Every event of one type of a ticket, oldest first."
  @spec of_type_for_ticket(String.t(), String.t()) :: [Event.t()]
  def of_type_for_ticket(ticket_id, type) do
    Repo.all(
      from(e in Event, where: e.ticket_id == ^ticket_id and e.type == ^type, order_by: e.seq)
    )
  end

  @doc """
  What the merge queue did to a ticket, oldest first, and the merge it ended in — and nothing for a
  ticket the queue never held, so a merge on a workflow that queues nothing has no story here.
  `starts_with`, not `LIKE`: `_` is a wildcard there.
  """
  @spec merge_queue_for_ticket(String.t()) :: [Event.t()]
  def merge_queue_for_ticket(ticket_id) do
    events =
      Repo.all(
        from(e in Event,
          where: e.ticket_id == ^ticket_id,
          where: fragment("starts_with(?, 'merge_queue.')", e.type) or e.type == "ticket.merged",
          order_by: e.seq
        )
      )

    if Enum.any?(events, &String.starts_with?(&1.type, "merge_queue.")), do: events, else: []
  end

  @doc """
  The newest `limit` of a ticket's events of `types`, newest first, where a `ticket.admitted` counts
  only when a schedule made it (its payload names one): a person's own admission is the ticket's
  first line.
  """
  @spec said_for_ticket(String.t(), [String.t()], pos_integer()) :: [Event.t()]
  def said_for_ticket(ticket_id, types, limit) do
    Repo.all(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type in ^types,
        where:
          e.type != "ticket.admitted" or
            fragment("jsonb_typeof(?->'schedule') = 'object'", e.payload),
        order_by: [desc: e.seq],
        limit: ^limit
      )
    )
  end

  @doc """
  What the push rule refused a job's push for, the newest of them: `paths` (at most 30, each cut at
  120), `count` and `ref`, or nil when no push of the job was refused
  (`docs/design/own-workflow.md` § The push rule).
  """
  @spec push_refusal(String.t()) :: map() | nil
  def push_refusal(job_id) do
    Repo.one(
      from(e in Event,
        where: e.job_id == ^job_id and e.type == "job.push_refused",
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
      )
    )
  end

  @doc "A ticket's answers that have an attachment row, oldest first."
  @spec answered_with_files(String.t()) :: [Event.t()]
  def answered_with_files(ticket_id) do
    Repo.all(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type == "question.answered",
        where:
          fragment(
            "EXISTS (SELECT 1 FROM attachments a WHERE a.to_event_seq = ?)",
            e.seq
          ),
        order_by: e.seq
      )
    )
  end

  @typedoc "Paging for a whole-log read: the newest `limit` events with `seq` below `before`, either alone applying alone."
  @type paging :: [limit: pos_integer(), before: pos_integer()]

  @doc """
  A ticket's listed events, oldest first. `paging` (`limit:`, `before:`) reads only the newest
  `limit` below `before` — the API's `limit` and `before` (`docs/design/api-and-ui.md`); with
  neither it is the whole log, which the CLI's printout still wants.
  """
  @spec for_ticket(String.t(), paging()) :: [Event.t()]
  def for_ticket(ticket_id, paging \\ []) do
    from(e in Event, where: e.ticket_id == ^ticket_id and e.type not in ^@unlisted)
    |> paged(paging)
  end

  @doc "A job's listed events, oldest first, paged as `for_ticket/2` is."
  @spec for_job(String.t(), paging()) :: [Event.t()]
  def for_job(job_id, paging \\ []) do
    from(e in Event, where: e.job_id == ^job_id and e.type not in ^@unlisted)
    |> paged(paging)
  end

  defp paged(query, []), do: Repo.all(from(e in query, order_by: e.seq))

  defp paged(query, paging) do
    query = if before = paging[:before], do: from(e in query, where: e.seq < ^before), else: query

    query =
      if limit = paging[:limit],
        do: from(e in query, order_by: [desc: e.seq], limit: ^limit),
        else: from(e in query, order_by: e.seq)

    query |> Repo.all() |> Enum.sort_by(& &1.seq)
  end

  @doc """
  The events of one job of exactly these `types`, oldest first. A reader that folds a job's log for
  some of its types asks for those and no others: the job's whole stream is most of its rows
  (`docs/design/storage.md` § Retention and archiving). Never the unlisted types.
  """
  @spec for_job_types(String.t(), [String.t()], non_neg_integer()) :: [Event.t()]
  def for_job_types(job_id, types, after_seq \\ 0) do
    Repo.all(
      from(e in Event,
        where: e.job_id == ^job_id and e.type in ^types and e.type not in ^@unlisted,
        where: e.seq > ^after_seq,
        order_by: e.seq
      )
    )
  end

  @doc "The newest event of `type` for a job, or nil."
  @spec latest_for_job(String.t(), String.t()) :: Event.t() | nil
  def latest_for_job(job_id, type) do
    Repo.one(
      from(e in Event,
        where: e.job_id == ^job_id and e.type == ^type,
        order_by: [desc: e.seq],
        limit: 1
      )
    )
  end

  # The events that put a ticket in the state it rests in. Audited against every
  # `Tickets.put_progress/4` that writes `state:`: `ticket.admitted` (the initial state) and
  # `transition.taken`, which every move writes whatever took it (`Forge.Engine.put_move/8`): a
  # declared transition or a jump (`"jump" => true`). `ticket.handed_back`
  # re-enters the state a take-over was handed back into: a hand-back to another state is followed
  # by its own `transition.taken`, and one to the same state runs it again, so the latest of the
  # three is always the one that began the stay. **Left out on purpose**: `ticket.retried`,
  # `ticket.stuck`/`unstuck`, `ticket.restored`, `ticket.work_kept` and `approval.requested` begin
  # a *wait* (`Forge.Queue`'s marks) and leave the state where it was, so a ticket stuck and
  # retried is still in the state it entered an hour ago.
  @entering ["ticket.admitted", "transition.taken", "ticket.handed_back"]

  @doc """
  When the ticket entered the state it is in: the time of the latest event that put it there
  (`@entering`), or nil for a ticket with no such event. The *now* card's *in refining for 14m*.
  """
  @spec entered_state_at(String.t()) :: DateTime.t() | nil
  def entered_state_at(ticket_id) do
    Repo.one(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type in ^@entering,
        order_by: [desc: e.seq],
        limit: 1,
        select: e.inserted_at
      )
    )
  end

  @doc """
  The newest `job.harness.text` of a job that is the agent's own, or nil: a subagent's report to
  its agent (`parent_tool_use_id` set) is left out, as `Forge.Tickets.Doing.said/1` leaves it out
  of a ticket's last line.
  """
  @spec latest_text_for_job(String.t()) :: Event.t() | nil
  def latest_text_for_job(job_id) do
    Repo.one(
      from(e in Event,
        where: e.job_id == ^job_id and e.type == "job.harness.text",
        where: fragment("(? ->> 'parent_tool_use_id') IS NULL", e.payload),
        order_by: [desc: e.seq],
        limit: 1
      )
    )
  end

  @doc """
  The oldest event of `type` for a job, or nil.

  The mirror of `latest_for_job/2`, for the facts a job's *first* event settles: who opened a
  conversation, which is the actor every transition it asks for is attributed to
  (`docs/design/conversations.md` § Taking a transition).
  """
  @spec earliest_for_job(String.t(), String.t()) :: Event.t() | nil
  def earliest_for_job(job_id, type) do
    Repo.one(
      from(e in Event,
        where: e.job_id == ^job_id and e.type == ^type,
        order_by: [asc: e.seq],
        limit: 1
      )
    )
  end

  @doc """
  The `transition.taken` events of a ticket that were **jumps**, oldest first
  (`docs/design/workflow-grammar-v1.md` § Jumping): what Steps draws between the visits a jump
  splits.
  """
  @spec jumps_for_ticket(String.t()) :: [Event.t()]
  def jumps_for_ticket(ticket_id) do
    Repo.all(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type == "transition.taken",
        where: fragment("?->>'jump' = 'true'", e.payload),
        order_by: e.seq
      )
    )
  end

  @doc """
  Where each job's creation was written in the ticket's log: `%{job_id => seq}`.

  Every job Steps draws has such an event, written in the transaction that made its row, but not
  one type of it: a workflow agent job logs `job.created`, a step conversation `chat.opened`, a
  command an agent invoked `command.invoked` (its `job_id` is the *agent's*; the command's is
  `payload.command_job_id`) and the commands of a command state one `commands.started` that names
  them all in `payload.jobs`, so they share a `seq`. Reading `job_id` of `command.invoked` or
  `commands.started` would put the agent at its last command's place, which is why neither is.
  `events.inserted_at` is whole seconds, so `seq` is what orders a job against a jump or an update
  step's visit (`ForgeWeb.TicketLive`).
  """
  @spec job_created_seqs(String.t()) :: %{String.t() => integer()}
  def job_created_seqs(ticket_id) do
    from(e in Event,
      where: e.ticket_id == ^ticket_id,
      where: e.type in ["job.created", "chat.opened", "command.invoked", "commands.started"],
      order_by: e.seq,
      select:
        {e.type, e.job_id, e.seq, fragment("?->>'command_job_id'", e.payload),
         fragment("?->'jobs'", e.payload)}
    )
    |> Repo.all()
    |> Enum.flat_map(fn
      {"command.invoked", _parent, seq, command_job_id, _jobs} -> [{command_job_id, seq}]
      {"commands.started", _none, seq, _id, jobs} -> Enum.map(List.wrap(jobs), &{&1, seq})
      {_type, job_id, seq, _id, _jobs} -> [{job_id, seq}]
    end)
    |> Map.new()
  end

  @doc "The newest node-wide event of `type` (one with no ticket and no job), or nil."
  @spec latest_for_node(String.t()) :: Event.t() | nil
  def latest_for_node(type) do
    Repo.one(
      from(e in Event,
        where: e.type == ^type and is_nil(e.ticket_id) and is_nil(e.job_id),
        order_by: [desc: e.seq],
        limit: 1
      )
    )
  end

  @doc "The newest event of `type` for a ticket, or nil."
  @spec latest_for_ticket(String.t(), String.t()) :: Event.t() | nil
  def latest_for_ticket(ticket_id, type) do
    Repo.one(
      from(e in Event,
        where: e.ticket_id == ^ticket_id and e.type == ^type,
        order_by: [desc: e.seq],
        limit: 1
      )
    )
  end

  @doc """
  The newest events of a project, newest first.

  This reads the denormalised `project_id` rather than joining through the ticket. The join was
  what made a project's own events — `project.registered`, a membership change — unreachable,
  because they have no ticket; and once reads are scoped to membership, an event nothing can
  attribute to a project is an event nothing can decide the visibility of.
  """
  @spec for_project(String.t(), pos_integer()) :: [Event.t()]
  def for_project(project_id, limit) do
    Repo.all(
      from(e in Event,
        where: e.project_id == ^project_id and e.type not in ^@unlisted,
        order_by: [desc: e.seq],
        limit: ^limit
      )
    )
  end

  @topic "tickets"

  @doc """
  Tells subscribers that `ticket_id` changed. Pages reload on it.

  It also tells the frame's queue count, on `"queue"`, which project the change was in
  (`subscribe_queue/0`). The ticket's project is read here, once, at the sender, so that each of
  the frames listening can decide from the message alone whether it is one of theirs before it
  reads anything (`CLAUDE.md` § Rules). A ticket that is gone has no project, and nothing to recount.
  """
  @spec notify(String.t() | nil) :: :ok
  def notify(ticket_id) do
    Phoenix.PubSub.broadcast(Forge.PubSub, @topic, {:ticket_changed, ticket_id})

    case ticket_id && lookup(Forge.Tickets.Ticket, ticket_id) do
      nil -> :ok
      project_id -> queue_changed(project_id)
    end
  end

  @doc "Subscribes the caller to `{:ticket_changed, ticket_id}` messages for every ticket."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Forge.PubSub, @topic)

  @doc """
  Tells the pages drawing one project's milestones that something about them changed
  (`{:project_changed, project_id}`), on a topic of that project alone — so a page subscribed to
  its own project does no work for any other's (`CLAUDE.md` § Rules). A ticket's own changes are
  `notify/1`'s; this is for what has no ticket: a milestone made, renamed, marked, closed, moved.
  """
  @spec notify_project(String.t()) :: :ok
  def notify_project(project_id) when is_binary(project_id) do
    Phoenix.PubSub.broadcast(
      Forge.PubSub,
      project_topic(project_id),
      {:project_changed, project_id}
    )
  end

  @doc """
  Tells the pages drawing one project's schedules, and the queues that may hold one's alert, that a
  schedule changed (`docs/design/schedules.md` § Alerts). A schedule has no ticket to notify, so
  the project's own topic and the queue's carry it.
  """
  @spec notify_schedules(String.t()) :: :ok
  def notify_schedules(project_id) when is_binary(project_id) do
    notify_project(project_id)
    queue_changed(project_id)
  end

  @doc "Subscribes the caller to `{:project_changed, project_id}` for that one project."
  @spec subscribe_project(String.t()) :: :ok | {:error, term()}
  def subscribe_project(project_id) when is_binary(project_id),
    do: Phoenix.PubSub.subscribe(Forge.PubSub, project_topic(project_id))

  defp project_topic(project_id), do: "project:" <> project_id

  @chats_topic "chats"

  @doc """
  Tells the lists of conversations that one changed, and which project and ticket it is in.

  A no-op for any job that is not a chat: the lists draw nothing else, and a workflow job says
  everything it has to on the ticket's own topic. The ids travel with the message so that a list
  can decide from the head of its clause whether the change is one it shows, before it reads
  anything (`CLAUDE.md` § Rules: a handler on a global topic filters before it does any work).
  """
  #
  # **The queue hears it only when `queue: true`**, the default. A conversation waiting on its
  # reader is a queue item, so a change in whether it waits is the queue's too — but every
  # signed-in page on the node hears the queue's topic and recounts on it, and a reply streaming
  # one content block at a time changes nothing the queue draws: a conversation waits once its
  # turn has ended, and `Forge.Conversations.record_turn/2` says so then
  # (`Forge.Jobs.record_harness_event/2` passes `queue: false`).
  @spec notify_chat(map(), keyword()) :: :ok
  def notify_chat(job, opts \\ [])

  def notify_chat(%{kind: :chat, id: id, project_id: project_id, ticket_id: ticket_id}, opts) do
    Phoenix.PubSub.broadcast(
      Forge.PubSub,
      @chats_topic,
      {:chat_changed, id, project_id, ticket_id}
    )

    if Keyword.get(opts, :queue, true), do: queue_changed(project_id), else: :ok
  end

  def notify_chat(_job, _opts), do: :ok

  @doc "Subscribes the caller to `{:chat_changed, id, project_id, ticket_id}` for every chat."
  @spec subscribe_chats() :: :ok | {:error, term()}
  def subscribe_chats, do: Phoenix.PubSub.subscribe(Forge.PubSub, @chats_topic)

  @queue_topic "queue"

  @doc "Tells every queue that something in `project_id` may have changed: a request for access, say."
  @spec notify_queue(String.t()) :: :ok
  def notify_queue(project_id), do: queue_changed(project_id)

  defp queue_changed(project_id),
    do: Phoenix.PubSub.broadcast(Forge.PubSub, @queue_topic, {:queue_changed, project_id})

  @doc """
  Subscribes the caller to `{:queue_changed, project_id}`: something in that project may have
  joined or left somebody's queue. The frame's count hears it (`ForgeWeb.Frame`); it carries the
  project and nothing else, so a listener matches it against its own projects before any read.
  """
  @spec subscribe_queue() :: :ok | {:error, term()}
  def subscribe_queue, do: Phoenix.PubSub.subscribe(Forge.PubSub, @queue_topic)

  @doc """
  Tells everything that draws a job that it changed: the ticket's pages, and the lists of
  conversations when the job is one. Where a job's state changes, rather than something being said.
  """
  @spec notify_changed(map()) :: :ok
  def notify_changed(job) do
    notify(job.ticket_id)
    notify_chat(job)
    notify_credentials([Map.get(job, :credential_id)])
  end

  @credentials_topic "credentials"

  @doc """
  Tells `/usage` that a run started or ended on these credentials, or that a window report arrived
  for one (`{:credentials_changed, ids}` on `"credentials"`, ticket 116). **No owner is looked up
  here**: the message carries the credential ids and nothing else, and each listener keeps the ids
  it draws and drops the message when none is among them, before reading anything (`CLAUDE.md`
  § Rules). Nils are dropped, and an empty list sends nothing — a command's run has no credential.
  Always sent after the transaction that changed it has committed.
  """
  @spec notify_credentials([String.t() | nil]) :: :ok
  def notify_credentials(ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        :ok

      ids ->
        Phoenix.PubSub.broadcast(Forge.PubSub, @credentials_topic, {:credentials_changed, ids})
    end
  end

  @doc """
  Tells `/usage` that this user has a credential more or fewer: one was added or revoked
  (`{:credentials_owner, user_id}` on `"credentials"`). A page draws the ids it drew last, so a
  credential it has never drawn cannot be found by `notify_credentials/1`; this one carries the
  owner, which the page matches against itself before it reads anything. Always sent after the
  transaction that changed it has committed.
  """
  @spec notify_credentials_owner(String.t()) :: :ok
  def notify_credentials_owner(user_id),
    do: Phoenix.PubSub.broadcast(Forge.PubSub, @credentials_topic, {:credentials_owner, user_id})

  @doc """
  Subscribes the caller to `{:credentials_changed, ids}` and `{:credentials_owner, user_id}` for
  every credential on the node.
  """
  @spec subscribe_credentials() :: :ok | {:error, term()}
  def subscribe_credentials, do: Phoenix.PubSub.subscribe(Forge.PubSub, @credentials_topic)

  @doc """
  Tells a page watching one job that an event arrived, with the event itself.

  Per job rather than on the global topic, deliberately: `CLAUDE.md` says a handler subscribed to
  a global topic filters before it does any work, and a page appending live output would be woken
  by every event on the node. Per-job, that filtering is the subscription — a page is only sent
  what it is showing. The event travels with the message so the page appends instead of
  reloading, which is what makes output arrive as it is produced.
  """
  @spec notify_job(String.t(), Event.t()) :: :ok
  def notify_job(job_id, %Event{} = event) do
    Phoenix.PubSub.broadcast(Forge.PubSub, job_topic(job_id), {:job_event, job_id, event})
  end

  @doc "Subscribes the caller to `{:job_event, job_id, event}` for one job."
  @spec subscribe_job(String.t()) :: :ok | {:error, term()}
  def subscribe_job(job_id), do: Phoenix.PubSub.subscribe(Forge.PubSub, job_topic(job_id))

  @doc "Stops the caller hearing one job's events, when a page moves on to another job."
  @spec unsubscribe_job(String.t()) :: :ok
  def unsubscribe_job(job_id), do: Phoenix.PubSub.unsubscribe(Forge.PubSub, job_topic(job_id))

  defp job_topic(job_id), do: "job:" <> job_id

  @doc """
  A tool call as one bounded line: its tool's name, then its input as the harness sent it. The
  agent wrote both, so a name that is not text is left out rather than raised on.
  """
  @spec tool_summary(term(), term()) :: String.t()
  def tool_summary(name, input) do
    name = if is_binary(name), do: name, else: ""
    "#{name} #{input |> Jason.encode!() |> String.slice(0, 160)}"
  end

  # *five-hour limit, resets 14:00 UTC*, *weekly limit, resets Mon 14:00 UTC* (`seven_day`), *usage
  # limit* for a type nobody knows; no reset when none was given.
  defp limit_sentence(payload) do
    {name, format} =
      case payload["rate_limit_type"] do
        "five_hour" -> {"five-hour limit", "%H:%M UTC"}
        "seven_day" -> {"weekly limit", "%a %H:%M UTC"}
        _unknown -> {"usage limit", "%H:%M UTC"}
      end

    case ForgeCore.RateLimit.at(payload["resets_at"]) do
      nil -> name
      reset -> name <> ", resets " <> Calendar.strftime(reset, format)
    end
  end

  defp with_note(sentence, note, bound) when is_binary(note) and note != "",
    do: sentence <> " · " <> bounded(note, 200, bound)

  defp with_note(sentence, _no_note, _bound), do: sentence

  @doc "A one-line, bounded rendering of an event's payload for lists and logs."
  @spec summary(Event.t()) :: String.t()
  def summary(%Event{} = event), do: describe(event, :bounded)

  @doc """
  The same rendering unbounded, for a page that wraps and clips the line itself — the job's
  stream, which shows the first 200 characters and opens the rest in place (`ForgeWeb.Actions.clip/1`,
  `docs/design/ui.md` § Activity). Whole here where `summary/1` cuts them short: an agent's text,
  a message, and a payload with no sentence of its own. A tool call is not among them: that page
  draws it as an action line (`ForgeWeb.Actions`), never as this.
  """
  @spec detail(Event.t()) :: String.t()
  def detail(%Event{} = event), do: describe(event, :whole)

  defp describe(%Event{type: "job.harness.text", payload: %{"text" => text}}, bound),
    do: bounded(text, 200, bound)

  # A person's snooze of an item of their queue, or bringing it back (`docs/design/ui.md` § Snoozing):
  # said with no viewer in it, `Forge.Queue.Words.line/3` being what a page says it with.
  defp describe(%Event{type: type, payload: payload, inserted_at: at}, _bound)
       when type in ["queue.snoozed", "queue.brought_back"],
       do: Forge.Queue.Words.sentence(type, payload, at, :they)

  defp describe(
         %Event{type: "job.harness.tool_use", payload: %{"name" => name, "input" => input}},
         _bound
       ),
       do: tool_summary(name, input)

  defp describe(
         %Event{type: "job.harness.tool_result", payload: %{"bytes" => bytes} = p},
         _bound
       ),
       do: "#{bytes} bytes#{if p["is_error"], do: " (error)"}"

  defp describe(%Event{type: "job.harness.finished", payload: p}, _bound),
    do: "#{p["subtype"]} · #{p["num_turns"]} turns · session total $#{p["total_cost_usd"]}"

  defp describe(%Event{type: "job.harness.started", payload: p}, _bound),
    do: "#{p["model"]} · session #{p["session_id"]}"

  # What the worker read of the job's memory (`docs/design/claude-code-events.md` § Memory), in
  # the words the job's header and a conversation's now line use (`Forge.Jobs.Memory`).
  defp describe(%Event{type: "job.harness.memory", payload: payload}, _bound),
    do: Forge.Jobs.Memory.sentence(payload)

  # A harness that has not said it started: how long, whether the worker gave up, the last thing
  # it wrote and — so the row says whether memory is why — what the job holds against its ceiling.
  defp describe(%Event{type: "job.harness.starting", payload: p}, _bound) do
    [
      "not started after #{p["waited_s"]}s#{if p["gave_up"] == true, do: ", gave up"}",
      last_line(p["stderr"]),
      Forge.Jobs.Memory.snapshot(p["memory"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # A usage limit and a swap of credentials, in words and **naming nobody**: the credential's id,
  # its name and its owner are not on any member's Activity (`docs/design/credentials.md` § Swapping
  # a credential in place, `docs/design/ui.md` § Activity).
  defp describe(%Event{type: "job.rate_limited", payload: payload}, _bound),
    do: limit_sentence(payload)

  defp describe(%Event{type: "job.credential_changed"}, _bound), do: "moved to another credential"

  defp describe(%Event{type: "job.harness.switching", payload: %{"state" => state}}, _bound)
       when state in ["asking", "none", "no_answer"] do
    case state do
      "asking" -> "limited · switching credential"
      "none" -> "no other credential is free"
      "no_answer" -> "no answer in time"
    end
  end

  # A machine stopping for an update (`docs/design/worker-tier.md` § Updating a permanent
  # machine). **Neither names the machine**, which is its owner's and may be nobody on the
  # ticket's: only that it stopped to update, and that the work resumes.
  defp describe(%Event{type: "job.hibernated", payload: %{"reason" => "update"}}, _bound),
    do: "its machine stopped to update; it resumes where it left off"

  defp describe(
         %Event{type: "job.interrupted", payload: %{"reason" => "worker_updating"}},
         _bound
       ),
       do: "its machine stopped to update; it resumes, a command from the start"

  defp describe(%Event{type: "chat.ended", payload: %{"reason" => "update"}}, _bound),
    do: "its machine stopped to update; a message carries it on"

  # Without this a message renders as an inspected map, which is how a conversation's own words
  # would read in the timeline and the queue.
  defp describe(%Event{type: "chat.message", payload: %{"text" => text}}, bound),
    do: bounded(text, 200, bound)

  defp describe(%Event{type: "chat.turn", payload: %{"turn" => turn}}, _bound), do: "turn #{turn}"

  # The record of the retention sweep that ticket 114 retired, still in the log for good: counts and
  # days, which is all it carries. The archive's own `job.swept` (below) has no days.
  defp describe(%Event{type: "job.swept", payload: %{"removed" => n, "days" => days}}, _bound),
    do: "#{n} harness events removed #{days} days after the job ended"

  # What the archive left in a job's stream when its ticket or conversation was archived
  # (`docs/design/storage.md` § Retention and archiving): the same sweep, on the archive's day.
  defp describe(
         %Event{type: "job.swept", payload: %{"removed" => n, "archived" => true}},
         _bound
       ),
       do: "#{n} harness events removed when it was archived"

  # The archive and its undoing, in counts: the sizes are the details' notice's. An unpack names
  # who did it in Activity by the event's actor.
  defp describe(%Event{type: type, payload: %{"packed" => packed} = p}, _bound)
       when type in ["ticket.archived", "chat.archived"] do
    parts = [files(packed, "packed"), files(p["removed"], "removed"), files(p["kept"], "kept")]

    case Enum.reject(parts, &is_nil/1) do
      [] -> "archived: no file to pack or remove"
      parts -> "archived: " <> Enum.join(parts, ", ")
    end
  end

  defp describe(%Event{type: type, payload: %{"restored" => n, "until" => until}}, _bound)
       when type in ["ticket.unpacked", "chat.unpacked"],
       do: "unpacked #{count(n, "file")} until #{day(until)}"

  defp describe(
         %Event{type: "events.swept", payload: %{"removed" => n, "jobs" => jobs, "days" => days}},
         _bound
       ),
       do: "#{n} harness events of #{jobs} jobs removed (older than #{days} days)"

  # Ticket 120's restate weighs each model by its class and may take usage down; ticket 122's, which
  # has no `rule`, only ever added (and its sentence is kept as it was written).
  defp describe(
         %Event{
           type: "usage.restated",
           payload: %{"runs" => runs, "usage" => usage, "rule" => "model"}
         },
         _bound
       ),
       do:
         "usage of #{count(runs, "past run")} restated by model, #{ForgeCore.Usage.format(abs(usage))} weighted tokens #{if usage < 0, do: "fewer", else: "more"}"

  defp describe(
         %Event{type: "usage.restated", payload: %{"runs" => runs, "usage" => usage}},
         _bound
       ),
       do:
         "usage of #{count(runs, "past run")} restated from their results, #{ForgeCore.Usage.format(usage)} weighted tokens more"

  # A version written, by its name and number: the id beside them is for a machine to follow, and
  # read as a 36-character string wrapped over a phone's width (UX pass, B10).
  defp describe(
         %Event{type: "artifact.version_written", payload: %{"artifact" => name, "version" => v}},
         _bound
       ),
       do: "wrote #{name} v#{v}"

  # The scheduler's sentence (`Forge.Jobs.record_wait/3`). The reason code beside it is for
  # comparing one pass with the next, not for reading; without this the operator would read
  # `reason="at_capacity" text="Waiting for room: …"` under a job.
  defp describe(%Event{type: "job.waiting", payload: %{"text" => text}}, _bound), do: text

  # Commands (`docs/design/commands.md` § Events and the timeline), as the sentence a person reads
  # rather than the inspected map the fallback would draw.
  defp describe(%Event{type: "command.invoked", payload: %{"command" => command} = p}, _bound),
    do: "$ #{command}#{argv(p["args"])} at #{short(p["commit"])}"

  defp describe(%Event{type: "command.finished", payload: %{"command" => command} = p}, _bound),
    do: "#{command}#{argv(p["args"])}: #{ended(p)}"

  defp describe(%Event{type: "job.parked", payload: %{"invocations" => invocations}}, _bound) do
    {refused, run} = Enum.split_with(invocations, &Map.has_key?(&1, "refused"))

    "parked on #{count(length(run), "command")}" <>
      if(refused == [], do: "", else: ", #{length(refused)} refused")
  end

  defp describe(%Event{type: "commands.started", payload: %{"jobs" => jobs} = p}, _bound),
    do: "#{count(length(jobs), "command")} at #{short(p["at"])}"

  defp describe(
         %Event{
           type: "commands.decided",
           payload: %{"statuses" => statuses, "outcome" => outcome}
         },
         _bound
       ),
       do: "statuses #{Enum.map_join(statuses, ", ", &(&1 || "none"))} → #{outcome}"

  defp describe(%Event{type: "ticket.stuck", payload: %{"reason" => reason}}, _bound), do: reason

  # What a person did about a job that ran out (`docs/design/workflow-grammar-v1.md` § Extending a
  # job): the room they gave and the note they gave it with, run again with its note, and a cap
  # raised from one figure to another.
  defp describe(%Event{type: "job.extended", payload: %{"tokens" => tokens} = p}, bound) do
    given =
      [
        "+" <> ForgeCore.Usage.format(tokens),
        is_integer(p["turns"]) && "+#{p["turns"]} turns",
        is_integer(p["timeout_ms"]) && "+" <> ForgeCore.Duration.format(p["timeout_ms"])
      ]
      |> Enum.filter(& &1)
      |> Enum.join(", ")

    with_note(given, p["note"], bound)
  end

  defp describe(%Event{type: "ticket.retried", payload: %{"state" => state} = p}, bound),
    do: with_note("ran #{state} again", p["note"], bound)

  defp describe(
         %Event{type: "ticket.cap_raised", payload: %{"from" => from, "to" => to}},
         _bound
       ),
       do: "cap #{ForgeCore.Usage.format(from)} → #{ForgeCore.Usage.format(to)}"

  # A schedule's, and the ticket it admitted (`docs/design/schedules.md` § Events). The reason a
  # schedule failed or switched itself off is words from the platform and a repository, bounded
  # like any other line in the log.
  defp describe(
         %Event{type: "ticket.admitted", payload: %{"schedule" => %{"name" => name} = schedule}},
         _bound
       ),
       do:
         "admitted by the schedule #{name}, due #{Forge.Schedules.due_date(schedule["due_at"])}" <>
           if(schedule["admin"], do: ", in #{schedule["admin"]}'s name", else: "")

  defp describe(%Event{type: "schedule.switched_on", payload: %{"name" => name} = p}, _bound),
    do: "schedule #{name} switched on#{if p["cron"], do: " (#{p["cron"]})"}"

  defp describe(%Event{type: "schedule.switched_off", payload: %{"name" => name} = p}, bound),
    do: "schedule #{name} switched off#{note(p["reason"], bound)}"

  defp describe(%Event{type: "schedule.failed", payload: %{"name" => name} = p}, bound),
    do:
      "schedule #{name} could not admit its ticket due #{Forge.Schedules.due_date(p["due_at"])}#{note(p["reason"], bound)}"

  defp describe(%Event{type: "schedule.dismissed", payload: %{"name" => name}}, _bound),
    do: "schedule #{name}: alert dismissed"

  # The hold and milestones (`docs/design/workflow-grammar-v1.md` § Holding a ticket,
  # `docs/design/ui.md` § The backlog page, § A milestone's page). *On hold*, *hold* and *release*: never *paused*, which is the
  # spend and capacity pauses' word.
  defp describe(%Event{type: "ticket.held"}, _bound), do: "put on hold"
  defp describe(%Event{type: "ticket.released"}, _bound), do: "released from hold"

  # A take-over is a hold with a name on it; the actor is the event's, so the sentence says only
  # what was done (`docs/design/outside-work.md`). A note is text a person wrote: the page draws it.
  defp describe(%Event{type: "ticket.taken_over", payload: p}, _bound),
    do: "took it over in #{p["state"]} to work outside forge (via #{p["via"]})"

  # Who handed it back is the event's actor; what is said is the step it went to, the commits
  # pushed meanwhile (a few by subject, the rest counted) and the note, which is text a person
  # wrote and is cut only where the summary is bounded.
  defp describe(%Event{type: "ticket.handed_back", payload: p}, bound) do
    commits = get_in(p, ["commits", "list"]) |> List.wrap()
    count = length(commits) + (get_in(p, ["commits", "more"]) || 0)

    pushed =
      case commits do
        [] ->
          "no commits pushed meanwhile"

        _some ->
          shown =
            commits
            |> Enum.take(3)
            |> Enum.map_join("; ", &"#{short(&1["sha"])} #{bounded(&1["subject"], 60, bound)}")

          "#{count} commit(s) pushed meanwhile: #{shown}#{if count > 3, do: "; …"}"
      end

    note =
      if is_binary(p["note"]) and p["note"] != "", do: " — " <> bounded(p["note"], 200, bound)

    "handed it back to #{p["to"]} (from #{p["from"]}, via #{p["via"]}), #{pushed}#{note}"
  end

  defp describe(%Event{type: "ticket.work_kept", payload: p}, _bound) do
    how =
      if p["merged"],
        do: "merged onto the commits that arrived, #{short(p["from"])} → #{short(p["to"])}",
        else: "already on the branch"

    "kept the work of a job whose branch had moved: #{how} (via #{p["via"]})"
  end

  # A request for access and what a person did about it, in the words the screens use, without who:
  # the actor is the event's. The agent's reason and the person's comment are text, bounded where the
  # summary is, and never opened (`docs/design/ui.md` § Access).
  defp describe(%Event{type: type, payload: p}, bound)
       when type in ~w(access.requested access.granted access.refused access.withdrawn),
       do: Forge.Grants.Words.event(type, p, &bounded(&1, 200, bound))

  defp describe(%Event{type: "ticket.stopped", payload: %{"state" => state}}, _bound),
    do: "stopped the run in #{state} while on hold; it runs again when released"

  defp describe(%Event{type: "ticket.refreshed", payload: %{"from" => from, "to" => to}}, _bound),
    do: "workflow and branch moved to the default branch's head, #{short(from)} → #{short(to)}"

  defp describe(
         %Event{type: "transition.held", payload: %{"from" => from, "to" => to} = p},
         _bound
       ),
       do: "#{from} → #{to} (#{p["outcome"]}) waits for release"

  defp describe(%Event{type: "ticket.retitled", payload: %{"from" => from, "to" => to}}, bound),
    do: "title changed from #{bounded(from, 80, bound)} to #{bounded(to, 80, bound)}"

  defp describe(%Event{type: "ticket.warm_cleared"}, _bound),
    do: "cleared the warm build: the next command starts from a fresh tree"

  defp describe(%Event{type: "ticket.milestone_set", payload: p}, _bound),
    do: "milestone #{p["from_name"] || "none"} → #{p["to_name"] || "none"}"

  defp describe(%Event{type: "ticket.priority_set", payload: p}, _bound),
    do: "priority #{p["from"]} → #{p["to"]}"

  defp describe(%Event{type: "ticket.dependency_added", payload: p}, bound),
    do: "now waits on ##{p["on"]} #{bounded(p["on_title"] || "", 80, bound)}"

  defp describe(%Event{type: "ticket.dependency_removed", payload: p}, bound),
    do: "no longer waits on ##{p["on"]} #{bounded(p["on_title"] || "", 80, bound)}"

  defp describe(%Event{type: "ticket.moved", payload: %{"in" => place} = p}, _bound),
    do: "moved to place #{p["to"]} in #{place}"

  defp describe(%Event{type: "milestone.created", payload: %{"name" => name}}, bound),
    do: "milestone #{bounded(name, 80, bound)} created"

  defp describe(%Event{type: "milestone.updated", payload: %{"name" => name}}, bound),
    do: "milestone #{bounded(name, 80, bound)} edited"

  defp describe(%Event{type: "milestone.current", payload: %{"name" => name}}, bound)
       when is_binary(name),
       do: "milestone #{bounded(name, 80, bound)} marked current"

  defp describe(%Event{type: "milestone.current"}, _bound), do: "no milestone is marked current"

  defp describe(%Event{type: "milestone.closed", payload: %{"name" => name} = p}, bound),
    do:
      "milestone #{bounded(name, 80, bound)} closed; #{length(p["moved"] || [])} open tickets left it"

  defp describe(%Event{type: "milestone.reopened", payload: %{"name" => name}}, bound),
    do: "milestone #{bounded(name, 80, bound)} reopened"

  defp describe(%Event{type: "milestone.moved", payload: %{"name" => name}}, bound),
    do: "milestone #{bounded(name, 80, bound)} moved in the order"

  # A decision, with the note it was made with: a rejection always has one, and Activity draws it
  # with the rejection (`docs/design/ui.md` § The way forward).
  defp describe(%Event{type: "approval." <> decision, payload: %{"from" => from} = p}, bound)
       when decision in ["approved", "rejected"] do
    "#{decision} #{from} → #{p["to"]}" <> note(p["comment"], bound)
  end

  # An answer, listed on a ticket's Activity when it came with files: the question it answered, not
  # the ids of the rows (`docs/design/attachments.md`).
  defp describe(%Event{type: "question.answered", payload: %{"key" => key}}, _bound),
    do: "answered #{key}"

  # Files people attached and withdrew (`docs/design/attachments.md`): the names and, where there
  # is one, the reason — never the payload's keys.
  defp describe(%Event{type: "attachment.added", payload: p}, bound) do
    files = Enum.map_join(p["files"] || [], ", ", &"#{&1["name"]} v#{&1["version"]}")
    failed = p["not_received"] || []

    words =
      [
        files != "" && "attached #{files}",
        failed != [] && "not received: #{Enum.join(failed, ", ")}"
      ]
      |> Enum.filter(& &1)
      |> Enum.join("; ")

    bounded(words, 200, bound)
  end

  defp describe(%Event{type: "attachment.withdrawn", payload: p}, bound) do
    versions = p["versions"] |> List.wrap() |> Enum.map_join(", ", &"v#{&1}")
    bounded("withdrew #{p["name"]} #{versions}" <> note(p["reason"], bound), 200, bound)
  end

  # Pages (`docs/design/pages.md` § Recording a publish): a new version, the burst of a writer's changes to a
  # page's data — how many and never which values — and a person's toggle of outside access.
  # Names are text here as everywhere; the page's keys are in the payload and not in the words.
  defp describe(%Event{type: "page.published", payload: p}, bound) do
    files = p["files"] || 0
    bounded("published page #{p["page"]} v#{p["version"]} (#{count(files, "file")})", 200, bound)
  end

  defp describe(%Event{type: "page.data_changed", payload: p}, bound),
    do: bounded("made #{count(p["changes"] || 0, "change")} to page #{p["page"]}", 200, bound)

  defp describe(%Event{type: "page.outside_access", payload: p}, bound) do
    state = if p["on"] == true, do: "on", else: "off"
    bounded("switched outside addresses #{state} for page #{p["page"]}", 200, bound)
  end

  # A day's deletion of LFS objects nothing uses (`docs/design/git-hosting.md` § Git LFS): how many
  # and how many bytes, never which.
  defp describe(
         %Event{type: "git.lfs.deleted", payload: %{"objects" => n, "bytes" => bytes}},
         _bound
       ),
       do: "deleted #{n} LFS object(s) nothing used, #{bytes} bytes"

  # An update step's visit, and what came with it (`docs/design/workflow-grammar-v1.md` § Bringing
  # the branch up to date): what it did, then what became of the pin. Never the payload's keys.
  defp describe(%Event{type: "ticket.branch_updated", payload: p}, _bound),
    do:
      [Forge.Update.said(p), Forge.Update.repin_said(p)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("; ")

  # A pin read from the ticket's own branch says so (`docs/design/own-workflow.md`); the actor is the
  # job (the event's own job), the person, or the engine.
  defp describe(
         %Event{
           type: "ticket.repinned",
           actor: actor,
           payload: %{"from" => from, "to" => to, "branch" => branch}
         },
         bound
       ),
       do:
         "workflow re-pinned #{if actor["kind"] == "system", do: "by the engine, "}" <>
           "#{short(from)} → #{short(to)}, read from #{bounded(branch, 40, bound)}"

  defp describe(
         %Event{type: "ticket.repinned", actor: actor, payload: %{"from" => from, "to" => to}},
         _bound
       ),
       do:
         "workflow re-pinned #{if actor["kind"] == "system", do: "by the engine, "}" <>
           "#{short(from)} → #{short(to)}"

  defp describe(%Event{type: "ticket.workflow_edits", payload: %{"on" => on}}, _bound),
    do:
      if(on,
        do: "switched on: its jobs and chats may change its workflow",
        else: "switched off: what is changed under .forge/ is no longer applied"
      )

  defp describe(
         %Event{type: "chat.merged_into_ticket", payload: %{"to" => to, "kind" => kind}},
         _bound
       ),
       do: "a conversation merged into the ticket's branch (#{kind}), now at #{short(to)}"

  defp describe(%Event{type: "job.push_refused", payload: %{"paths" => paths} = p}, bound) do
    count = p["count"] || length(paths)
    shown = paths |> Enum.take(3) |> Enum.map_join(", ", &bounded(&1, 120, bound))
    more = if count > 3, do: " and #{count - 3} more", else: ""

    "push refused: it changed #{count} path(s) under .forge/ with the ticket's switch off — #{shown}#{more}"
  end

  defp describe(
         %Event{type: "ticket.base_moved", payload: %{"from" => from, "to" => to}},
         _bound
       ),
       do: "base moved #{short(from)} → #{short(to)}"

  defp describe(%Event{type: "chat.merged", payload: %{"sha" => sha}}, _bound),
    do: "a conversation's work merged as #{short(sha)}"

  defp describe(%Event{type: "ticket.merged", payload: %{"sha" => sha} = p}, _bound),
    do: "merged as #{short(sha)}#{if p["already"], do: " (it was already there)"}"

  # The merge queue (`docs/design/workflow-grammar-v1.md` § The merge queue), in plain words.
  defp describe(
         %Event{type: "merge_queue.entered", payload: %{"to" => to, "jump" => true}},
         _bound
       ),
       do: "queued to merge into #{to}, by a jump"

  defp describe(%Event{type: "merge_queue.entered", payload: %{"to" => to}}, _bound),
    do: "queued to merge into #{to}"

  defp describe(%Event{type: "merge_queue.returned"}, _bound),
    do: "integrated; back in the merge queue at its place"

  defp describe(
         %Event{type: "merge_queue.taken_out", payload: %{"status" => "integrating"}},
         _bound
       ),
       do:
         "taken out of the merge queue while integrating; the integration finishes but will not merge"

  defp describe(%Event{type: "merge_queue.taken_out"}, _bound),
    do: "taken out of the merge queue; its approval is withdrawn"

  defp describe(%Event{type: "merge_queue.left", payload: %{"reason" => reason}}, _bound),
    do: left_words(reason)

  defp describe(%Event{type: "ticket.renamed", payload: %{"to" => to} = p}, _bound),
    do: "renamed to #{to}, from #{p["document"]}"

  # Why a conversation's request to move its ticket moved nothing
  # (`docs/design/conversations.md` § Taking a transition). The reason, not the request: the
  # request is in the payload for whoever opens the event, and the row is read for what went
  # wrong.
  defp describe(%Event{type: "chat.transition_refused", payload: %{"reason" => reason}}, bound),
    do: bounded(reason, 160, bound)

  # A jump, said as one: no transition is behind it, and the comment is what it was made with
  # (`docs/design/ui.md` § Activity). Who made it is the event's actor, drawn beside the line.
  defp describe(
         %Event{
           type: "transition.taken",
           payload: %{"from" => from, "to" => to, "jump" => true} = p
         },
         bound
       ) do
    "jumped from #{from} to #{to}, with no transition" <>
      if(p["reopened"], do: " (reopened)", else: "") <> note(p["comment"], bound)
  end

  defp describe(
         %Event{type: "transition.taken", payload: %{"from" => from, "to" => to} = p},
         _bound
       ),
       do: "#{from} → #{to}#{if p["outcome"], do: " on #{p["outcome"]}"}"

  # The state that would have merged, and what conflicted: the first path, and how many more.
  defp describe(
         %Event{type: "ticket.merge_conflicted", payload: %{"state" => state, "paths" => paths}},
         _bound
       ) do
    case paths do
      [only] -> "#{only} conflicted on the way into #{state}"
      [first | rest] -> "#{first} and #{length(rest)} more conflicted on the way into #{state}"
      [] -> "conflicted on the way into #{state}"
    end
  end

  # A proposal's fate, in words (review fixes 7, L3): these are logged against the job that
  # proposed, so a chat's Activity drew `version_id="…"` and a ticket's id under them, which
  # `docs/design/ui.md` § Activity rules out. The ids are for whoever opens the raw log.
  defp describe(%Event{type: "proposal.accepted", payload: %{"artifact" => name} = p}, _bound),
    do: "#{name} admitted#{if p["number"], do: " as ##{p["number"]}"}"

  defp describe(%Event{type: "proposal.declined", payload: %{"artifact" => name}}, _bound),
    do: "#{name} declined"

  defp describe(%Event{type: "proposal.reopened", payload: %{"artifact" => name}}, _bound),
    do: "#{name} reopened"

  defp describe(%Event{type: "proposal.refused", payload: %{"files" => files} = p}, _bound),
    do:
      "#{count(length(files), "proposal")} refused, past #{p["cap"]} a job: #{Enum.join(files, ", ")}"

  defp describe(%Event{type: "proposal.unreadable", payload: %{"reasons" => reasons}}, _bound),
    do: Enum.map_join(reasons, "; ", fn {file, why} -> "#{file} cannot be read: #{why}" end)

  defp describe(%Event{payload: payload}, _bound) when map_size(payload) == 0, do: ""

  defp describe(%Event{payload: payload}, bound) do
    payload
    |> Map.drop(["raw", "harness", "input", "excerpt", "usage"])
    |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{inspect(v)}" end)
    |> bounded(160, bound)
  end

  defp left_words("merged"), do: "merged, and left the merge queue"
  defp left_words("stuck"), do: "stuck, and left the merge queue"
  defp left_words("cancelled"), do: "cancelled, and left the merge queue"
  defp left_words("needs_person"), do: "left the merge queue: it needs a person's approval again"
  defp left_words(reason), do: "left the merge queue (#{reason})"

  defp note(comment, bound) when is_binary(comment) and comment != "",
    do: ": " <> bounded(comment, 160, bound)

  defp note(_none, _bound), do: ""

  defp bounded(text, most, :bounded), do: String.slice(text, 0, most)
  defp bounded(text, _most, :whole), do: text

  # The tail the worker sent is up to two kilobytes of several lines; the last is the one that
  # names what it was stuck on.
  defp last_line(text) when is_binary(text) do
    case text |> String.split("\n", trim: true) |> List.last() do
      nil -> nil
      line -> "stderr: " <> String.slice(line, 0, 120)
    end
  end

  defp last_line(_none), do: nil

  defp argv([_ | _] = args), do: " " <> ForgeCore.Workflow.Command.argv(args)
  defp argv(_none), do: ""

  defp short(sha) when is_binary(sha), do: String.slice(sha, 0, 12)
  defp short(_none), do: "?"

  defp ended(%{"exit_status" => status}) when is_integer(status), do: "exit #{status}"
  defp ended(%{"outcome" => outcome}), do: to_string(outcome)

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp files(n, _what) when n in [0, nil], do: nil
  defp files(n, what), do: "#{count(n, "file")} #{what}"

  # The day an unpack lasts until, from the ISO time its event carries.
  defp day(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> Calendar.strftime(at, "%-d %b")
      {:error, _reason} -> iso
    end
  end

  @spec encode_actor(actor()) :: map()
  def encode_actor(:system), do: %{"kind" => "system", "id" => nil}
  def encode_actor({:user, id}), do: %{"kind" => "user", "id" => id}

  # A person through one of their tokens (`docs/design/tokens.md` § Who did it): the person, and
  # the token's id and name as they were, so a revoked or renamed row reads the same.
  def encode_actor({:user, id, {:via, token_id, name}}),
    do: %{"kind" => "user", "id" => id, "via" => %{"id" => token_id, "name" => name}}

  # A person through a job or conversation they granted access to: the same `via`, with the job it
  # was, so a page draws *via implementing #2* where a token's reads *via token ci-reader*
  # (`Forge.Grants`); `name` is the job's words as they were.
  def encode_actor({:user, id, {:via_job, token_id, job_id, words}}),
    do: %{
      "kind" => "user",
      "id" => id,
      "via" => %{"id" => token_id, "name" => words, "job_id" => job_id}
    }

  def encode_actor({:job, id}), do: %{"kind" => "job", "id" => id}

  def encode_actor({:api, id, name}), do: %{"kind" => "api", "id" => id, "name" => name}
end
