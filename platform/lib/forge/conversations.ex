defmodule Forge.Conversations do
  @moduledoc """
  Conversations: agents you can talk to, in a project's or a ticket's context.
  `docs/design/conversations.md` is the standard; this is its platform half.

  A conversation is a job with a kind, so everything a job has — a worker, a slice, a cost, a
  transcript, an event stream — is already here. What is here and nowhere else is the talking:
  opening one, sending to it, interrupting it, and recording what each turn cost while it is
  still running.

  **The messages are the event log.** There is no message table: every message arrives as an
  event, `events.seq` already orders them, and the log is already append-only by trigger (but for the swept harness stream, which keeps the
  words: `storage.md` § Retention and archiving). A table
  beside it would be a second copy of the same facts and the first disagreement would have no
  arbiter. `messages/1` folds the log into what a person said and what they were told.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ecto.Multi
  alias Forge.Accounts.User

  alias Forge.{
    Attachments,
    Events,
    Git,
    Jobs,
    Operator,
    Projects,
    Proposals,
    Repo,
    Secrets,
    Tickets,
    Workers
  }

  alias Forge.Events.Event
  alias Forge.Git.Tokens
  alias Forge.Jobs.{Job, Runs}
  alias ForgeCore.Job.Result
  alias ForgeCore.Proposal

  require Forge.Engine
  require Logger

  # Matched in a function head, so it is the name itself and not a call to the one definition of
  # it; this is where the two are tied together.
  @commit_message ForgeCore.Workflow.commit_message_artifact()

  @doc """
  Opens a conversation about a project, or about one of its tickets, and queues it.

  The branch is created before the row is committed, the way `Tickets.admit/3` does it: a
  conversation whose branch does not exist is one the worker refuses on arrival, minutes later,
  after a machine has been found for it.
  """
  @spec open(Projects.Project.t(), String.t(), keyword()) ::
          {:ok, Job.t()} | {:error, :empty | term()}
  def open(project, text, opts \\ []) do
    # A chat may be opened with files alone, and with nothing at all it is not opened
    # (`docs/design/ui.md` § Attaching files). The one rule behind every form that starts one.
    if empty?(text, opts[:attachments]),
      do: {:error, :empty},
      else: do_open(project, text, opts)
  end

  defp do_open(project, text, opts) do
    # A chat opened here has no state and so no declaration to resolve (a chat step is opened by the
    # engine, from its state's) — the grammar is a workflow's, and
    # this is not one. So the person opening it says, and the platform's defaults are what they
    # get when they do not (`docs/design/conversations.md` § What it asks for).
    with :ok <- ticket_of(project, Keyword.get(opts, :ticket)),
         {:ok, memory} <- resource(opts, :memory, Jobs.default_resources().memory),
         {:ok, cores} <- resource(opts, :cores, Jobs.default_resources().cores),
         {:ok, secrets} <- secret_names(project, Keyword.get(opts, :secrets, [])),
         {:ok, harness} <- harness(Keyword.get(opts, :harness)) do
      insert(
        project,
        text,
        Keyword.merge(opts, memory: memory, cores: cores, secrets: secrets, harness: harness)
      )
    end
  end

  # **The ticket must be the project's.** Nothing crossed these before: every caller resolves the
  # ticket from the project (`Tickets.get_by_number!/2`, or one ref for `mix forge.chat`), so a
  # chat whose two disagreed was unreachable. It is now load-bearing rather than tidy:
  # `send_chat/4` guards membership of the *chat's* project while a transition request guards
  # membership of the *ticket's*, so a mismatched pair would let a member of one project move
  # another's ticket. Refused where the pair is made, which is the only place that can see both.
  defp ticket_of(_project, nil), do: :ok

  # **Nor a packed one's**: a conversation on a ticket is handed the ticket's earlier transcripts, and
  # opening one must not unpack silently (`docs/design/storage.md` § Retention and archiving).
  defp ticket_of(%Projects.Project{id: id}, %Tickets.Ticket{project_id: id, id: ticket_id}) do
    if Forge.Archiving.packed?({:ticket, ticket_id}), do: {:error, :packed}, else: :ok
  end

  defp ticket_of(%Projects.Project{}, %Tickets.Ticket{}),
    do: {:error, :ticket_not_in_project}

  # **Picked by the person opening it, from the project's own** (`docs/design/secrets.md`
  # § Conversations). A name that is not one of this project's live secrets is refused, never
  # dropped: the form's boxes are not a guard, and a name off the wire could be another project's.
  defp secret_names(project, names) when is_list(names) do
    names = Enum.uniq(names)

    # A name that is not even a string is no secret's, and is never put in a query.
    with true <- Enum.all?(names, &is_binary/1),
         [] <- Secrets.missing(project.id, names) do
      {:ok, names}
    else
      false -> {:error, {:unknown_secrets, []}}
      unknown -> {:error, {:unknown_secrets, unknown}}
    end
  end

  defp secret_names(_project, _names), do: {:error, {:unknown_secrets, []}}

  defp insert(project, text, opts) do
    ticket = Keyword.get(opts, :ticket)
    actor = actor(opts)
    id = Ecto.UUID.generate()

    Multi.new()
    |> Multi.insert(
      :chat,
      Job.create_changeset(%Job{id: id}, %{
        kind: :chat,
        project_id: project.id,
        ticket_id: ticket && ticket.id,
        attempt: 1,
        # Chosen when it is opened, and only then: the model is fixed when the harness process
        # starts, so changing it later means a new process. A conversation that wants a different
        # one is a conversation you close and open again.
        model: model(opts),
        # The second dial, chosen and fixed with the model and for the same reason.
        effort: effort(opts),
        # Chosen with the model and fixed with it: the process is one harness's. The opening form
        # defaults it to the project's (`Jobs.resolve_harness/2`).
        harness: Jobs.resolve_harness(Keyword.get(opts, :harness), project.id),
        memory_max: Keyword.fetch!(opts, :memory),
        cores: Keyword.fetch!(opts, :cores),
        # Always Linux: the new-chat form offers no choice, and a conversation a person opens
        # follows no workflow whose `os` could say otherwise (`docs/design/worker-windows.md`).
        os: :linux,
        # Fixed for the life of every process it has, as the model is; a reopened conversation
        # holds these names at their current versions, less any deleted since.
        secret_names: Keyword.fetch!(opts, :secrets)
      })
    )
    |> Events.log(:opened, "chat.opened", actor, fn %{chat: chat} ->
      %{
        ticket_id: chat.ticket_id,
        job_id: chat.id,
        # Who picked which secrets is this event's actor and these names (`docs/design/secrets.md`
        # § Conversations); each run's `job.secrets` says what it then held.
        payload: %{"branch" => Jobs.chat_branch(chat), "secrets" => chat.secret_names}
      }
    end)
    |> Events.log(:first_message, "chat.message", actor, fn %{chat: chat} ->
      %{ticket_id: chat.ticket_id, job_id: chat.id, payload: %{"text" => text}}
    end)
    |> claim_files(text, opts[:attachments], actor, & &1.chat, & &1.first_message)
    |> Multi.run(:branch, fn _repo, %{chat: chat} ->
      branch = Jobs.chat_branch(chat)

      with :ok <- Git.create_branch(Projects.repo_path(project), branch, base(project, ticket)) do
        {:ok, branch}
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{chat: chat}} ->
        Events.notify_changed(chat)
        {:ok, chat}

      {:error, :words_or_files, :empty, _changes} ->
        {:error, :empty}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # Who caused the event, for every event this module logs. `:system` is the honest default and
  # the common case — a worker reporting, or the platform acting on a machine that is gone — and
  # a person is named by the caller that checked them: every `Operator` entry point that holds a
  # `%User{}` sets it, and each sets it outright rather than with `put_new`, so nothing off the
  # wire can propose an actor of its own.
  #
  # A `chat.message`'s actor is the person who typed it *through `Operator`*; `mix forge.chat`
  # names nobody, because a shell has no account to name. It is for the log, which otherwise
  # could not say who said what in a chat two members share.
  #
  # **It is not invisible, though no page changes.** `fold/2` hard-codes `role: :user` whatever
  # the actor, so the conversation and the queue read as before — but
  # `ForgeWeb.Api.Render.event/1` emits `actor` verbatim, so the ticket and job event endpoints
  # return the member's id where a second message used to say `system`
  # (`docs/design/conversations.md` § Taking a transition, under the refusal's three reasons).
  defp actor(opts), do: Keyword.get(opts, :actor, :system)

  # **A harness is named against the registry, or it is refused**: it comes off a form, and one
  # this node does not know would open a conversation nothing can run. Empty, or not a string at
  # all, is not a choice and resolves to the project's, as the dials do.
  defp harness(name) when is_binary(name) and name != "" do
    if name in ForgeCore.Harness.names(), do: {:ok, name}, else: {:error, :unknown_harness}
  end

  defp harness(_name), do: {:ok, nil}

  # Empty is not a choice: it resolves to the project's, which is what nil already means.
  defp model(opts), do: chosen(opts, :model)

  defp effort(opts), do: chosen(opts, :effort)

  # **Only a string is a choice**, and that is a guard rather than a formality: these values come
  # off a form, and `chat[model][x]=1` or `chat[model][]=hi&chat[model][]=gh` arrives as a map or
  # a list. `to_string/1` raised `Protocol.UndefinedError` on the first — a crafted submit crashing
  # the LiveView instead of being refused — and quietly returned `"high"` for the second, opening
  # a conversation at a level nobody typed. Anything that is not a string resolves to nil, which
  # is the project's default: the same answer as naming nothing, which is what it is.
  #
  # `chat_new_live.ex` guards the `text` param the same way and says why; this is the same lesson
  # one field over, and one `chosen/2` covers both dials.
  #
  # `Projects.Project` has its own copy of `blank_to_nil/1` for the same reason on the settings
  # path. Not shared: one is a schema's changeset step and the other a context's reading of
  # caller options, and a six-line pure function is a worse thing to couple two layers over than
  # to write twice.
  #
  # The trim is load-bearing too: the stored value reaches `--model`/`--effort` as one argv slot,
  # so `"  high  "` from a paste has to lose its padding here rather than fail on the machine.
  # Ecto's `cast` folds a *whitespace-only* value to nil on its own, so only the padded-but-real
  # case proves this line — which is what `effort_test.exs` and `model_test.exs` each assert.
  defp chosen(opts, key) do
    case Keyword.get(opts, key) do
      value when is_binary(value) -> blank_to_nil(value)
      _absent_or_not_a_string -> nil
    end
  end

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc """
  The branch a conversation's own is made from: the ticket's as it stands for a ticket chat, the
  default branch for a project chat (`docs/design/conversations.md` § Context). Opening makes it
  from here, and so does a send that starts a conversation again and finds it gone.
  """
  @spec base_branch(Projects.Project.t(), Tickets.Ticket.t() | nil) :: String.t()
  def base_branch(project, nil), do: project.default_branch
  def base_branch(_project, ticket), do: ticket.branch

  defp base(project, ticket), do: "refs/heads/" <> base_branch(project, ticket)

  @spec get!(String.t()) :: Job.t()
  def get!(id) do
    case Repo.get!(Job, id) do
      %Job{kind: :chat} = chat -> chat
      %Job{} -> raise Ecto.NoResultsError, queryable: Job
    end
  end

  # Nothing said is the platform's default; anything said that is not a positive number is
  # refused. The form has already parsed and refused what a person typed; this is the second
  # reader of the same value — a caller off the CLI, a future API — and replacing a zero with
  # the default would open a conversation on figures nobody asked for, which is the silent
  # substitution `docs/design/conversations.md` § What it asks for rules out. Opened as given,
  # it would be a row the gate can never satisfy rather than a refusal anybody sees.
  defp resource(opts, key, default) do
    case Keyword.get(opts, key) do
      nil -> {:ok, default}
      value when is_integer(value) and value > 0 -> enough(key, value)
      _other -> {:error, {:invalid, key}}
    end
  end

  # A number, and for memory not one below the least a job can run in: two bytes is a figure, and
  # the one that took a machine down (`docs/design/conversations.md` § What it asks for).
  defp enough(:memory, value) do
    if ForgeCore.Workflow.Resources.enough_memory?(value),
      do: {:ok, value},
      else: {:error, {:too_little_memory, value}}
  end

  defp enough(_key, value), do: {:ok, value}

  @doc """
  Whether this conversation holds a machine or is waiting for one. It is not whether it can be
  spoken to — a conversation without a machine is started again by a message (`send/3`,
  `sendable/2`) — but it still decides what a conversation *is* doing: whether `send/3` pushes to
  a machine or starts one, and whether an ordinary conversation is in the queue.

  Here rather than in each caller because three copies of it would be three chances to disagree.
  `CLAUDE.md`: a guard must use the same model as the operation it guards.
  """
  @live_statuses [:pending, :running]

  @spec live?(Job.t() | atom()) :: boolean()
  def live?(%Job{status: status}), do: live?(status)
  def live?(status) when is_atom(status), do: status in @live_statuses

  @doc """
  The statuses `live?/1` accepts, for a query that must ask the database the same question.
  `where: j.status in ^Conversations.live_statuses()` and `live?/1` cannot drift apart.
  """
  @spec live_statuses() :: [atom()]
  def live_statuses, do: @live_statuses

  @closed "closed"
  # A step ended by Accept: over for good, so it ends as `closed` does (status, branch), but the
  # reason says who ended it (`docs/design/conversations.md` § A conversation that is a step).
  @accepted "accepted"
  # A step stopped because its ticket was cancelled: not an ending, its branch is kept and a send
  # after a restore carries it on.
  @cancelled "cancelled"
  # The reasons `ended?/1` counts: a person's *End* and Accept.
  @final_reasons [@closed, @accepted]

  @doc """
  Sends a message to a conversation, and carries it on when it holds no machine.

  **The message waits for the current turn to end, always**: the worker holds it and writes it
  when the harness is idle (`docs/design/conversations.md` § Turns). Interrupting is another act, on
  the queued message (`interrupt/2`). The message is recorded before it reaches the worker, because
  the log is the conversation and a message nobody can see is a message that was lost.

  **Words or files**: a message with no text and no upload is refused, `{:error, :empty}`, as is
  one whose files all failed — a batch with names in `not_received` and no `uploads`. One rule
  stands behind every caller.

  **The row is read under `FOR UPDATE`, not taken from the caller's struct.** A page rendered a
  minute ago holds a conversation that may have changed since, and a stale struct saying
  `running` is exactly the case this exists to refuse.

  - **A live row** (`live?/1`) records the message and pushes it to its machine.
  - **A row with no machine starts again**, when `sendable/2` allows it: in the same transaction
    it does what Reopen did before there was none — `pending`, no `worker_id`, no `finished_at`,
    the session kept, a branch that is gone made again — logs `chat.reopened` with the sender as
    its actor, and records the message, which is what the new process answers (`opening/1`). It
    pushes nothing: there is no machine to push to
    (`docs/design/conversations.md` § Lifetime).
  - **A refused send records nothing**: `{:error, :ended}` for a conversation a person ended and
    `{:error, :step_over}` for a step conversation whose step is no longer the ticket's. A message
    in the transcript that was never delivered is the silent drop `docs/poc-plan.md` § Definition
    of usable rules out.

  **Two sends at once start it once**: the second finds the row `pending` under the lock and only
  records its message.
  """
  @spec send(Job.t(), String.t(), keyword()) ::
          {:ok, Event.t()} | {:error, :ended | :step_over | :packed | :empty} | {:error, term()}
  def send(%Job{kind: :chat} = chat, text, opts \\ []) do
    if empty?(text, opts[:attachments]), do: {:error, :empty}, else: do_send(chat, text, opts)
  end

  # Blank words and no upload that finished: a message of nothing, or of files that none arrived.
  defp empty?(text, batch) do
    String.trim(to_string(text)) == "" and
      not match?(%Attachments.Batch{uploads: [_ | _]}, batch)
  end

  defp do_send(%Job{} = chat, text, opts) do
    actor = actor(opts)

    Multi.new()
    # Equivalent mutant: the race this lock closes (two sends reaching a released row at the same
    # moment) needs two connections committing between each other's read and write, which the
    # suite's sandbox does not give; `a second message to a pending row adds no second restart`
    # covers what the second send finds once the first has committed.
    |> Multi.run(:row, fn repo, _changes ->
      {:ok, repo.one!(from j in Job, where: j.id == ^chat.id, lock: "FOR UPDATE")}
    end)
    |> Multi.run(:path, fn repo, %{row: row} -> path_of(repo, row) end)
    |> Multi.merge(fn %{row: row, path: path} -> carry_on(path, row, chat, actor) end)
    |> Events.log(:message, "chat.message", actor, %{
      ticket_id: chat.ticket_id,
      job_id: chat.id,
      payload: %{"text" => text}
    })
    |> claim_files(text, opts[:attachments], actor, fn _changes -> chat end, & &1.message)
    |> Repo.transaction()
    |> case do
      {:ok, %{message: event, path: path} = changes} ->
        told(path, chat, event, changes)

        Events.notify_job(chat.id, event)
        Events.notify_chat(chat)
        {:ok, event}

      {:error, :path, reason, _changes} ->
        {:error, reason}

      {:error, :words_or_files, :empty, _changes} ->
        {:error, :empty}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # The files that came with a message, claimed in the transaction that records it and anchored to
  # its event (`docs/design/attachments.md` § Staging, claiming and the sweep). A message with none
  # adds no step, so a chat that never had a file is exactly what it was.
  #
  # **A message of no words must have a file the claim kept.** The check before the transaction
  # (`empty?/2`) only sees the client's batch; the claim is what quietly refuses an upload that is
  # gone, over the pool's limits or past its staging life. Refused here, in the transaction, the
  # whole act rolls back (`{:error, :empty}`) and the person's files stay staged, rather than an
  # agent being woken, or a chat started, by *[Attached but not received …]* alone.
  defp claim_files(multi, text, batch, actor, chat_of, event_of) do
    if Attachments.Batch.empty?(batch) do
      multi
    else
      multi
      |> Multi.run(:files, fn _repo, changes ->
        chat = chat_of.(changes)

        Attachments.claim(pool(chat), actor, batch, :message, {:event, event_of.(changes).seq},
          job_id: chat.id
        )
      end)
      |> Multi.run(:words_or_files, fn _repo, %{files: files} -> words_or_files(text, files) end)
    end
  end

  defp words_or_files(text, files) do
    if String.trim(to_string(text)) == "" and match?(%{added: []}, files),
      do: {:error, :empty},
      else: {:ok, :said}
  end

  @doc """
  Where a job's files are kept (`docs/design/attachments.md` § The pool): the ticket's, for a
  workflow job and for a chat about a ticket, and the conversation's own for a project chat.
  """
  @spec pool(Job.t()) :: Attachments.pool()
  def pool(%Job{ticket_id: ticket_id}) when is_binary(ticket_id), do: {:ticket, ticket_id}
  def pool(%Job{kind: :chat, id: id}), do: {:job, id}

  # A live conversation is sent to; one with no machine is started again if `sendable/2` allows it.
  defp path_of(repo, row) do
    if live?(row), do: {:ok, :live}, else: with(:ok <- sendable(repo, row), do: {:ok, :restart})
  end

  # What a send does once it is committed. A conversation started again has no machine to push to,
  # and says so to the lists instead; a live one is pushed to, and the worker holds the message
  # until its turn is over.
  defp told(:restart, _chat, _event, %{job: job}), do: Events.notify_changed(job)

  defp told(:live, chat, event, changes),
    do: push(chat, "message", message_payload(chat, event, changes))

  # What the worker is told of a message: its text, the files that came with it (named, so the
  # agent reads them where they are) and the whole pool as it is now, with a token for each, so
  # the folder is brought up to it before the turn that reads this message begins
  # (`docs/design/conversations.md` § The wire).
  defp message_payload(chat, event, changes) do
    {files, failed} = message_files(chat, changes)

    %{
      "job_id" => chat.id,
      "message_id" => to_string(event.seq),
      "text" => event.payload["text"],
      "files" => files,
      "not_received" => failed,
      "attachments" => Attachments.deliveries(pool(chat), chat.id, Jobs.preparation_margin_ms())
    }
  end

  defp message_files(chat, %{files: %{added: added, not_received: failed}}),
    do: Attachments.message_files(pool(chat), added ++ failed)

  defp message_files(_chat, _changes), do: {[], []}

  defp carry_on(:live, _row, _chat, _actor), do: Multi.new()

  # The session is kept: the new process resumes it as a fork when its file was carried, and
  # starts cold with the replay when it was not (`docs/design/conversations.md` § Lifetime).
  defp carry_on(:restart, row, chat, actor) do
    Multi.new()
    |> Multi.update(
      :job,
      Job.progress_changeset(row, %{status: :pending, worker_id: nil, finished_at: nil})
    )
    |> Multi.run(:branch, fn _repo, _changes -> restore_branch(chat) end)
    |> Events.log(:reopened, "chat.reopened", actor, fn %{branch: branch} ->
      %{ticket_id: chat.ticket_id, job_id: chat.id, payload: %{"branch" => branch}}
    end)
  end

  @doc """
  Whether a person ended this conversation for good (`docs/design/conversations.md` § Lifetime,
  *Ending is final*): the newest of its `chat.ended` and `chat.reopened` events is a `chat.ended`
  whose reason is `closed` or `accepted`.

  **Read from the events, not the status**: `finished` is also what the idle timeout writes, and
  it has to be the newest of the two, because a conversation closed before an ending was final,
  then reopened and then lost still carries its old `closed`.
  """
  @spec ended?(Job.t() | String.t()) :: boolean()
  def ended?(%Job{id: id}), do: ended?(id)
  def ended?(job_id) when is_binary(job_id), do: job_id in ended_ids([job_id])

  @doc "`ended?/1` for a list of conversations, in one query: the ids of those that were ended."
  @spec ended_ids([String.t()]) :: MapSet.t(String.t())
  def ended_ids(job_ids), do: ended_ids(Repo, job_ids)

  defp ended_ids(_repo, []), do: MapSet.new()

  defp ended_ids(repo, job_ids) do
    repo.all(
      from e in Event,
        where: e.job_id in ^job_ids and e.type in ["chat.ended", "chat.reopened"],
        distinct: e.job_id,
        order_by: [asc: e.job_id, desc: e.seq],
        select: {e.job_id, e.type, fragment("? ->> 'reason'", e.payload)}
    )
    |> then(fn rows ->
      for {id, "chat.ended", reason} <- rows, reason in @final_reasons, into: MapSet.new(), do: id
    end)
  end

  @typedoc "How a conversation was ended, for its page: when, who, and what became of its branch."
  @type ending :: %{
          at: DateTime.t(),
          by: map(),
          branch: :deleted | :kept | :gone,
          head: String.t() | nil
        }

  @doc """
  When and by whom an ended conversation was ended, and what became of its branch, read from its
  events — or nil when it was not ended (`ended?/1`).

  `by` is the actor of the person's request (`chat.close_requested`, written when a machine had
  to be asked) or, for a conversation with no machine to ask, of the ending itself. `branch` is
  `chat.branch_deleted` or `chat.branch_kept`, recorded after the ending; `:gone` when it was
  already gone and neither was written.
  """
  @spec ending(Job.t()) :: ending() | nil
  def ending(%Job{id: id}) do
    with true <- ended?(id),
         %Event{} = ended <- Events.latest_for_job(id, "chat.ended") do
      requested = Events.latest_for_job(id, "chat.close_requested")
      branch = branch_after(id, ended.seq)

      %{
        at: ended.inserted_at,
        by: if(requested && requested.seq < ended.seq, do: requested.actor, else: ended.actor),
        branch: branch.kind,
        head: branch.head
      }
    else
      _not_ended -> nil
    end
  end

  defp branch_after(id, seq) do
    Repo.one(
      from e in Event,
        where: e.job_id == ^id and e.seq > ^seq,
        where: e.type in ["chat.branch_deleted", "chat.branch_kept"],
        order_by: [desc: e.seq],
        limit: 1
    )
    |> case do
      %Event{type: "chat.branch_deleted", payload: payload} ->
        %{kind: :deleted, head: payload["head"]}

      %Event{type: "chat.branch_kept", payload: payload} ->
        %{kind: :kept, head: payload["head"]}

      nil ->
        %{kind: :gone, head: nil}
    end
  end

  @doc """
  Whether a conversation waits on its person: the last thing said is an agent reply whose turn
  has ended — a `chat.turn` closed it (`turn` is stamped on it) — in `messages` as `said/1`
  returns them. **The one rule** the queue and the conversation's page ask, and the conversation
  lists ask the same question of the log without folding it (`decorate/1`)
  (`docs/design/conversations.md` § In the queue): words the agent says mid-turn, before the
  command it is running or the next sentence, are the conversation working and not waiting.
  """
  @spec waiting?([message()]) :: boolean()
  def waiting?(messages) do
    case List.last(messages) do
      %{role: :assistant, turn: turn} -> turn != nil
      _other -> false
    end
  end

  @doc """
  Whether the agent has the ball: the last thing taken is a person's message or a reply no
  `chat.turn` has closed. **A message still queued is not taken**, so it is not counted: the page's
  *responding* and the button on a queued message both ask this (`docs/design/ui.md` § Talk), and a
  conversation idle behind a message nobody has taken is not responding.
  """
  @spec turn_open?([message()]) :: boolean()
  def turn_open?(messages) do
    case messages |> Enum.reject(&queued_message?/1) |> List.last() do
      %{role: :user} -> true
      %{role: :assistant, turn: nil} -> true
      # A swap of credentials has gone on and the continuation has said nothing yet: the agent has
      # the ball (`credentials.md` § Swapping a credential in place).
      %{role: :continued} -> true
      _other -> false
    end
  end

  defp queued_message?(%{role: :user, delivered: false}), do: true
  defp queued_message?(_message), do: false

  @doc """
  The id of the message that carries the *Interrupt to send now* button: the oldest still queued.
  Forcing it takes every message queued, together and in the order sent, so one button does for all
  of them and the later ones carry none (`docs/design/ui.md` § Talk). Nil when none is.
  Whether to draw it is the caller's: only while a turn is in flight on a running conversation.
  """
  @spec oldest_queued([message()]) :: String.t() | nil
  def oldest_queued(messages) do
    case Enum.find(messages, &queued_message?/1) do
      %{id: id} -> id
      nil -> nil
    end
  end

  @doc """
  Whether a conversation's reply was lost with its machine: it holds none, and it is not waiting
  on its person (`waiting?/1`) — the person's message, or nothing at all, is the last word of
  `messages` (`messages/1`), or the agent's reply was cut off before its turn ended — so no
  reply came (`docs/design/conversations.md` § Lifetime). The page says so in one quiet line,
  and a step's is a queue item.

  One whose last word is a finished reply is not lost: its machine was merely released. **It does
  not ask whether a person ended it**, because both callers — the page and the queue — have asked
  `sendable/2` first, and a conversation that cannot be sent to has no reply to lose; asking here
  as well was a query on every streamed block of the page.
  """
  @spec lost?(Job.t(), [message()]) :: boolean()
  def lost?(%Job{} = chat, messages), do: not live?(chat) and not waiting?(messages)

  @doc """
  Whether a message may be sent to this conversation: `:ok`, or why not — `{:error, :step_over}`
  for a step conversation whose step is no longer the ticket's, `{:error, :ended}` for one a
  person ended and `{:error, :packed}` for one whose ticket (or itself) is archived and not unpacked.

  **The one check** the page's composer, the queue and `send/3` all ask, so a surface never offers
  what the context then refuses (`CLAUDE.md`: a guard must use the same model as the operation
  it guards). A live conversation is not asked: it can be spoken to whatever its step says.
  """
  @spec sendable(Ecto.Repo.t() | module(), Job.t()) ::
          :ok | {:error, :step_over | :ended | :packed}
  def sendable(repo, %Job{} = row) do
    with {:ok, _open} <- step_still_open(repo, row) do
      cond do
        row.id in ended_ids(repo, [row.id]) -> {:error, :ended}
        # Its ticket's transcripts, or its own, are in a pack until a person unpacks them.
        packed?(row) -> {:error, :packed}
        true -> :ok
      end
    end
  end

  defp packed?(%Job{ticket_id: ticket_id}) when is_binary(ticket_id),
    do: Forge.Archiving.packed?({:ticket, ticket_id})

  defp packed?(%Job{id: id}), do: Forge.Archiving.packed?({:chat, id})

  @doc """
  Whether a page should draw a composer: the conversation is live, or `sendable/2` allows a
  message to start it again.
  """
  @spec sendable?(Job.t()) :: boolean()
  def sendable?(%Job{} = chat), do: live?(chat) or sendable(Repo, chat) == :ok

  @doc """
  Ends the turn in flight without sending anything. The conversation stays open, and **what was
  queued is not discarded**: it is taken next (`docs/design/conversations.md` § Turns).
  """
  @spec stop(Job.t()) :: :ok
  def stop(%Job{kind: :chat} = chat), do: push(chat, "interrupt", %{"job_id" => chat.id})

  @doc """
  Interrupts the turn in flight **so that a queued message is taken now**: the button on it. Only a
  message of this conversation that is still queued (`queued?/2`) on one that is running; anything
  else is `{:error, :not_queued}` and nothing is sent. The worker checks again, in one process, that
  it still holds the message (`docs/design/worker-channel.md` § Protocol 15), which is what makes a
  tap that races the message's taking stop nothing.
  """
  @spec interrupt(Job.t(), String.t()) :: :ok | {:error, :not_queued}
  def interrupt(%Job{kind: :chat, id: id} = chat, message_id) when is_binary(message_id) do
    if Repo.one(from j in Job, where: j.id == ^id, select: j.status) == :running and
         queued?(id, message_id),
       do: push(chat, "interrupt", %{"job_id" => id, "message_id" => message_id}),
       else: {:error, :not_queued}
  end

  @max_seq 9_223_372_036_854_775_807

  @doc """
  Whether a message of this conversation is still queued: a `chat.message` that no
  `job.harness.delivered` names and no later `job.started` has taken — the fold's own rule
  (`transcript/1`), asked of the log directly. A message id that is not a sequence number, or is
  another conversation's or another kind of event, is not queued.
  """
  @spec queued?(String.t(), String.t()) :: boolean()
  def queued?(job_id, message_id) do
    # Bounded to what `events.seq` holds: a larger number is no event's, and would be refused by the
    # database with an encoding error that takes the asker's own page down. (No lower bound: a
    # negative number fits and finds no event, so one would be an equivalent mutant.)
    # **An id as it was sent**: `"05"` and `"+5"` parse to 5 but are not the id the worker holds.
    with {seq, ""} when seq <= @max_seq <- Integer.parse(message_id),
         true <- Integer.to_string(seq) == message_id,
         %Event{} <-
           Repo.one(
             from e in Event,
               where: e.job_id == ^job_id and e.seq == ^seq and e.type == "chat.message"
           ) do
      not Repo.exists?(
        from e in Event,
          where: e.job_id == ^job_id,
          where:
            (e.type == "job.harness.delivered" and
               fragment("? ->> 'message_id' = ?", e.payload, ^message_id)) or
              (e.type == "job.started" and e.seq > ^seq)
      )
    else
      _not_queued -> false
    end
  end

  @doc """
  A person's *End*: the harness's stdin closes, the last turn finishes, and the machine is
  released. The transcript and the events stay; the branch goes unless it would not merge
  cleanly, once the ending is recorded (`ended/4`, and `docs/design/conversations.md` § Lifetime).
  Ending is how a person abandons a conversation, and it is final: an ended conversation takes no
  message (`send/3`).

  **A step conversation cannot be ended**, `{:error, :step}`, whoever asks and whatever the
  caller's struct says, and **one already ended is refused**, `{:error, :ended}`; both before any
  event is written or the branch is touched. A step ends with its step (`end_step/2`) or its
  ticket (`cancel_step/2`).

  **A conversation with no process is ended here rather than asked to end itself**, and whether
  it has one is its status. `live?/1` counts `:pending`, so a chat waiting for a worker is one
  the page offers to end — and every other message to a conversation is a push, which for a
  chat with no `worker_id` logs that it was not delivered and returns `:ok`. Closing through that
  path left the row pending for ever with nothing said: a conversation the gate could never place
  could also never be got rid of. So when there is nobody to tell, the platform records the
  ending itself, which is what the worker's report would have caused anyway. It used to ask
  whether the row named a worker, and a pending row can name one: `Jobs.assign/2` puts a row back
  to `:pending` when the assignment cannot be pushed, and leaves the worker it chose. A
  conversation whose machine was released is not live and is ended the same way.

  `opts` carries `:actor` — who is ending it, for the event. A person ending their own
  conversation and a machine reporting that it stopped are different facts, and only the caller
  that authorised the person can tell them apart (`Operator.close_chat/2`).

  **A running conversation is ended by its worker, so the request is logged here and the ending
  there.** The platform cannot write `chat.ended` on this path: the worker finishes its turn
  first and reports, and that report is the machine's act and says so. Asking is the person's
  act, and `chat.close_requested` is where the log keeps it — which is also the only record if
  the worker never reports back (§ Ending one).
  """
  @spec close(Job.t(), keyword()) :: :ok | {:error, :step | :ended} | {:error, term()}
  def close(%Job{kind: :chat} = chat, opts \\ []) do
    # The row, not the caller's struct: a page drawn before this rule, or an event crafted by hand,
    # carries whatever it likes.
    row = Repo.get!(Job, chat.id)

    cond do
      Job.step?(row) -> {:error, :step}
      ended?(row.id) -> {:error, :ended}
      true -> finish(chat, @closed, opts)
    end
  end

  # What every ending a person or the engine asks for shares: `close/2`'s *End*, Accept and a
  # cancelled ticket, each with the reason that says who ended it.
  defp finish(chat, reason, opts) do
    case Repo.one(from j in Job, where: j.id == ^chat.id, select: {j.status, j.worker_id}) do
      {:running, worker_id} when is_binary(worker_id) ->
        # Told, like every other event this module writes. Without it two members with the
        # conversation open see nothing until something else forces a reload — and the case that
        # never self-heals is the machine-lost one this event exists for, where no turn is coming
        # to redraw the page.
        {:ok, event} =
          Events.append("chat.close_requested", actor(opts), %{
            ticket_id: chat.ticket_id,
            job_id: chat.id,
            payload: %{"reason" => reason}
          })

        Events.notify_job(chat.id, event)
        Events.notify_changed(chat)

        deliver(worker_id, chat.id, "close", %{"reason" => reason})

      {status, _worker_id} ->
        ended_here(chat, status, reason, opts)
    end
  end

  # Ended only if the row is still what was just read: a scheduling pass may have placed it in
  # between, and then there is a worker to tell instead, so it is asked again. The retry is out
  # of a test's reach — it needs a pass to commit between the read above and the lock in
  # `ended/4`, two statements apart in this process — so `ended/4`'s refusal is what is tested.
  defp ended_here(chat, seen, reason, opts) do
    case ended(chat, nil, reason, Keyword.merge(opts, expect: seen)) do
      {:ok, _chat} -> :ok
      {:error, {:row, {:changed, _now}}} -> finish(chat, reason, opts)
      {:error, _reason} = error -> error
    end
  end

  # **The worker is read now, not taken from the struct the caller is holding.** A conversation
  # is opened before it has one and is spoken to afterwards, so any caller that kept the row it
  # opened — a page, a Mix task, the end-to-end check — holds `worker_id: nil` for the rest of
  # the conversation. Trusting it means every message after the first is written to the log and
  # delivered to nobody, which reads exactly like a chat that stopped replying. Every unit test
  # passed through this, because none of them had a worker at all.
  defp push(%Job{id: id} = chat, message, payload) do
    case worker_of(chat) do
      nil ->
        Logger.info("chat #{id} has no worker; #{message} was not delivered")
        :ok

      worker_id ->
        deliver(worker_id, id, message, payload)
    end
  end

  # Read now, never taken from the caller's struct, for the reason above.
  defp worker_of(%Job{id: id}),
    do: Repo.one(from j in Job, where: j.id == ^id, select: j.worker_id)

  defp deliver(worker_id, id, message, payload) do
    case Workers.push(worker_id, {message, Map.put(payload, "job_id", id)}) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("chat #{id}: #{message} failed: #{inspect(reason)}")
    end
  end

  @doc """
  Records that a turn ended: what it used, how many turns it took, and where its work is.

  **Usage is set on the run, and the conversation's is every run's.** The worker's figure is
  cumulative across the process — weighted tokens counted per model call, so a session the process
  resumed never contributes its past — while `num_turns` counts one turn. Adding it here would
  count turn one's usage in every later turn: by turn five a conversation would report several
  times what it used and the daily cap would trip early on tokens nobody used. So the figure is set
  on the current run (`Forge.Jobs.Runs.record/3`), and a reopened conversation — a new process, whose own figure
  starts again from nothing — adds a run rather than overwriting the last one's.

  Idempotent on `(job_id, run, turn)`: the worker re-sends a turn until it is acked, and it
  numbers turns from one in every process — so after a reopen, turn one is a turn nobody has
  recorded, not a re-send of the first process's. **The run is in the key and not the session**,
  because a harness that resumes the same session on a reopen (Codex's thread) would otherwise
  have every turn of the second process dropped as a repeat of the first's.
  """
  @spec record_turn(Job.t(), map()) :: {:ok, Job.t()} | {:error, term()}
  def record_turn(%Job{kind: :chat} = chat, payload) do
    turn = payload["turn"]
    run = Runs.latest_id(chat.id)

    if recorded?(chat.id, run, turn) do
      {:ok, chat}
    else
      with {:ok, _chat} = recorded <- do_record_turn(chat, run, turn, payload) do
        # A newer session is recorded, so the older ones go (`Forge.Archiving.Sessions`).
        Forge.Archiving.Sessions.after_record(chat.id)
        recorded
      end
    end
  end

  defp do_record_turn(chat, run, turn, payload) do
    harness = payload["harness"] || %{}
    {documents, refused} = documents(chat, payload)
    {pages, refused_pages} = pages(chat, payload)

    # The turn's figure is the process's running total, so it is *set* on this run
    # (`docs/design/conversations.md` § Spend) — and the conversation's usage is every run's, since
    # a conversation reopened is a new process whose own total starts again from nothing (the
    # worker has taken off what the session it resumed had spent).
    Multi.new()
    |> lock_step_ticket(chat)
    |> Multi.run(:step_open, fn _repo, _changes -> {:ok, not step_accepted?(chat)} end)
    |> put_proposals(chat, payload)
    |> Multi.merge(fn %{step_open: open?} ->
      put_documents(Multi.new(), chat, documents, open?)
    end)
    |> Multi.merge(fn %{step_open: open?} -> put_pages(Multi.new(), chat, pages, open?) end)
    |> Multi.run(:spent_before, fn _repo, _changes -> {:ok, Runs.total(chat.id)} end)
    |> Forge.Credentials.put_renew(chat, harness["credential_return"])
    |> Runs.record(chat.id, Runs.figure(harness))
    |> put_ticket_cost(chat)
    |> Multi.update(:job, fn %{step_open: open?} ->
      Job.progress_changeset(chat, %{
        status: if(open?, do: :running, else: chat.status),
        turns: chat.turns + (harness["turns"] || 1),
        usage: Runs.total(chat.id),
        harness_session_id: harness["session_id"] || chat.harness_session_id,
        session_blob: Jobs.session_blob(chat, harness) || chat.session_blob
      })
    end)
    |> Multi.merge(fn %{step_open: open?} ->
      Events.log(Multi.new(), :turn, "chat.turn", {:job, chat.id}, %{
        ticket_id: chat.ticket_id,
        job_id: chat.id,
        payload: %{
          "turn" => turn,
          "run_id" => run,
          "session_id" => harness["session_id"],
          "commit" => payload["commit"],
          # Why there is no commit, when there is none: the worker's reason, kept so the page can
          # say it in the conversation rather than leaving it in the machine's log, which the
          # person in the chat does not read (`docs/design/conversations.md` § Commits).
          "uncommitted" => payload["uncommitted"],
          # The files a message named as not received since the last turn, and why: the worker
          # names a file as there only when the job's folder shows it, and the person who
          # attached it reads this on the turn (`docs/design/attachments.md` § Delivery).
          "files_lost" => payload["files_lost"],
          "interrupted" => payload["interrupted"] == true,
          "usage" => Runs.figure(harness).usage,
          "cost_usd" => harness["cost_usd"],
          "subtype" => harness["subtype"],
          # Whether the harness ended the turn on an error, and what it said: a Codex turn whose
          # commands could not run completes with a `success` subtype's shape and is an error all
          # the same (`docs/design/conversations.md` § Turns), and Claude Code's "Not logged in"
          # is `success` with `is_error`. The page tells the person from these two (`notice/3`).
          "is_error" => harness["is_error"] == true,
          "error" => turn_error(harness),
          # The job's memory as the turn ended, kept here and nowhere else
          # (`docs/design/claude-code-events.md` § Memory).
          "memory" => harness["memory"],
          # Every turn, empty or not: the page reads the newest, so a file the agent fixed stops
          # being listed as refused the turn it is fixed.
          "refused_documents" => refused_in(open?, refused, documents),
          # The pages a turn could not keep, by name with why, beside the documents: the page lists
          # both from the newest turn (`unrecorded/1`).
          "refused_pages" => refused_pages_in(open?, refused_pages, pages)
        }
      })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: chat, turn: event} = changes} ->
        Forge.Jobs.Blobs.announce(changes)
        Proposals.announce(changes)
        Events.notify_job(chat.id, event)
        Events.notify_changed(chat)
        # A turn ending is the event worth a notification; an interrupted one is not, because
        # the person who interrupted it is the person who would be told.
        unless payload["interrupted"] == true do
          push_reply(chat)
          # **Asked here too, not only on the worker.** The worker removes the file unread on a
          # turn that did not end cleanly, which is where `subtype` and `is_error` are known;
          # `interrupted` is on the payload this already reads, so the rule a person's Stop
          # relies on does not live on one side of the channel alone. A frame that says it was
          # interrupted and carries a request anyway is a frame to drop.
          apply_transition_request(chat, payload)
        end

        {:ok, chat}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # **A ticket conversation's turn records its documents under the ticket's lock**, the lock
  # `Engine.accept/5` reads the latest versions under — any conversation of the ticket, not only
  # the step's, because a plain chat may write the same document name. Then what Accept approves
  # is what was latest when it looked, and no turn can land a newer one between its read and its
  # commit. A project chat has no ticket and takes none.
  #
  # Removing it is an equivalent mutant as far as any test can tell: it only matters when a turn's
  # commit lands between Accept's read and its commit, and a test cannot interleave two
  # transactions on one connection (`Forge.Engine.put_decisions/7` says the same of the approval).
  defp lock_step_ticket(multi, %Job{ticket_id: ticket_id}) when is_binary(ticket_id) do
    Multi.run(multi, :ticket_lock, fn repo, _changes ->
      {:ok,
       repo.one!(from t in Forge.Tickets.Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")}
    end)
  end

  defp lock_step_ticket(multi, %Job{}), do: multi

  # A step's turn adds what it used to its ticket's total, which a conversation about a ticket
  # otherwise never does (`docs/design/workflow-grammar-v1.md` § `limits.ticket_tokens`): the step is
  # the ticket's own work, so the cap on later jobs sees it — and nothing the cap finds ends the
  # conversation. The delta, because the turn's figure is the process's running total.
  defp put_ticket_cost(multi, %Job{ticket_id: ticket_id} = chat) when is_binary(ticket_id) do
    if Job.step?(chat) do
      Multi.run(multi, :ticket_cost, fn repo, %{spent_before: before} ->
        delta = Runs.total(chat.id) - before

        {_count, _rows} =
          repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket_id),
            inc: [usage: delta]
          )

        {:ok, delta}
      end)
    else
      multi
    end
  end

  defp put_ticket_cost(multi, %Job{}), do: multi

  # What the conversation asked the engine to do with its ticket, if anything
  # (`docs/design/conversations.md` § Taking a transition).
  #
  # **Called after the turn's transaction, from inside `do_record_turn/3`.** Inside, because a
  # re-sent turn never reaches that function — `record_turn/2` returns on `recorded?/2` first —
  # and taking a transition twice is not taking it twice: the second attempt meets a ticket that
  # has already left the state. After, because entering a merging state does a real git merge
  # once the engine's own transaction commits, which cannot sit inside another one.
  #
  # The turn is recorded either way. Nothing here can fail the turn, whose cost is the one thing
  # that must not be lost.
  #
  # **Left alone by a hold on purpose** (`docs/design/workflow-grammar-v1.md` § Holding a ticket): it
  # moves the ticket in the opener's name, which is a person's own move, and it writes no hold — an
  # agent cannot hold, release or stop anything. What the move would start waits for the release.
  defp apply_transition_request(chat, payload) do
    case request(payload) do
      :none -> :ok
      {:ok, request} -> refuse_or_apply(chat, request)
      {:error, reason} -> refused(chat, nil, reason)
    end
  end

  # The worker's decoded request, or its own complaint about a file it could not decode. Both
  # keys are checked, because a worker that refused the file still reports it: the agent hears
  # why nothing moved rather than nothing at all.
  defp request(%{"transition_request" => %{} = request}), do: {:ok, request}

  defp request(%{"invalid_transition_request" => reason}) when is_binary(reason),
    do: {:error, reason}

  # The key is there and is not of the shape the worker sends, so this is a forged frame — and
  # answering it with `:none` is answering it with silence, where every other malformed request
  # is answered with a reason.
  defp request(%{"transition_request" => _not_a_map}),
    do: {:error, "the request was not a JSON object"}

  defp request(%{"invalid_transition_request" => _not_a_string}),
    do: {:error, "the worker's complaint about the request was not text"}

  defp request(_payload), do: :none

  # **A step's agent cannot move the ticket**: the person ends the step with Accept, and nothing
  # an agent writes is a way past them (`docs/design/conversations.md` § A conversation that is a
  # step). Refused whatever the request, and recorded as any refusal is.
  defp refuse_or_apply(%Job{} = chat, request) do
    if Job.step?(chat),
      do:
        refused(
          chat,
          request,
          "the person ends this step with Accept; you cannot move the ticket"
        ),
      else: do_refuse_or_apply(chat, request)
  end

  defp do_refuse_or_apply(chat, request) do
    case transition_actor(chat, request) do
      {:ok, ticket, user} -> apply_request(chat, ticket, user, request)
      {:error, reason} -> refused(chat, request, reason)
    end
  end

  # Everything that must hold before the engine is asked, each refused with what a person reads.
  # The shape is re-checked although the worker checked it: what crosses the channel is not a
  # guard, the same reason `documents/2` asks again about a name the worker already matched.
  defp transition_actor(chat, request) do
    with :ok <- on_a_ticket(chat),
         :ok <- shaped(request),
         {:ok, user} <- opener(chat),
         ticket = Tickets.get!(chat.ticket_id),
         :ok <- parses(ticket) do
      {:ok, ticket, user}
    end
  end

  # **The pinning is asked about here because the engine would raise on it.**
  # `Engine.choose/4` reads `Tickets.workflow/1`, which is `{:ok, w} = parsed_workflow(ticket)`
  # and so a `MatchError` on a pinning the grammar can no longer build. Raising from here is worse than
  # anywhere else: this runs after the turn's transaction has committed, so the channel's
  # `handle_in("turn", ...)` dies, the worker re-sends, `recorded?/2` says the turn is already
  # recorded, and the request vanishes with no refusal event and nothing said to anyone. Asked
  # and refused instead (§ Taking a transition).
  defp parses(ticket) do
    case Tickets.parsed_workflow(ticket) do
      {:ok, _workflow} ->
        :ok

      {:error, errors} ->
        {:error,
         "this ticket's pinned workflow no longer parses, so nothing can be taken out of " <>
           "any state until a person repins it: " <> ForgeCore.Error.format(errors)}
    end
  end

  defp on_a_ticket(%Job{ticket_id: nil}),
    do: {:error, "this conversation is about the project, and has no ticket to move"}

  defp on_a_ticket(%Job{}), do: :ok

  # **No type guard on `to`.** `apply_request/4` dispatches on the key being *present*, so a
  # `to` of any type beside a `decision` would validate as a decision here and then dispatch as
  # a transition — two models of one request, which is the trap CLAUDE.md names. Both keys
  # present is refused whatever they hold.
  defp shaped(%{"to" => _to, "decision" => _decision}),
    do: {:error, "names both a transition to take and a decision to make; write one or the other"}

  # `comment` is checked before either shape, because `Dir.transition/1` refuses a non-string one
  # and this must agree with it: a frame the worker would have refused must not be applied here
  # with the comment quietly dropped.
  defp shaped(%{"comment" => comment}) when not is_binary(comment) and not is_nil(comment),
    do: {:error, "has a comment that is not text"}

  defp shaped(%{"to" => to}) when is_binary(to) and to != "", do: :ok

  defp shaped(%{"decision" => decision}) when decision in ["approved", "rejected"], do: :ok

  defp shaped(%{"decision" => decision}) when is_binary(decision),
    do: {:error, "has a decision of #{inspect(decision)}, which is not `approved` or `rejected`"}

  defp shaped(_request),
    do:
      {:error,
       "must be one JSON object with either `to` — the state to move to — or " <>
         "`decision`, `approved` or `rejected`"}

  # **Whoever opened the conversation, not whoever is typing.** Read from the first thing logged
  # for this job, which is the only place it is (§ Taking a transition). A conversation a Mix
  # task opened has `:system` for an actor and cannot move a ticket: a `transition.taken` whose
  # actor is nobody, for a move a conversation plainly asked for, is worse than a refusal.
  defp opener(%Job{id: id}) do
    case Events.earliest_for_job(id, "chat.opened") do
      %Event{actor: %{"kind" => "user", "id" => user_id}} ->
        # The non-bang form on purpose: the bang would turn a row that is gone into a crash
        # costing the turn its cost and its commit, where a refusal costs nothing. **Reachable
        # and tested** — an earlier comment here claimed this was an equivalent mutant because
        # nothing deletes a user, which was wrong twice: `Accounts.delete_unapproved_user/2`
        # deletes the row, and `events.actor` is a JSON column with no reference, so an id that
        # never named an account reaches this in one line.
        case Forge.Accounts.get_user(user_id) do
          nil -> {:error, "the person who opened this conversation no longer has an account"}
          user -> standing(user)
        end

      _not_a_person ->
        {:error, "nobody opened this conversation, so there is no one to attribute a move to"}
    end
  end

  # **Read from the row, every time.** Membership is the operator's guard and is reached by
  # calling it; approval and suspension are this path's to ask, because `Projects.role/2` reads
  # only the membership row and a conversation outlives the standing of whoever opened it. Any
  # member can type into it, so without this an account suspended since would still have tickets
  # moved in its name by somebody else's message — the rule `Forge.Workers.create/2` already
  # keeps for a page that holds the user it mounted with (§ Taking a transition).
  defp standing(user) do
    if User.active?(user) do
      {:ok, user}
    else
      {:error,
       "the person who opened this conversation is #{standing_word(User.standing(user))}, " <>
         "so nothing can be done in their name"}
    end
  end

  defp standing_word(:suspended), do: "suspended"
  defp standing_word(:not_approved), do: "not an approved account"

  # `Forge.Operator`, not `Forge.Engine`: the membership guard is the operator's and a chat is a
  # third caller of the same function the page and the API call, with no copy of any rule
  # (§ Taking a transition).
  defp apply_request(chat, ticket, user, %{"to" => to} = request) do
    engine_said(chat, request, Operator.transition(ticket, user, to, comment: comment(request)))
  end

  defp apply_request(chat, ticket, user, %{"decision" => decision} = request) do
    engine_said(
      chat,
      request,
      Operator.decide(ticket, user, decided(decision), comment(request))
    )
  end

  # Named rather than converted, as `Spec.kind/1` names a job's kind: `shaped/1` has already
  # refused anything else, and `String.to_existing_atom/1` on a value off the wire is a different
  # rule in a second place.
  defp decided("approved"), do: :approved
  defp decided("rejected"), do: :rejected

  defp comment(%{"comment" => comment}) when is_binary(comment), do: comment
  defp comment(_request), do: nil

  # A move that happened needs nothing written here: the ticket's own `transition.taken`,
  # approvals and `ticket.stuck` are the record, and a second chat-flavoured copy of them is
  # exactly what would make it distinguishable from a person's choice.
  defp engine_said(_chat, _request, {:ok, _ticket}), do: :ok
  defp engine_said(chat, request, {:error, reason}), do: refused(chat, request, humanise(reason))

  # **The refusal is for the person, and is not said back to the agent.** An earlier attempt put
  # it into the conversation with `send/3` and a `:system` actor. That was wrong three times over
  # and the reasons are worth keeping, because the shape looks right until each is traced:
  #
  #   * `fold/2` hard-codes `role: :user` for every `chat.message` whatever its actor, so the
  #     person read *themselves* saying their request was refused. Every `:system` sender there
  #     was — `Operator.answer_chat/4`, and `mix forge.e2e.chat` on `send/2`'s default actor —
  #     sends text that stands in for the person, which is why that projection was right until
  #     this became the first `chat.message` whose words were the platform's own.
  #   * `Forge.Queue` lists a conversation only when its last message is the agent's. The reply
  #     put the chat in the person's queue and the refusal landed after it and took it out again,
  #     so the notification led to nothing waiting.
  #   * `opening/1` splits the transcript at the last agent reply, so on a reopen the refusal
  #     became the new process's prompt — "the next thing the person said".
  #
  # And a message to a conversation *is* a turn: it would cost money nobody asked for, reset the
  # idle timer that § Lifetime measures from the last human message, and leave a refusal that
  # persists — "a job of `implementing` is still running" — bounded only by the node's daily cap.
  #
  # So this records and notifies, which is what `refused_documents` does for a document that
  # could not be recorded: the person reads it, the agent is not told, and the agent is told in
  # its preamble that it will not be told (§ Taking a transition).
  defp refused(chat, request, reason) do
    Events.append("chat.transition_refused", {:job, chat.id}, %{
      ticket_id: chat.ticket_id,
      job_id: chat.id,
      payload: %{"request" => bounded_request(request), "reason" => reason}
    })

    Events.notify_changed(chat)
    :ok
  end

  # The request is echoed into an event log whose conversation § Lifetime keeps for ever (its
  # words, past the sweep), and it arrived as a file the agent wrote: `read_text/2` caps it at a
  # mebibyte, which is a mebibyte per refused turn. Only the keys the platform reads are kept, each
  # cut to a length that still shows a person what was asked for.
  defp bounded_request(request) when is_map(request) do
    for {key, value} <- request, key in ["to", "decision", "comment"], into: %{} do
      {key, cut(value)}
    end
  end

  defp bounded_request(request), do: cut(request)

  # **`String.slice/3` and not `binary_part/3`.** This is free text the agent wrote, and a byte
  # offset lands inside a multi-byte character about as often as not: the result is an invalid
  # binary, `Jason` refuses to encode it, and the insert raises — *after* the turn's transaction
  # has committed, which is the one failure the comments above spend two paragraphs avoiding.
  # Checked rather than reasoned about: `binary_part(String.duplicate("—", 500), 0, 200)` is
  # `String.valid?/1` false and `Jason.encode/1` answers `{:error, %Jason.EncodeError{}}`.
  #
  # So the unit is characters. 200 of them is a longer binary than 200 bytes and still bounded,
  # which is all this is for.
  defp cut(value) when is_binary(value) do
    if String.length(value) > 200, do: String.slice(value, 0, 200) <> "…", else: value
  end

  defp cut(value), do: value

  # The engine's and the operator's own refusals, in the words the agent and the person read.
  # Every one of them is a reason a person's click is refused too; none is invented here.
  defp humanise(reason) when Forge.Engine.refused?(reason), do: Forge.Engine.refusal(reason)

  # The one refusal a jump meets that carries a ticket (`Forge.ReleaseTickets.put_restorable/2`):
  # said by its number, never the row, which `inspect/1` would write out whole.
  defp humanise({:release_open, %{number: number}}),
    do: "a release is already open: ##{number}; this one cannot be reopened beside it"

  defp humanise(:forbidden),
    do: "the person who opened this conversation is no longer a member of the project"

  defp humanise(:pending_approval),
    do: "a decision on another transition is already pending; decide that one first"

  defp humanise(:queued),
    do: "the ticket is in the merge queue; a person has to take it out before it can be moved"

  defp humanise(:nothing_pending), do: "no transition is waiting for a decision"

  defp humanise(:note_required),
    do: "a rejection needs a comment saying why; the next job reads it"

  defp humanise(:no_such_transition),
    do: "the workflow declares no such transition out of this state"

  defp humanise({:job_live, state}),
    do: "a job of `#{state}` is still running; the ticket has to be cancelled and restored first"

  defp humanise({:updating, state}),
    do:
      "`#{state}` is bringing the branch up to date right now, and the ticket moves on by itself when it is done"

  defp humanise({:step_live, state}),
    do:
      "`#{state}` is a conversation with the person; they end it with Accept, and only then does the ticket move"

  defp humanise({:not_active, status}), do: "the ticket is #{status}"

  defp humanise({:no_version, name}),
    do: "`#{name}` has no version yet, so nothing can approve it"

  # The merging states' own refusals (`Engine.enter/4`). Without these a chat asking for a
  # merging state on a conflicting ticket records `refused: {:merge_conflict, [...]}` as the
  # sentence a person reads. `ForgeWeb.Operator.Actions` has prose for the conflict; the
  # impossible one fell to its catch-all until this branch gave it a line there too.
  defp humanise({:merge_conflict, paths}),
    do:
      "the merge hit conflicts in " <>
        Enum.map_join(paths, ", ", &"`#{&1}`") <> "; they have to be resolved first"

  # Git's own words when it has them — `reason` is whatever the git layer returned, which is a
  # string for a failed command and a term for anything else.
  defp humanise({:merge_impossible, reason}) when is_binary(reason),
    do: "the merge could not be attempted: #{reason}"

  defp humanise({:merge_impossible, reason}),
    do: "the merge could not be attempted: #{inspect(reason)}"

  defp humanise(reason), do: "refused: #{inspect(reason)}"

  # A conversation proposes like any job, and its proposals arrive with the turn rather than
  # with a result: there is no result, because a conversation has no outcome and never calls
  # `Jobs.complete/2`. Recording is idempotent by content, so the same file reported on every
  # turn is stored once (`Forge.Proposals.put_from_result/4`).
  defp put_proposals(multi, chat, payload) do
    proposals =
      Map.new(payload["proposals"] || %{}, fn {file, map} ->
        {file, %Proposal{title: map["title"], body: map["body"], raw: map["raw"]}}
      end)

    Proposals.put_from_result(multi, chat, proposals, payload["invalid_proposals"] || %{})
  end

  # What a conversation left in `out/` besides its proposals, which it means to keep: split into
  # what is written this turn and what is refused, with why. `docs/design/conversations.md`
  # § Commits.
  #
  # Every check is made here, before the transaction, rather than left to fail inside it: the
  # turn's transaction also carries its cost, its commit and its proposals, and the worker
  # forgets a turn once it is answered, an error answer included
  # (`ForgeWorker.Link.handle_reply/3`) — so a document that could not be stored would be a
  # conversation whose spending was never recorded. The worker made the name and file
  # checks already; they are asked again because what crosses the channel is not a guard.
  # Each document goes to the scope its *name* says (`document_scope/2`), which for every name but
  # one is the conversation's single scope. `held` is a rule about the ticket's documents, so it
  # applies only to what is written there: the conversation's own scope has nothing waiting on it,
  # which is why a project chat is handed `%{}` already.
  defp documents(chat, payload) do
    held = held(chat)
    own = document_scope(chat)
    paged = paged_names(chat, payload["documents"] || %{})

    checked =
      (payload["documents"] || %{})
      |> Enum.sort()
      |> Enum.map(fn {name, raw} ->
        scope = document_scope(chat, name)
        holds = if scope == own, do: held, else: %{}
        {scope, name, raw, check(scope, {holds, paged}, name, raw)}
      end)

    write =
      for {scope, name, raw, {:ok, meta}} <- checked,
          not unchanged?(scope, name, raw, chat),
          do: {scope, name, raw, meta}

    refused =
      for {_scope, name, _raw, {:refused, reason}} <- checked, into: %{}, do: {name, reason}

    {write, Map.merge(payload["invalid_documents"] || %{}, refused)}
  end

  @doc """
  The artifact scope a conversation's documents are written in: the ticket for a ticket chat,
  because that is the work it is about; the conversation itself for a project chat, which has
  nothing else to belong to (`docs/design/conversations.md` § Commits).

  **`commit-message` is the exception, and is always the conversation's own.** It says what the
  merge of *this branch* will commit, and a ticket chat's branch is not the ticket's changeset.
  Scoped to the ticket it was one artifact shared by the ticket's own merging state and every
  chat on that ticket, which went wrong in both directions: a chat branch landed under a message
  describing the ticket's whole change, and a chat writing one bumped the version the ticket's
  own merge would then pin and commit. Nothing holds it while a merge approval is pending —
  `Forge.Engine.awaiting_approval/1` is what the transition approves, the changeset — so there
  was no guard to lean on either.

  Public because `Forge.Merge` and the conversation's page both read that document, and which
  scope to look in has one definition.
  """
  @spec document_scope(Job.t(), String.t() | nil) :: Forge.Artifacts.scope()
  def document_scope(chat, name \\ nil)
  def document_scope(%Job{id: id}, @commit_message), do: {:job, id}
  def document_scope(%Job{ticket_id: nil, id: id}, _name), do: {:job, id}
  def document_scope(%Job{ticket_id: ticket_id}, _name), do: {:ticket, ticket_id}

  # Whether this can be recorded as `name` in `scope`: `{:ok, front_matter}`, or refused with
  # why. The workflow's rules where they apply, each with its one definition: the name, the text,
  # the parse, a name that on this ticket is already something a document version would
  # contradict — a transcript, the changeset — and a document a person's decision is waiting on.
  # The front matter comes back because the version is written without a second parse (below).
  defp check(scope, {held, paged}, name, raw) do
    with nil <- ForgeCore.Workflow.document_name_error(name),
         nil <- ForgeCore.Document.text_error(raw),
         {:ok, document} <- parse(raw),
         nil <- kind_error(scope, paged, name),
         nil <- held[name] do
      {:ok, document.front_matter}
    else
      reason when is_binary(reason) -> {:refused, reason}
    end
  end

  defp parse(raw) do
    case ForgeCore.Document.parse(raw) do
      {:ok, document} -> {:ok, document}
      {:error, errors} -> "does not parse as a document: " <> ForgeCore.Error.format(errors)
    end
  end

  # The documents on a ticket that a person's decision is waiting on, by name, with why a chat may
  # not write them now (`docs/design/conversations.md` § Commits). A version the chat wrote would
  # be the latest, and the latest is what both decisions read:
  #
  # - a document carrying an open blocking question, while a job waits — a question counts only
  #   on the latest version, so a version without the block closed it and left the job waiting on
  #   nothing, which nothing then resumed. Asked of the two functions `Operator.answer/4` resumes
  #   on, so the refusal and the resume cannot disagree about what holds a job;
  # - a document the pending transition is waiting to approve — `Engine.decide/4` approves the
  #   latest version, which would have been the chat's, and nobody had seen it.
  #
  # A project chat's documents are its own, and nothing waits on them.
  defp held(%Job{ticket_id: nil}), do: %{}

  defp held(%Job{ticket_id: ticket_id}) do
    ticket = Tickets.get!(ticket_id)

    Map.merge(questioned(ticket), awaiting_approval(ticket))
  end

  defp step_accepted?(chat), do: Job.step?(chat) and accepted?(chat.id)

  defp refused_in(true, refused, _write), do: refused
  defp refused_in(false, refused, write), do: Map.merge(refused, dropped(write))

  # What a turn that landed after Accept would have written, said as refused so the page lists it
  # rather than letting the person think it was kept (`unrecorded/1`).
  defp dropped(write),
    do:
      Map.new(write, fn {_scope, name, _raw, _meta} ->
        {name, "arrived after the step was accepted, so it was not recorded"}
      end)

  defp questioned(ticket) do
    case Jobs.waiting_job(ticket) do
      nil ->
        %{}

      _waiting ->
        ticket.id
        |> Forge.Artifacts.open_blocking_questions()
        |> Enum.group_by(& &1.artifact_version.artifact.name, & &1.key)
        |> Map.new(fn {name, keys} ->
          {name,
           "holds the question a waiting job stopped on (#{Enum.map_join(keys, ", ", &"`#{&1}`")})" <>
             ", and can be written once that is answered"}
        end)
    end
  end

  defp awaiting_approval(ticket) do
    Map.new(Forge.Engine.awaiting_approval(ticket), fn name ->
      {name,
       "is waiting for a person to approve the version they were shown, and can be written " <>
         "once that is decided"}
    end)
  end

  # A document may not take the name of a page: the page's files are `<page>/<file>`, so a
  # document `form` beside a page `form` is a file and a folder of one name in the archive. A page
  # is one the scope already holds, or one the pinned workflow produces and has not published yet.
  defp kind_error(scope, paged, name) do
    case Forge.Artifacts.find(scope, name) do
      %{kind: kind} when kind != :document ->
        "is a #{kind} here, not a document"

      _document_or_nothing ->
        if MapSet.member?(paged, name) or Forge.Pages.get(page_scope(scope), name),
          do: "is a page here, not a document"
    end
  end

  defp page_scope({:job, id}), do: {:chat, id}
  defp page_scope({:ticket, _id} = scope), do: scope

  # Unchanged since this conversation last wrote it — not since anyone did (§ Commits).
  defp unchanged?(scope, name, raw, chat) do
    match?(%{content: ^raw}, Forge.Artifacts.latest_written(scope, name, chat.id))
  end

  # `parse: false`, as a proposal is recorded, and for the reason a conversation's documents are
  # not a job's: a conversation asks in its reply, where the person is. Parsed, a `question` block
  # in a chat's document became a question on the ticket — a blocking one held a waiting job on
  # something nobody had been asked. The block was still checked by `check/4`, which is also where
  # the front matter kept as the version's `meta` comes from (§ Commits).
  # `open?` is read under the ticket's lock, which `Engine.accept/5` holds while it records the
  # press: a turn that lands after Accept — a message sent before it, reaching the worker before
  # the close — records its cost and nothing else, so the next state reads no version nobody
  # accepted and the finished conversation is not set running again.
  defp put_documents(multi, _chat, _write, false), do: multi
  defp put_documents(multi, chat, write, true), do: put_documents(multi, chat, write)

  defp put_documents(multi, chat, write) do
    Enum.reduce(write, multi, fn {scope, name, raw, meta}, multi ->
      Forge.Artifacts.put_version(
        multi,
        {:document, name},
        scope,
        name,
        :document,
        {:job, chat.id},
        %{content: raw, parse: false, meta: meta}
      )
    end)
  end

  # -- pages --------------------------------------------------------------------------------------

  # The pages a turn reports (`docs/design/pages.md` § Recording a publish): `payload["pages"]` is
  # `%{page => %{file => info}}`, the same infos a result's blobs carry, and
  # `payload["invalid_pages"]` is the worker's own refusals, by name with why. A name is refused
  # here when it could not be a page on this ticket: not a name, a document or file the pinned
  # workflow produces under it, or an artifact already holding it as another kind.
  # The workflow is read to know which names are pages only when there is a document to check
  # against them: a turn with none (nearly every turn) costs no parse.
  defp paged_names(_chat, documents) when map_size(documents) == 0, do: MapSet.new()

  defp paged_names(chat, _documents),
    do: for({name, "page"} <- produced_elsewhere(chat), into: MapSet.new(), do: name)

  defp pages(_chat, %{"pages" => pages} = payload) when pages in [nil, %{}],
    do: {%{}, payload["invalid_pages"] || %{}}

  defp pages(_chat, payload) when not is_map_key(payload, "pages"),
    do: {%{}, payload["invalid_pages"] || %{}}

  defp pages(chat, payload) do
    elsewhere = produced_elsewhere(chat)
    scope = document_scope(chat)

    checked =
      for {name, files} <- Enum.sort(payload["pages"] || %{}), is_map(files) do
        {name, files, page_error(scope, elsewhere, name)}
      end

    refused =
      for {name, _files, reason} when is_binary(reason) <- checked, into: %{}, do: {name, reason}

    kept = for {name, files, nil} <- checked, into: %{}, do: {name, files}
    {kept, Map.merge(payload["invalid_pages"] || %{}, refused)}
  end

  defp page_error(scope, elsewhere, name) do
    cond do
      not ForgeCore.Workflow.valid_name?(name) ->
        "must be a single path segment: " <> ForgeCore.Workflow.name_rule()

      kind = other_kind(elsewhere, name) ->
        "is a #{kind} in this ticket's workflow, not a page"

      name in [ForgeCore.Workflow.answers_artifact(), "ticket"] ->
        "#{inspect(name)} is reserved"

      artifact = Forge.Artifacts.find(scope, name) ->
        "is a #{artifact.kind} here, not a page"

      true ->
        nil
    end
  end

  # What the ticket's pinned workflow produces under each name, as the kind a person would call it:
  # a page of a chat may not take the name of another kind, nor a document the name of a page. A
  # project chat has no workflow. The states' entries and the commands' logs and groups: a name
  # the workflow gives a command's group is as taken as one it gives a state.
  defp produced_elsewhere(%Job{ticket_id: nil}), do: %{}

  defp produced_elsewhere(%Job{ticket_id: ticket_id}) do
    case Tickets.parsed_workflow(Tickets.get!(ticket_id)) do
      {:ok, workflow} ->
        states = for {_n, state} <- workflow.states, entry <- state.produces, do: produced(entry)
        commands = for {_n, c} <- workflow.commands, entry <- command_entries(c), do: entry
        Map.new(states ++ commands)

      _unreadable ->
        %{}
    end
  end

  defp produced(entry), do: {ForgeCore.Workflow.produced_name(entry), produced_kind(entry)}

  defp command_entries(%{produces: log, outputs: groups}) do
    logs = if log, do: [{log, "command log"}], else: []
    logs ++ Enum.map(groups, &{ForgeCore.Workflow.group_name(&1), "group of files"})
  end

  defp produced_kind(entry) do
    cond do
      ForgeCore.Workflow.page?(entry) -> "page"
      ForgeCore.Workflow.group?(entry) -> "group of files"
      ForgeCore.Workflow.presentation?(entry) -> "presentation"
      true -> "document"
    end
  end

  # The kind another entry gives `name`, unless it is a page: a chat may publish a page the
  # workflow declares.
  defp other_kind(elsewhere, name) do
    case elsewhere[name] do
      "page" -> nil
      kind -> kind
    end
  end

  defp put_pages(multi, _chat, _pages, false), do: multi

  defp put_pages(multi, chat, pages, true) do
    blobs =
      for {page, files} <- pages,
          {file, info} <- files,
          into: %{},
          do: {page <> "/" <> file, info}

    Forge.Jobs.Blobs.put_pages(
      multi,
      document_scope(chat),
      chat,
      Map.keys(pages),
      blobs,
      always?: false
    )
  end

  defp refused_pages_in(true, refused, _pages), do: refused

  defp refused_pages_in(false, refused, pages),
    do:
      Map.merge(
        refused,
        Map.new(pages, fn {name, _files} ->
          {name, "arrived after the step was accepted, so it was not recorded"}
        end)
      )

  @doc """
  What the conversation's last turn left in `out/` that was not recorded, by name, with why. The
  newest turn's, because every turn reports all of `out/` and says so even when it is nothing.
  """
  @spec unrecorded(String.t()) :: %{String.t() => String.t()}
  def unrecorded(job_id) do
    case Events.latest_for_job(job_id, "chat.turn") do
      %Event{payload: %{"refused_documents" => %{} = refused} = payload} ->
        Map.merge(payload["refused_pages"] || %{}, refused)

      _none ->
        %{}
    end
  end

  defp push_reply(chat), do: Forge.Push.chat_reply(chat)

  # `IS NOT DISTINCT FROM` so that a turn with no run matches another with none (a chat that has
  # no run row at all, which is how the first tests of it were written).
  defp recorded?(job_id, run, turn) do
    Repo.exists?(
      from e in Event,
        where:
          e.job_id == ^job_id and e.type == "chat.turn" and
            fragment("(? -> 'turn')::int = ?", e.payload, ^turn) and
            fragment("(? ->> 'run_id') IS NOT DISTINCT FROM ?::text", e.payload, ^run)
    )
  end

  @doc """
  Records that a conversation's machine is gone, and why. Only `closed` and `accepted` end it
  (`ended?/1`): the next message resumes the session it carried, and starts cold with the replay
  when it carried none (`docs/design/conversations.md` § Lifetime).

  `expect: status` records it only if the row still has the status the caller read, and answers
  `{:error, {:row, {:changed, now}}}` otherwise (`close/2`).

  `result:` is the run's result as the worker reported it. One whose resume the harness
  refused (`Forge.Jobs.resume_refused?/2`) forgets the session it was asked to resume, or every
  send would ask for it again and be refused again: the next one starts cold, with the replay.

  A chat that was closed or went idle is finished; one that lost its machine or its platform is
  `hibernated`, and the difference is whether anyone asked for it — which is not whether it is
  ended: the status reads the same for *End* and for the idle timeout, so `ended?/1` reads the
  reason.

  **A closed one has its branch dealt with here, and nowhere earlier** (`Merge.abandon_chat/1`).
  A conversation with a machine finishes its last turn and pushes it before the worker reports
  the ending, so this is the first moment the branch is the one the conversation left — and the
  credential is revoked first, so nothing can push to it afterwards. Deleting it when the person
  asked would delete a branch the worker was about to push to, and the push would put it back.
  Going idle, losing a machine and a restart are not a person deciding anything, and keep it.
  """
  @spec ended(Job.t(), String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, Job.t()} | {:error, term()}
  def ended(%Job{kind: :chat} = chat, commit, reason, opts \\ []) do
    # What a swap of this conversation's credential already counted, and the login it returned, are
    # not counted again (`Forge.Jobs.Swap.netted/2`).
    opts = Keyword.update(opts, :result, nil, &Forge.Jobs.Swap.netted_result(chat.id, &1))
    status = if reason in [@closed, @accepted, "idle"], do: :finished, else: :hibernated
    forget? = status == :hibernated and refused?(chat, opts[:result])

    worker_id =
      chat.worker_id || Repo.one(from j in Job, where: j.id == ^chat.id, select: j.worker_id)

    Multi.new()
    |> Multi.run(:row, fn repo, _changes -> expected(repo, chat, opts[:expect]) end)
    |> Multi.update(
      :job,
      Job.progress_changeset(
        chat,
        forgetting(%{status: status, finished_at: DateTime.utc_now(:second)}, forget?)
      )
    )
    # A login the last turn refreshed comes back with the report that ends the chat, if the turn
    # report that would have carried it never did (`Forge.Credentials.put_renew/3`).
    |> Forge.Credentials.put_renew(
      chat,
      get_in(opts[:result] || %{}, ["harness", "credential_return"])
    )
    |> Runs.close(chat.id, DateTime.utc_now(:second))
    |> record_transcript(chat, opts[:result])
    |> Events.log(:ended, "chat.ended", actor(opts), %{
      ticket_id: chat.ticket_id,
      job_id: chat.id,
      payload: said_refused(%{"reason" => reason, "commit" => commit}, forget?)
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: chat, ended: event}} ->
        # What a job's completion does, and a conversation's ending has to do too: the
        # credential is no good to anyone once it is over, and the worker's memory is wanted
        # back. Without this the machine stays `busy` for ever and takes no more work — which
        # is not visible anywhere except the next thing that never gets scheduled.
        Tokens.revoke_for_job(chat.id)
        if reason in [@closed, @accepted], do: abandon_branch(chat)
        Workers.release(worker_id)
        Events.notify_job(chat.id, event)
        Events.notify_changed(chat)
        {:ok, chat}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # The process's transcript as a version of the conversation, one a process
  # (`docs/design/storage.md` § Retention and archiving): what a swept conversation links, since the tool calls
  # between its replies are gone from the log by then. Served by the conversation's artifact route.
  defp record_transcript(multi, chat, %{} = result),
    do:
      Jobs.put_transcript(
        multi,
        {:job, chat.id},
        "transcript-chat.jsonl",
        chat,
        # Only the key is read, so a report with nothing else in it still records its transcript.
        %Result{status: :finished, transcript: result["transcript"]}
      )

  defp record_transcript(multi, _chat, nil), do: multi

  defp refused?(chat, %{} = result), do: Jobs.resume_refused?(chat, Result.from_map(result))
  defp refused?(_chat, nil), do: false

  defp forgetting(changes, true),
    do: Map.merge(changes, %{harness_session_id: nil, session_blob: nil})

  defp forgetting(changes, false), do: changes

  defp said_refused(payload, true), do: Map.put(payload, "session", "refused")
  defp said_refused(payload, false), do: payload

  # `:expect` is the status the caller read, locked and compared, the other half of
  # `Forge.Jobs`' check before it marks a row running. Without it — the worker reporting its own
  # ending — there is nothing to compare, because the process that ended is the one telling.
  defp expected(_repo, _chat, nil), do: {:ok, nil}

  defp expected(repo, %Job{id: id}, seen) do
    case repo.one!(from j in Job, where: j.id == ^id, lock: "FOR UPDATE", select: j.status) do
      ^seen -> {:ok, seen}
      now -> {:error, {:changed, now}}
    end
  end

  # After the transaction rather than inside it: the ending is recorded whatever git says, since
  # the worker is waiting on the ack. Each outcome is an event carrying the head, so the sha of
  # discarded work is in the log for as long as the object database still has it.
  defp abandon_branch(chat) do
    case Forge.Merge.abandon_chat(chat) do
      {:ok, :gone} ->
        :ok

      {:ok, {:deleted, how, head}} ->
        branch_event(chat, "chat.branch_deleted", %{"head" => head, "merged" => how == :merged})

      {:ok, {:kept, why, head}} ->
        branch_event(chat, "chat.branch_kept", %{"head" => head, "reason" => to_string(why)})

      {:error, reason} ->
        Logger.warning("chat #{chat.id}: could not deal with its branch: #{inspect(reason)}")
    end
  end

  defp branch_event(chat, type, payload) do
    {:ok, _event} =
      Events.append(type, :system, %{
        ticket_id: chat.ticket_id,
        job_id: chat.id,
        payload: Map.put(payload, "branch", Jobs.chat_branch(chat))
      })

    :ok
  end

  # **A step's conversation is carried on only while its step is the ticket's** — the ticket open,
  # still in that state, this the latest visit, and Accept not pressed. After any of those the
  # step is over, and a conversation in it would be talking to nobody about nothing.
  defp step_still_open(repo, %Job{} = chat) do
    if Job.step?(chat) do
      ticket = repo.get!(Forge.Tickets.Ticket, chat.ticket_id)

      latest =
        repo.one(
          from j in Job,
            where: j.ticket_id == ^chat.ticket_id and j.state == ^chat.state and j.kind == :chat,
            select: max(j.attempt)
        )

      if ticket.status in [:active, :stuck] and ticket.state == chat.state and
           latest == chat.attempt and not accepted?(chat.id),
         do: {:ok, :open},
         else: {:error, :step_over}
    else
      {:ok, :not_a_step}
    end
  end

  @doc """
  Ends a step's conversation because the person accepted it: ended like any conversation, with
  the reason `accepted`, or recorded as ended here when it has no process to tell — one whose
  machine was released is accepted too (`docs/design/conversations.md` § A conversation that is a
  step).
  """
  @spec end_step(Job.t(), keyword()) :: :ok | {:error, term()}
  def end_step(%Job{} = chat, opts \\ []), do: finish(chat, @accepted, opts)

  @doc """
  Stops a step's conversation because its ticket was cancelled, its branch kept
  (`docs/design/conversations.md` § A conversation that is a step). That is not an ending: the
  reason `cancelled` is not one `ended?/1` counts, and a message sent once the ticket is restored
  carries the conversation on.
  """
  @spec cancel_step(Job.t(), keyword()) :: :ok | {:error, term()}
  def cancel_step(%Job{} = chat, opts \\ []), do: finish(chat, @cancelled, opts)

  @doc "Whether Accept ended this step's conversation."
  @spec accepted?(String.t()) :: boolean()
  def accepted?(job_id), do: Events.latest_for_job(job_id, "step.accepted") != nil

  defp restore_branch(chat) do
    %{project: project, ticket: ticket} = context(chat)
    repo = Projects.repo_path(project)
    branch = Jobs.chat_branch(chat)

    if Git.branch_exists?(repo, branch) do
      {:ok, "kept"}
    else
      with :ok <- Git.create_branch(repo, branch, base(project, ticket)), do: {:ok, "recreated"}
    end
  end

  # -- the projection ---------------------------------------------------------------------------

  @typedoc """
  One entry in a conversation. A `:user` message carries the state of its delivery; an
  `:assistant` message is one turn: its `items` in the order they happened, and its `text`, which
  is only what it said — the text blocks, a blank line between each.

  **A `:notice` is the platform's own line in the conversation**, and the only entry neither side
  said: a turn whose work did not reach the branch, standing where that turn is
  (`docs/design/conversations.md` § Commits, `ui.md` § Talk). It is not in `messages/1`, because
  nobody said it.
  """
  @type message ::
          %{role: :user, text: String.t(), at: DateTime.t(), delivered: boolean(), id: String.t()}
          | %{
              role: :assistant,
              text: String.t(),
              items: [item()],
              at: DateTime.t(),
              turn: pos_integer() | nil,
              recorded: %{at: DateTime.t(), seq: pos_integer()} | nil,
              ref: pos_integer() | nil
            }
          | %{role: :notice, text: String.t(), at: DateTime.t(), turn: pos_integer() | nil}
          | %{
              role: :swept,
              text: String.t(),
              at: DateTime.t(),
              days: pos_integer() | nil,
              event: Event.t()
            }
          | %{role: :continued, text: String.t(), at: DateTime.t(), to: String.t() | nil}

  @typedoc """
  One thing in a turn: a block of what the agent said, or something it did.
  """
  @type item :: {:text, String.t()} | {:action, action()}

  @typedoc """
  One tool call, paired with its result. `result` is nil until the result arrives, which is
  what makes a call the one the agent is in the middle of. `children` are the calls a `Task`'s
  subagent made, found by their `parent_tool_use_id`.
  """
  @type action :: %{
          id: String.t() | nil,
          name: String.t() | nil,
          input: map(),
          at: DateTime.t(),
          result:
            nil | %{is_error: boolean(), excerpt: String.t(), bytes: non_neg_integer() | nil},
          children: [action()]
        }

  # What the fold reads and nothing more: a conversation's tool calls are most of its rows and the
  # page that draws a conversation folds only its turns (`docs/design/conversations.md` § Messages
  # are a projection). `job.swept` is the line a swept conversation draws where its calls were.
  @fold_types ~w(chat.message job.harness.delivered job.harness.text job.harness.tool_use
                 job.harness.tool_result chat.turn job.started job.swept job.credential_changed)

  # What `messages/1` reads: the words, and where the turns end. A reply that opened with a call is
  # dated by its first words, and nothing else changes (`said/1` drops a turn that only acted).
  @said_types ~w(chat.message job.harness.delivered job.harness.text chat.turn job.started)

  # The turn in progress, as the now line reads it: the fold's events and the harness's reports.
  @open_types @fold_types ++
                ~w(job.harness.retry job.harness.rate_limit job.harness.memory job.harness.switching)

  @doc """
  The conversation as a person reads it: what each side *said*.

  A turn that only acted and said nothing is left out, and so is every `:notice`, which is the
  platform's own line and nobody's words. Both are in `transcript/1`, which is what the page
  draws; the readers of this one — the queue, the replay a reopened process reads, the push — are
  asking what was said, and a turn that said nothing said nothing.
  """
  @spec messages(String.t()) :: [message()]
  def messages(job_id) do
    job_id
    |> Events.for_job_types(@said_types)
    |> transcript()
    |> said()
  end

  @doc """
  A transcript without the turns that said nothing and without the platform's own lines: what
  `messages/1` is, for a caller that already has the transcript. The page asks whether a
  conversation waits on its person from this, which is what the queue asks it from.
  """
  @spec said([message()]) :: [message()]
  def said(transcript), do: Enum.reject(transcript, &silent?/1)

  defp silent?(%{role: :assistant, text: ""}), do: true
  defp silent?(%{role: :notice}), do: true
  defp silent?(%{role: :swept}), do: true
  defp silent?(%{role: :continued}), do: true
  defp silent?(_message), do: false

  @doc """
  The conversation, folded out of the event log: each turn as the sequence it happened in.

  **A turn is a sequence, not a string.** Each `job.harness.text` event is one content block of
  the agent's reply, and each is its own item; each `tool_use` is an item between them, paired
  with its `tool_result` by id. They used to be joined into one string with nothing between the
  blocks, so the sentence before a tool call ran into the one after it, and the calls were
  dropped on the way (`docs/design/conversations.md` § The page). Nothing new is recorded: this
  stops throwing away what was.

  A subagent's calls — a `parent_tool_use_id` naming a `Task` — fold under that call rather than
  interleaving with the agent's own, and a subagent's text is not the agent's reply. Notices and
  the rest of the harness's bookkeeping are not in it; they are the Activity tab's.

  Takes the job's id, or its events when the caller already has them — the page keeps the log
  it has read and appends to it as events arrive, rather than reading it again for each one.
  """
  @spec transcript(String.t() | [Event.t()]) :: [message()]
  def transcript(job_id) when is_binary(job_id),
    do: job_id |> Events.for_job_types(@fold_types) |> transcript()

  def transcript(events) when is_list(events) do
    %{done: done, open: open, queued: queued} =
      Enum.reduce(events, %{done: [], open: nil, round: 0, queued: []}, &fold/2)

    # The reply being spoken right now, which has had no `chat.turn` to close it yet. Dropping it
    # would mean a conversation showed nothing at all until each turn finished — which is the
    # streaming case, and the whole reason the page subscribes per job.
    #
    # **A message nobody has taken is drawn last**, after whatever is being said, until it is
    # taken (`fold/2`), oldest first.
    done
    |> flush(open)
    |> Enum.reverse()
    |> Kernel.++(Enum.reverse(queued))
    |> Enum.map(&finish_message/1)
  end

  @talk_turns 10

  @doc "The types a conversation's fold reads: what a page of its turns holds."
  @spec fold_types() :: [String.t()]
  def fold_types, do: @fold_types

  @doc "The types of the turn in progress: the fold's, and what the now line reads besides."
  @spec open_types() :: [String.t()]
  def open_types, do: @open_types

  @typedoc "A page of a conversation: its events, the turn it starts after (0: the start), and whether older turns wait."
  @type talk :: %{events: [Event.t()], from: non_neg_integer(), more: boolean()}

  @doc """
  A page of a conversation, **by turns** (`docs/design/ui.md` § Talk): `:latest` is the newest
  ten turns and the open one; `{:older, from}` the ten before the page that starts after `from`;
  `{:since, position}` everything from the turn that holds the event at `position` up — a socket
  rejoining reads back as far as it had. A turn is never split: `from` is always a `chat.turn`'s
  `seq` (0 is the start), and a `from` or a position a client sent is snapped to one, so the page of
  another conversation's numbers reads this one's own events or nothing.

  The events are the fold's types (`transcript/1`), or `types` when a caller needs fewer. The open
  turn — whatever follows the newest `chat.turn` — is always in the newest page, whole.
  """
  @spec talk(String.t(), :latest | {:older, integer()} | {:since, integer()}, [String.t()]) ::
          talk()
  def talk(job_id, request, types \\ @fold_types)

  def talk(job_id, :latest, types) do
    from =
      Repo.one(
        from e in turn_ends(job_id),
          order_by: [desc: e.seq],
          offset: ^@talk_turns,
          limit: 1,
          select: e.seq
      ) || 0

    talk_page(job_id, from, nil, types)
  end

  def talk(job_id, {:older, from}, types) do
    upto = turn_boundary(job_id, from, :le)

    from =
      Repo.one(
        from e in turn_ends(job_id),
          where: e.seq < ^upto,
          order_by: [desc: e.seq],
          offset: ^(@talk_turns - 1),
          limit: 1,
          select: e.seq
      ) || 0

    talk_page(job_id, from, upto, types)
  end

  def talk(job_id, {:since, position}, types),
    do: talk_page(job_id, turn_boundary(job_id, position, :lt), nil, types)

  @doc "The fold's events above `seq`: what a page reads again when it reloads, after the newest it holds."
  @spec talk_after(String.t(), non_neg_integer()) :: [Event.t()]
  def talk_after(job_id, seq) do
    Repo.all(
      from e in Event,
        where: e.job_id == ^job_id and e.type in ^@fold_types and e.seq > ^seq,
        order_by: e.seq
    )
  end

  defp turn_ends(job_id),
    do: from(e in Event, where: e.job_id == ^job_id and e.type == "chat.turn")

  # The newest turn's end at or below `seq` (`:le`) or strictly below it (`:lt`), else the start.
  defp turn_boundary(job_id, seq, :le),
    do: Repo.one(from e in turn_ends(job_id), where: e.seq <= ^seq, select: max(e.seq)) || 0

  defp turn_boundary(job_id, seq, :lt),
    do: Repo.one(from e in turn_ends(job_id), where: e.seq < ^seq, select: max(e.seq)) || 0

  defp talk_page(job_id, from, upto, types) do
    query =
      from e in Event,
        where: e.job_id == ^job_id and e.type in ^types and e.seq > ^from,
        order_by: e.seq

    query = if upto, do: from(e in query, where: e.seq <= ^upto), else: query
    %{events: Repo.all(query), from: from, more: from > 0}
  end

  @doc """
  The events of the turn in progress: the fold's, and what the now line reads besides (a retry, a
  limit, memory), from the newest turn's end — or the newest process's start — up. Empty when no
  turn is open.
  """
  @spec open_turn(String.t()) :: [Event.t()]
  def open_turn(job_id) do
    since =
      Repo.one(
        from e in Event,
          where: e.job_id == ^job_id and e.type in ["chat.turn", "job.started"],
          select: max(e.seq)
      ) || 0

    Events.for_job_types(job_id, @open_types, since)
  end

  @doc """
  The newest message said — in `said/1`'s sense — of `role` (`:any` for either side), or nil:
  what the queue, a ticket's questions and the page's card ask of a conversation. It reads ten
  turns at a time back from the newest and stops at the first that holds one; a conversation with
  none reads back to its start.
  """
  @spec last_said(String.t(), :any | :user | :assistant) :: message() | nil
  def last_said(job_id, role \\ :any),
    do: find_said(job_id, talk(job_id, :latest, @said_types), role)

  defp find_said(job_id, %{events: events, from: from, more: more}, role) do
    found =
      events
      |> transcript()
      |> said()
      |> Enum.filter(&(role == :any or &1.role == role))
      |> List.last()

    if is_nil(found) and more,
      do: find_said(job_id, talk(job_id, {:older, from}, @said_types), role),
      else: found
  end

  # The fold's state: the messages finished so far, newest first; the agent's reply being
  # accumulated; and `round`, which counts the turns the log has closed and the processes it has
  # started. Every piece of an agent reply carries the round it was spoken in, so that a turn
  # split by a message sent in the middle of it is still one turn: `chat.turn` closes both
  # halves, and nothing from an earlier round.

  # **A message is queued until it is taken, and drawn where it was taken** (`docs/design/conversations.md`
  # § The page). It is kept aside, `delivered: false`, and `transcript/1` puts it last; the reply
  # being spoken is not split by it, so the agent's words never push it, and the button on it,
  # up the screen while the turn it exists to stop streams.
  defp fold(%Event{type: "chat.message"} = event, state) do
    message = %{
      role: :user,
      id: to_string(event.seq),
      text: event.payload["text"] || "",
      at: event.inserted_at,
      delivered: false
    }

    %{state | queued: [message | state.queued]}
  end

  # The worker says a message was taken when it writes it (protocol 15), and before that the
  # harness's echo did, late — so this is delivery, not receipt (§ The wire). It places the
  # message: after the reply it waited for when that turn has ended, and in the middle of a turn
  # still open in a log from before 15, where the reply goes on under it as a second half of the
  # same turn (`chat.turn` closes both, `round`).
  defp fold(%Event{type: "job.harness.delivered"} = event, state) do
    id = event.payload["message_id"]

    case Enum.split_with(state.queued, &(&1.id == id)) do
      {[], _kept} -> state
      {[message], kept} -> take(%{state | queued: kept}, [message])
    end
  end

  # A subagent's words are its report to the agent, which the agent then says — or does not —
  # in its own. They are in the Activity tab like every other event.
  defp fold(%Event{type: "job.harness.text", payload: %{"parent_tool_use_id" => parent}}, state)
       when is_binary(parent),
       do: state

  defp fold(%Event{type: "job.harness.text"} = event, state),
    do: add_item(state, {:text, string(event.payload["text"])}, event)

  defp fold(%Event{type: "job.harness.tool_use", payload: payload} = event, state) do
    action = action(payload, event.inserted_at)

    # A child whose parent is nowhere in the log is drawn at the top level rather than dropped.
    case update_action(
           state,
           payload["parent_tool_use_id"],
           &%{&1 | children: [action | &1.children]}
         ) do
      {:ok, state} -> state
      :none -> add_item(state, {:action, action}, event)
    end
  end

  # A result for a call that is nowhere in the log has nothing to pair with. It is still in the
  # log, and in the Activity tab.
  defp fold(%Event{type: "job.harness.tool_result", payload: payload}, state) do
    case update_action(state, payload["tool_use_id"], &%{&1 | result: result(payload)}) do
      {:ok, state} -> state
      :none -> state
    end
  end

  defp fold(%Event{type: "chat.turn"} = event, %{round: round} = state) do
    turn = event.payload["turn"]
    recorded = %{at: event.inserted_at, seq: event.seq}
    stamp = fn message -> stamp(message, round, turn, recorded) end

    %{
      state
      | done:
          state.done
          |> flush(state.open)
          |> Enum.map(stamp)
          |> notice(event, turn),
        open: nil,
        round: round + 1
    }
  end

  # A new process: whatever reply was still open was cut off with the one before it, and what
  # the new one says is its own.
  #
  # **A new process takes every message waiting for it**: the opening it was given includes them
  # (`opening/1`). It is also the only taking a chat's first message ever had, and a Codex
  # conversation's, which no echo named.
  defp fold(%Event{type: "job.started"}, state) do
    state = %{state | round: state.round + 1}
    take(%{state | queued: []}, Enum.reverse(state.queued))
  end

  # The line a swept conversation draws where the sweep stands among what was kept: neither side's words, and not
  # in `said/1` (`docs/design/storage.md` § Retention and archiving).
  defp fold(%Event{type: "job.swept"} = event, state) do
    swept = %{
      role: :swept,
      text: "",
      at: event.inserted_at,
      days: event.payload["days"],
      event: event
    }

    %{state | done: [swept | flush(state.done, state.open)], open: nil}
  end

  # **A swap of credentials is a line, not a message**: where a usage limit cut an answer off and the
  # work went on on another credential (`job.credential_changed` carries the `request` only for a
  # swap; a move at a start has none). After what the cut-off part did and before what the
  # continuation does; neither side's words, and not in `said/1`. Drawn from the record, so it is
  # there after a reload and on another device (`docs/design/ui.md` § Talk).
  defp fold(
         %Event{type: "job.credential_changed", payload: %{"request" => ref} = payload} = event,
         state
       )
       when is_binary(ref) do
    line = %{role: :continued, text: "", at: event.inserted_at, to: payload["to"]}
    %{state | done: [line | flush(state.done, state.open)], open: nil}
  end

  defp fold(%Event{}, state), do: state

  # **The platform's own line, once per turn that could not commit.** Prepended — `done` is
  # newest first — so it stands after the reply of the turn it belongs to, and it is an entry of
  # its own rather than something added to that reply: the words are the platform's, a turn that
  # only acted has no reply to put them on, and a turn split by a message sent in the middle of it
  # has two. A conversation's person is told where they are, rather than only in the machine's
  # log, which is read off the machine by its owner and not by them
  # (`docs/design/conversations.md` § Commits).
  defp notice(done, %Event{payload: payload} = event, turn) do
    done
    |> add_notice(failed(payload), event, turn)
    |> add_notice(uncommitted(payload["uncommitted"]), event, turn)
    |> add_notice(files_lost_notice(payload["files_lost"]), event, turn)
  end

  defp add_notice(done, nil, _event, _turn), do: done

  defp add_notice(done, text, event, turn),
    do: [%{role: :notice, text: text, at: event.inserted_at, turn: turn} | done]

  # **A turn the harness ended on an error says so in the conversation**, which it did not: the
  # page showed the reply, or nothing, and a person read a turn whose every command had failed as
  # a turn that went well. Not an interrupted one — an operator's Stop reports the same subtype and
  # is not a failure (`docs/design/conversations.md` § Turns). An event from before the platform
  # kept `is_error` has none and reads as it always did.
  defp failed(%{"interrupted" => true}), do: nil

  defp failed(%{"is_error" => true} = payload) do
    case payload["error"] do
      text when is_binary(text) and text != "" -> "This turn failed: " <> text
      _none -> "This turn failed."
    end
  end

  defp failed(_payload), do: nil

  # The reason, as long as it is worth keeping on an event: a harness's `result` is its whole reply
  # on a turn that went well, and only an error's is wanted here.
  @turn_error_bytes 500

  defp turn_error(%{"is_error" => true, "result" => text}) when is_binary(text),
    do: String.slice(text, 0, @turn_error_bytes)

  defp turn_error(_harness), do: nil

  # The merge case names the paths, because it is the one a person can do something about. What it
  # does *not* say is that the work is safe: the tree is left as the run left it, so the next turn
  # of this process commits it, and a conversation reopened on a fresh machine resets the tree and
  # takes it (`Checkout.ensure/1` is not resuming then). A sentence promising otherwise would go
  # stale in the transcript where nobody could correct it. Any other failure — a
  # credential refused, a hook, the platform unreachable — is the plain sentence: the turn did not
  # reach the branch, which is the part its person needs either way.
  defp uncommitted(%{"reason" => "merge_unresolved"} = reason) do
    "Nothing from this turn reached the branch: a conflict is unresolved" <>
      conflicted(reason["paths"]) <>
      ". Ask for it to be resolved while this conversation is still on its machine."
  end

  defp uncommitted(%{}), do: "Nothing from this turn reached the branch."
  defp uncommitted(_none), do: nil

  @files_lost_shown 5
  @files_lost_chars 200

  @doc """
  **A file the machine could not put where the agent reads it**, as a line for the person who
  attached it, from a turn's `files_lost`: the page showed the file as sent until this line. The
  worker says which and why; nothing in an entry is trusted to be text, and a long list is cut, as
  a long reason is, so that a hostile name cannot make the line the page. It says what happened to
  the file and not that the agent was told: a message held when its chat closed is never written.
  `nil` when there is nothing to say. Drawn in the transcript and in Activity.
  """
  @spec files_lost_notice(term()) :: String.t() | nil
  def files_lost_notice([_ | _] = lost) do
    entries =
      for %{"file" => file} = entry <- lost, is_binary(file) do
        why =
          if is_binary(entry["why"]),
            do: " (#{String.slice(entry["why"], 0, @files_lost_chars)})",
            else: ""

        "#{String.slice(file, 0, @files_lost_chars)}#{why}"
      end

    case entries do
      [] ->
        nil

      entries ->
        more = length(entries) - @files_lost_shown

        if(length(entries) == 1, do: "A file", else: "#{length(entries)} files") <>
          " sent with a message could not be put where the agent reads it: " <>
          Enum.join(Enum.take(entries, @files_lost_shown), "; ") <>
          if(more > 0, do: "; and #{more} more", else: "") <> "."
    end
  end

  def files_lost_notice(_none), do: nil

  defp conflicted(paths) when is_list(paths) and paths != [],
    do: " in " <> Enum.map_join(paths, ", ", &string/1)

  defp conflicted(_none), do: ""

  @doc """
  One tool call as the transcript holds it, from a `tool_use` event's payload. The agent wrote the
  input, so nothing in it is trusted to have the type its tool's schema says: a name that is not
  text has none, and an input that is not a map is empty.
  """
  @spec action(map(), DateTime.t()) :: action()
  def action(payload, at) do
    %{
      id: payload["id"],
      name: if(is_binary(payload["name"]), do: payload["name"]),
      input: if(is_map(payload["input"]), do: payload["input"], else: %{}),
      at: at,
      result: nil,
      children: []
    }
  end

  @doc "A call's result, from a `tool_result` event's payload."
  @spec result(map()) :: map()
  def result(payload) do
    %{
      is_error: payload["is_error"] == true,
      excerpt: string(payload["excerpt"]),
      bytes: payload["bytes"]
    }
  end

  defp string(text) when is_binary(text), do: text
  defp string(_other), do: ""

  # Items are kept newest first while the turn is folded, and put in order when it is finished.
  defp add_item(%{open: nil} = state, item, event),
    do: %{
      state
      | open: %{
          role: :assistant,
          items: [item],
          at: event.inserted_at,
          turn: nil,
          recorded: nil,
          ref: ref(item, event),
          round: state.round
        }
    }

  defp add_item(%{open: open} = state, item, event),
    do: %{state | open: %{open | items: [item | open.items], ref: open.ref || ref(item, event)}}

  # Where a reply began being *said*: the `seq` of its first text block, which neither the calls
  # before it nor a later block moves, and which a page of the fold holding fewer events than
  # another agrees on (`reply_ref/1`).
  defp ref({:text, _text}, event), do: event.seq
  defp ref(_item, _event), do: nil

  # The call `id`, wherever it is: the reply being spoken, a half of it that a message sent
  # mid-turn closed, or an earlier turn a late result or a subagent still reporting belongs to.
  # Tool ids are unique, so the first match is the call.
  defp update_action(_state, nil, _fun), do: :none

  defp update_action(state, id, fun) do
    case update_message(state.open, id, fun) do
      {:ok, open} ->
        {:ok, %{state | open: open}}

      :none ->
        with {:ok, done} <- update_done(state.done, id, fun), do: {:ok, %{state | done: done}}
    end
  end

  defp update_done([], _id, _fun), do: :none

  defp update_done([%{role: :assistant} = message | rest], id, fun) do
    case update_message(message, id, fun) do
      {:ok, message} -> {:ok, [message | rest]}
      :none -> with {:ok, rest} <- update_done(rest, id, fun), do: {:ok, [message | rest]}
    end
  end

  defp update_done([message | rest], id, fun) do
    with {:ok, rest} <- update_done(rest, id, fun), do: {:ok, [message | rest]}
  end

  defp update_message(nil, _id, _fun), do: :none

  defp update_message(message, id, fun) do
    case update_in_items(message.items, id, fun) do
      {:ok, items} -> {:ok, %{message | items: items}}
      :none -> :none
    end
  end

  defp update_in_items([], _id, _fun), do: :none

  defp update_in_items([{:action, %{id: id} = action} | rest], id, fun),
    do: {:ok, [{:action, fun.(action)} | rest]}

  defp update_in_items([{:action, action} = item | rest], id, fun) do
    case update_in_items(Enum.map(action.children, &{:action, &1}), id, fun) do
      {:ok, children} ->
        {:ok, [{:action, %{action | children: Enum.map(children, &elem(&1, 1))}} | rest]}

      :none ->
        with {:ok, rest} <- update_in_items(rest, id, fun), do: {:ok, [item | rest]}
    end
  end

  defp update_in_items([item | rest], id, fun) do
    with {:ok, rest} <- update_in_items(rest, id, fun), do: {:ok, [item | rest]}
  end

  defp stamp(%{role: :assistant, round: round, turn: nil} = message, round, turn, recorded),
    do: %{message | turn: turn, recorded: recorded}

  defp stamp(message, _round, _turn, _recorded), do: message

  # A user message arriving mid-reply ends the assistant message being accumulated.
  defp flush(acc, nil), do: acc
  defp flush(acc, open), do: [open | acc]

  # Messages taken, oldest first, stand after whatever was said before: the reply being spoken is
  # closed first, so the next words are a reply of their own.
  defp take(state, messages) do
    taken = Enum.map(messages, &%{&1 | delivered: true})
    %{state | done: Enum.reduce(taken, flush(state.done, state.open), &[&1 | &2]), open: nil}
  end

  defp finish_message(%{role: :assistant, items: items} = message) do
    items = items |> Enum.reverse() |> Enum.map(&finish_item/1)

    text =
      for({:text, text} <- items, do: String.trim(text))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    message |> Map.delete(:round) |> Map.merge(%{items: items, text: text})
  end

  defp finish_message(message), do: message

  defp finish_item({:action, action}), do: {:action, finish_action(action)}
  defp finish_item(item), do: item

  defp finish_action(action),
    do: %{action | children: action.children |> Enum.reverse() |> Enum.map(&finish_action/1)}

  @typedoc """
  What the agent is doing right now, when a turn is open: the call with no result yet, a retry,
  a limit that stopped it and when it lifts, or what the job's memory did.
  """
  @type now ::
          {:action, action()}
          | {:switching}
          | {:retrying, integer() | nil, integer() | nil}
          | {:rate_limited, DateTime.t() | nil}
          | {:memory, map()}
          | nil

  @doc """
  What the now line says (`docs/design/ui.md` § Talk): the call the agent is in the middle of, or
  — when the latest thing the harness reported since was a retry, a limit that refused it or what
  the job's memory did — that.

  Nil when no turn is open. A retry, a limit or a memory event is not a line in the transcript,
  because it is not something the agent did; it is what is happening instead, until something
  else is reported.
  """
  @now_types ~w(job.harness.retry job.harness.rate_limit job.harness.memory job.harness.text
                job.harness.tool_use job.harness.tool_result job.harness.switching)

  @spec now([Event.t()]) :: now()
  def now(events) do
    open =
      events
      |> Enum.reverse()
      |> Enum.take_while(&(&1.type not in ["chat.turn", "job.started"] and not swapped?(&1)))

    # A credential being asked for is what is happening while it is the newest thing reported. Once
    # the ask came to nothing (`none`, `no_answer`) it is not: the limit is, as it was.
    switching? =
      match?(
        %Event{type: "job.harness.switching", payload: %{"state" => "asking"}},
        Enum.find(open, &(&1.type in @now_types))
      )

    if switching?,
      do: {:switching},
      else: now_of(Enum.reject(open, &(&1.type == "job.harness.switching")))
  end

  defp now_of(open) do
    case Enum.find(open, &(&1.type in @now_types)) do
      %Event{type: "job.harness.retry", payload: payload} ->
        {:retrying, payload["attempt"], payload["max_retries"]}

      %Event{type: "job.harness.rate_limit", payload: %{"status" => "rejected"} = payload} ->
        {:rate_limited, epoch(payload["resets_at"])}

      # What memory is doing, until the agent does something else (`docs/design/capacity.md`
      # § Memory, which a job holds rather than spends).
      %Event{type: "job.harness.memory", payload: payload} ->
        {:memory, payload}

      # The agent's side of the turn, both halves of it if a message sent mid-turn split it:
      # that message is queued behind the call in flight, which is still what the agent is doing.
      _other ->
        open
        |> Enum.reverse()
        |> transcript()
        |> Enum.flat_map(fn
          %{role: :assistant, items: items} -> items
          _said -> []
        end)
        |> pending()
    end
  end

  # The event a swap of credentials records: what is happening ended with it, and the rate-limit
  # report before it described the credential the chat has left.
  defp swapped?(%Event{type: "job.credential_changed", payload: %{"request" => ref}})
       when is_binary(ref),
       do: true

  defp swapped?(%Event{}), do: false

  # The worker's integer, and `DateTime.from_unix!/1` raises on one outside the calendar — a
  # milliseconds value, say. A reset that cannot be read is said as a limit without a time, the
  # way `Forge.Credentials` reads the same field, rather than a page that cannot mount.
  defp epoch(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      {:error, _outside} -> nil
    end
  end

  defp epoch(_other), do: nil

  # The last call with no result, innermost first: a `Task` is waiting on its subagent, and what
  # the subagent is doing is the more useful thing to say.
  defp pending(items) do
    items
    |> Enum.reverse()
    |> Enum.find_value(fn
      {:action, action} -> open_action(action)
      _text -> nil
    end)
    |> case do
      nil -> nil
      action -> {:action, action}
    end
  end

  defp open_action(%{result: nil} = action),
    do: action.children |> Enum.reverse() |> Enum.find_value(&open_action/1) || action

  defp open_action(_resolved), do: nil

  @doc """
  What a step's conversation says to start with when nobody has said anything: the platform's
  words, not the person's — never logged as a `chat.message`, so the page does not show it as
  something they typed. The step's prompt is in the manifest (`ForgeCore.Prompt.chat_manifest/2`).
  """
  @spec step_kickoff() :: String.t()
  def step_kickoff do
    "Begin the step described under \"This step\" in the manifest: read its inputs, say where " <>
      "you are starting from, and ask the person what you need to know. Write the step's " <>
      "documents to `out/` as you learn more, and keep them current as the conversation goes."
  end

  @doc "The `step` a conversation was opened with (`state`, `visit`, `entered`), or nil."
  @spec opened_step(String.t()) :: map() | nil
  def opened_step(job_id) do
    case Events.latest_for_job(job_id, "chat.opened") do
      %Event{payload: %{"step" => %{} = step}} -> step
      _plain_chat -> nil
    end
  end

  @doc """
  Whether a turn of this conversation is still in flight: it has been asked something, or begun,
  and the platform has not yet recorded the turn that answers it. False for one with no process
  (`:hibernated`, `:finished`) — nothing is going to reply — and for a reopened one nobody has
  spoken to. Accept waits on it, so a document the reply is still writing is not accepted half
  written (`docs/design/conversations.md` § A conversation that is a step).
  """
  @spec in_flight?(Job.t()) :: boolean()
  def in_flight?(%Job{id: id}) do
    case Repo.one(from j in Job, where: j.id == ^id, select: j.status) do
      status when status in [:pending, :running] ->
        # One look above the newest turn's end for anything that is a turn begun: `EXISTS`, which
        # stops at the first, and not the job's log reversed to find where the last turn ended.
        newest =
          Repo.one(
            from e in Event, where: e.job_id == ^id and e.type == "chat.turn", select: max(e.seq)
          )

        Repo.exists?(
          from e in Event,
            where: e.job_id == ^id and e.seq > ^(newest || 0),
            # A `delivered` is the agent having taken a message it was sent while a turn ran: the
            # reply to it has not begun, and Accept must not be pressed meanwhile.
            where:
              e.type in ~w(chat.opened chat.message job.harness.delivered job.harness.text
                           job.harness.tool_use job.harness.tool_result) or
                (e.type == "job.credential_changed" and
                   not is_nil(fragment("?->>'request'", e.payload)))
        )

      _dormant ->
        false
    end
  end

  @doc """
  What a conversation's next process starts with: what was said before it, and what it answers.

  **Split at the agent's last reply.** Everything up to it is the conversation so far — what the
  person said and what they were told — rendered oldest first as `:replay`, which the worker
  writes to `$FORGE_JOB/conversation.md` and the manifest names. What the person said after it
  is `:prompt`, the message the process opens with. A conversation that has never been answered
  has no replay and its whole opening is the prompt, which is a first start; one whose last word
  was the agent's has a replay and no prompt, and the worker then holds the prompt until the
  person's next message (`docs/design/conversations.md` § Lifetime).

  That second case is a reopen, and it is why this exists. The prompt used to be the first
  `chat.message` and nothing else, so a reopened conversation began by answering its opening
  message a second time, as though new, and knew nothing that was said after it.

  Messages sent while the conversation waited for a machine are after the last reply too, so
  they are answered rather than pushed to nobody. What the split cannot see: a turn that said
  nothing leaves the message before it looking unanswered, and it is answered again. A message
  queued mid-turn that the process never took is after the last reply too, because the projection
  draws a message nobody has taken at the bottom (`transcript/1`), so it is answered by the next
  process rather than read as answered.
  """
  @spec opening(String.t()) :: %{replay: String.t() | nil, prompt: String.t() | nil}
  def opening(job_id) do
    {said, waiting} = job_id |> messages() |> name_files(job_id) |> split_at_last_reply()

    %{
      replay: render_replay(said),
      prompt:
        case waiting do
          [] -> nil
          texts -> Enum.join(texts, "\n\n")
        end
    }
  end

  # A person's message names the files that came with it where the agent reads it, as the push of a
  # live one does (`docs/design/attachments.md` § Delivery): a reopened conversation, or one that
  # started after the message was sent, reads the same words.
  defp name_files(messages, job_id) do
    seqs = for %{role: :user, id: id} <- messages, do: String.to_integer(id)

    case Attachments.for_events(seqs) do
      files when map_size(files) == 0 ->
        messages

      files ->
        pool = pool(Repo.get!(Job, job_id))

        Enum.map(messages, fn
          %{role: :user, id: id, text: text} = message ->
            {named, failed} =
              Attachments.message_files(pool, Map.get(files, String.to_integer(id), []))

            %{message | text: ForgeCore.Prompt.with_files(text, named, failed)}

          other ->
            other
        end)
    end
  end

  defp split_at_last_reply(messages) do
    case messages |> Enum.reverse() |> Enum.find_index(&(&1.role == :assistant)) do
      nil ->
        {[], user_texts(messages)}

      from_end ->
        {said, after_it} = Enum.split(messages, length(messages) - from_end)
        {said, user_texts(after_it)}
    end
  end

  defp user_texts(messages), do: for(%{role: :user, text: text} <- messages, do: text)

  defp render_replay([]), do: nil

  defp render_replay(said) do
    """
    # The conversation so far

    Everything said before this process started, oldest first. It ends with your last reply;
    the person's next message is at the end of your prompt, not here.

    """ <> Enum.map_join(said, "\n", &replay_entry/1)
  end

  defp replay_entry(%{role: :user, text: text, at: at}),
    do: "## The person, #{stamp(at)}\n\n#{text}\n"

  # No `chat.turn` closed it: the process stopped while it was still speaking. Said so, because
  # a reply that ends mid-sentence reads as a finished one that trailed off.
  defp replay_entry(%{role: :assistant, text: text, at: at, turn: nil}),
    do: "## You, #{stamp(at)} — cut off: the process stopped before this reply ended\n\n#{text}\n"

  defp replay_entry(%{role: :assistant, text: text, at: at}),
    do: "## You, #{stamp(at)}\n\n#{text}\n"

  defp stamp(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @doc """
  The questions a reply asked, in the order it asked them; empty when it asked none.

  A message *is* a body, so the parser a document uses parses it — nothing new in core. Every
  chat question is blocking, because the turn has ended and the agent is waiting whichever way
  the flag was written; `blocking: :always` also stops one question written without an assumption
  from failing the parse of the whole message and taking the question with it. Nothing else is
  lenient: a block the parser refuses leaves the reply as prose, with no form.
  See `docs/design/conversations.md` § Asking a question.
  """
  @spec questions(message() | nil) :: [ForgeCore.Document.Question.t()]
  def questions(%{role: :assistant, text: text}) do
    case ForgeCore.Document.parse(text, blocking: :always) do
      {:ok, %ForgeCore.Document{questions: questions}} -> questions
      _none -> []
    end
  end

  def questions(_message), do: []

  @doc """
  The one message that answers a reply's questions: each question's text in bold, and beneath it
  the chosen label, the note beside it, or what was typed instead — in the order they were asked.

  `answers` maps each key to `%{choice:, text:}`. Refused, so nothing is sent, when a key is not
  one of the questions (`:stale` — the reply is not the one the form was drawn for), when a
  question has no answer (`{:unanswered, keys}` — in a chat every question is required), or when
  a choice is not one of its question's labels (`{:not_an_option, key, choice}`).
  """
  @spec answer_text([ForgeCore.Document.Question.t()], %{String.t() => map()}) ::
          {:ok, String.t()} | {:error, term()}
  def answer_text(questions, answers) do
    answers = Map.new(answers, fn {key, answer} -> {key, blank_answer(answer)} end)

    with :ok <- asked(questions, answers),
         :ok <- all_answered(questions, answers),
         :ok <- answer_choices(questions, answers) do
      {:ok, Enum.map_join(questions, "\n\n", &answer_line(&1, answers[&1.key]))}
    end
  end

  @doc """
  Names the reply `messages` ends on — what was said, `messages/1` — so a form drawn for it can
  tell whether it is still the reply waiting: a later reply may ask a question under the same key,
  and answering it with the earlier form's choices would answer a question nobody saw. Nil when
  the last thing said is not a reply.

  The `seq` of the reply's first words. A later reply starts later, so its name differs; it does
  not move while the reply is still arriving — a name taken from its text would change with every
  block, and the form's draft with it — and it **does not depend on how many messages were read**,
  which a page of a conversation's turns, the queue and the operator's answer each read a different
  number of: counting them was what this used to do.
  """
  @spec reply_ref([message()]) :: String.t() | nil
  def reply_ref(messages) do
    case List.last(messages) do
      %{role: :assistant, ref: ref} when is_integer(ref) -> Integer.to_string(ref)
      _other -> nil
    end
  end

  defp asked([], _answers), do: {:error, :stale}

  defp asked(questions, answers) do
    keys = MapSet.new(questions, & &1.key)
    if Enum.all?(Map.keys(answers), &MapSet.member?(keys, &1)), do: :ok, else: {:error, :stale}
  end

  defp all_answered(questions, answers) do
    case for(q <- questions, Map.get(answers, q.key, {nil, nil}) == {nil, nil}, do: q.key) do
      [] -> :ok
      keys -> {:error, {:unanswered, keys}}
    end
  end

  defp blank_answer(answer) do
    {Forge.Artifacts.Answer.blank(Map.get(answer, :choice)),
     Forge.Artifacts.Answer.blank(Map.get(answer, :text))}
  end

  defp answer_choices(questions, answers) do
    Enum.find_value(questions, :ok, fn question ->
      {choice, _text} = answers[question.key]

      if choice && not ForgeCore.Document.Question.offers?(question, choice),
        do: {:error, {:not_an_option, question.key, choice}}
    end)
  end

  defp answer_line(question, {choice, text}) do
    answer = Forge.Artifacts.Answer.reads(choice, text)
    "**#{question.text}**\n#{answer}"
  end

  @doc "The conversations an operator can see for a project, newest first."
  @spec list_for_project(String.t()) :: [Job.t()]
  def list_for_project(project_id), do: Jobs.chats_for_project(project_id)

  @typedoc "A conversation as a list draws it: enough to recognise it and decide to open it."
  @type summary :: %{
          chat: Job.t(),
          project: Projects.Project.t(),
          ticket: Tickets.Ticket.t() | nil,
          live: boolean(),
          waiting: boolean(),
          ended: boolean(),
          step: boolean(),
          said: {:user | :agent, String.t()} | nil,
          first: String.t() | nil,
          at: DateTime.t()
        }

  @doc """
  Conversations for a list, the most recently used first.

  `:ticket_id` narrows it to one ticket's, `:project_id` to one project's; `:for` narrows it to
  the projects one user is a member of, which is what every operator surface passes. Without any
  of them this is every conversation on the node, and only the command line may ask for that.

  **Most recently used is the last thing said in it** by either side, and its start for one where
  nothing has been said yet; each summary's `at` is that moment. Neither the project nor whether
  the conversation is live plays a part: splitting out the live ones is the list's to draw
  (`ForgeWeb.Conversations.list/1`), so that the order is one rule for every caller. A conversation
  is kept for ever, so this list only grows, and what it is for is finding one again.
  """
  @spec summaries(keyword()) :: [summary()]
  def summaries(opts \\ []) do
    chats =
      cond do
        id = Keyword.get(opts, :ticket_id) -> Jobs.chats_for_ticket(id)
        id = Keyword.get(opts, :project_id) -> Jobs.chats_for_project(id)
        user = Keyword.get(opts, :for) -> for_user(user)
        true -> Repo.all(node_wide())
      end

    decorate(chats)
  end

  defp node_wide, do: from(j in Job, where: j.kind == :chat, order_by: [desc: j.inserted_at])

  @doc """
  How many conversations a user can see, and how many of them are live: the title menu's line for
  Chats (`docs/design/ui.md` § The title menu). Scoped as `summaries(for: user)` is, and counted
  in the database rather than by building that list.
  """
  @spec counts(User.t()) :: %{live: non_neg_integer(), total: non_neg_integer()}
  def counts(%User{} = user) do
    project_ids = Enum.map(Forge.Projects.list(user), & &1.id)

    Repo.one(
      from j in Job,
        where: j.kind == :chat and j.project_id in ^project_ids,
        select: %{
          live: filter(count(j.id), j.status in ^@live_statuses),
          total: count(j.id)
        }
    )
  end

  # A row carries the project's name and the last thing the agent said, so an unscoped list is a
  # transcript leak and not only a name one. See `docs/design/identity.md` § Read scoping.
  defp for_user(%User{} = user) do
    project_ids = Enum.map(Forge.Projects.list(user), & &1.id)
    Repo.all(from j in node_wide(), where: j.project_id in ^project_ids)
  end

  defp decorate([]), do: []

  defp decorate(chats) do
    # Three queries for any number of conversations rather than three per conversation: a list
    # is the one place an N+1 is not merely slow but grows with the product's own history.
    projects = by_id(Projects.Project, Enum.map(chats, & &1.project_id))
    tickets = by_id(Tickets.Ticket, Enum.reject(Enum.map(chats, & &1.ticket_id), &is_nil/1))
    said = last_said_by(Enum.map(chats, & &1.id))
    turns = last_turn(Enum.map(chats, & &1.id))
    taken = last_delivery(Enum.map(chats, & &1.id))
    first = opening_words(Enum.map(chats, & &1.id))
    ended = ended_ids(Enum.map(chats, & &1.id))

    chats
    |> Enum.map(fn chat ->
      {last, at, seq} = said[chat.id] || {nil, chat.inserted_at, 0}

      %{
        chat: chat,
        project: projects[chat.project_id],
        ticket: tickets[chat.ticket_id],
        live: live?(chat),
        waiting: live?(chat) and turn_ended?(last, turns[chat.id], taken[chat.id], seq),
        # Told from the events, not the status (`ended?/1`), in the one query above. A list draws
        # *End* on a live row that is not a step's, and *ended* on one a person ended.
        ended: chat.id in ended,
        step: Job.step?(chat),
        said: last,
        # What the person opened it with: a conversation has no title, and this is what a list
        # names it by (`title/3`).
        first: first[chat.id],
        at: at
      }
    end)
    # Newest use first, compared as times: `DateTime` is a struct, and the term order of a struct
    # compares its fields in key order — the day before the month before the year — so an
    # `>=` on the timestamps put 31 October above 1 November. Events are stamped to the second,
    # so a tie is common: the later start first, then the id, so that the order never depends on
    # what the query happened to return.
    |> Enum.sort(fn a, b ->
      case {DateTime.compare(a.at, b.at),
            DateTime.compare(a.chat.inserted_at, b.chat.inserted_at)} do
        {:gt, _} -> true
        {:lt, _} -> false
        {:eq, :gt} -> true
        {:eq, :lt} -> false
        {:eq, :eq} -> a.chat.id >= b.chat.id
      end
    end)
  end

  # Waiting on a person is the agent having spoken last and its turn having ended, which is what
  # the queue reads too (`waiting?/1`): a `chat.turn` after the last words, in the log and not in a
  # folded transcript, because a list folds none. **And no delivery after those words**: a message
  # sent mid-turn and taken once the turn ended is the agent working again, whatever it has said
  # of it so far (`docs/design/conversations.md` § In the queue).
  defp turn_ended?({:agent, _text}, turn_seq, delivery_seq, last_seq),
    do: (turn_seq || 0) > last_seq and (delivery_seq || 0) < last_seq

  defp turn_ended?(_last, _turn_seq, _delivery_seq, _last_seq), do: false

  defp by_id(_schema, []), do: %{}

  defp by_id(schema, ids),
    do: schema |> where([r], r.id in ^Enum.uniq(ids)) |> Repo.all() |> Map.new(&{&1.id, &1})

  # The last thing said in each conversation, in one query. `distinct` on the job with the order
  # descending by seq is Postgres's DISTINCT ON: the newest row per job and nothing else.
  defp last_said_by(job_ids) do
    Repo.all(
      from e in Event,
        where: e.job_id in ^job_ids and e.type in ["chat.message", "job.harness.text"],
        # A subagent's text is its report to the agent, not the agent speaking — the rule
        # `transcript/1` follows.
        where: fragment("(? ->> 'parent_tool_use_id') IS NULL", e.payload),
        distinct: e.job_id,
        order_by: [asc: e.job_id, desc: e.seq],
        select: {e.job_id, e.type, e.payload, e.inserted_at, e.seq}
    )
    |> Map.new(fn {id, type, payload, at, seq} ->
      {id, {{role(type), payload["text"] || ""}, at, seq}}
    end)
  end

  # The newest `chat.turn` of each conversation, as its sequence: the same DISTINCT ON.
  defp last_turn(job_ids) do
    Repo.all(
      from e in Event,
        where: e.job_id in ^job_ids and e.type == "chat.turn",
        distinct: e.job_id,
        order_by: [asc: e.job_id, desc: e.seq],
        select: {e.job_id, e.seq}
    )
    |> Map.new()
  end

  # The newest `job.harness.delivered` of each conversation, as its sequence: the same DISTINCT ON.
  defp last_delivery(job_ids) do
    Repo.all(
      from e in Event,
        where: e.job_id in ^job_ids and e.type == "job.harness.delivered",
        distinct: e.job_id,
        order_by: [asc: e.job_id, desc: e.seq],
        select: {e.job_id, e.seq}
    )
    |> Map.new()
  end

  @doc """
  What each conversation was opened with, by id: the first line of what its first message said —
  or, when that said nothing and only carried files, **the name of the first file** — for `title/3`
  to name it by (`docs/design/ui.md` § A chat). One query for the messages and, when some of them
  have no words, two more for the files of those (`Attachments.entries_for_events/1`), however many
  conversations are asked of; the page and the lists read it the same way. A conversation with no message yet has no entry.

  The first message is the oldest `chat.message`, the same `DISTINCT ON` as `last_said_by/1`,
  ascending.
  """
  @spec opening_words([String.t()]) :: %{String.t() => String.t()}
  def opening_words(job_ids) do
    firsts =
      Repo.all(
        from e in Event,
          where: e.job_id in ^job_ids and e.type == "chat.message",
          distinct: e.job_id,
          order_by: [asc: e.job_id, asc: e.seq],
          select: {e.job_id, e.seq, e.payload}
      )

    files =
      for({_id, seq, payload} <- firsts, String.trim(payload["text"] || "") == "", do: seq)
      |> Attachments.entries_for_events()

    Map.new(firsts, fn {id, seq, payload} ->
      {id, words(payload["text"], files[seq])}
    end)
  end

  defp words(text, files) do
    if String.trim(text || "") == "" do
      case files do
        [file | _] -> file.file || file.original
        _none -> ""
      end
    else
      text
    end
  end

  @doc """
  What a conversation is called where it is listed or open (`docs/design/ui.md` § A chat): a
  workflow step's chat is its ticket's, since the step is the ticket's work; any other is the
  first line of what the person opened it with; one with nothing said yet is *Chat*. A
  conversation has no stored title, and this is not one — it is read from what is there.
  """
  @spec title(Job.t(), Tickets.Ticket.t() | nil, String.t() | nil) :: String.t()
  def title(%Job{state: state}, %Tickets.Ticket{title: title}, _first) when state != nil,
    do: title

  def title(_chat, _ticket, first) when is_binary(first) do
    case first |> String.split("\n", trim: true) |> Enum.map(&String.trim/1) do
      [line | _] when line != "" -> String.slice(line, 0, 120)
      _blank -> "Chat"
    end
  end

  def title(_chat, _ticket, _first), do: "Chat"

  @doc """
  The machine a conversation holds, for its details (`docs/design/ui.md` § A chat): its provider,
  memory and cores, its id at the provider, and whose it is. Nil when it holds none — waiting for
  one, or stopped, which releases it: `worker_id` outlives the run, so it is read only while the
  conversation is running on it.

  Every member of the project may see this shape. **Whose machine it is decides only whether a
  page links to it**, because the machines' pages are their owner's (`docs/design/identity.md`
  § Workers); `owner_id` is here so the page can ask that, never to name the owner.
  """
  @spec machine(Job.t()) ::
          %{
            id: String.t(),
            provider: String.t() | nil,
            provider_id: String.t() | nil,
            memory: non_neg_integer() | nil,
            cores: non_neg_integer() | nil,
            owner_id: String.t() | nil
          }
          | nil
  def machine(%Job{status: :running, worker_id: worker_id}) when is_binary(worker_id) do
    case Workers.get(worker_id) do
      nil ->
        nil

      worker ->
        %{
          id: worker.id,
          provider: worker.provider,
          provider_id: worker.provider_id,
          memory: worker.memory_budget,
          cores: worker.cores,
          owner_id: worker.user_id
        }
    end
  end

  def machine(_chat), do: nil

  defp role("chat.message"), do: :user
  defp role(_harness_text), do: :agent

  @doc """
  What every job that already ran on this ticket did, for a conversation to read.

  One entry per workflow job, oldest first: a short metadata document, and the store key and
  token for its transcript. **The transcript is fetched by the worker, not inlined here.** They
  run to a hundred kilobytes and more each, and a ticket has several — inlining them would put a
  megabyte through the channel and, far worse, into the prompt on every turn. The store exists
  so that large things reach a machine without crossing the channel, and the seed already works
  exactly this way.

  What the agent gets is therefore a folder it can read when it wants to, which is what an agent
  with file tools wants, rather than a prompt it has to pay for whether it reads it or not.
  """
  @spec history(Tickets.Ticket.t() | nil, String.t()) :: [map()]
  def history(nil, _holder_id), do: []

  # `holder_id` is the conversation being assigned: the job each transcript's token is handed to
  # and ends with, not the job whose transcript it reads (`Forge.Storage.Token`).
  def history(%Tickets.Ticket{} = ticket, holder_id) when is_binary(holder_id) do
    ticket.id
    |> Jobs.for_ticket()
    |> Enum.map(&entry(&1, ticket, holder_id))
  end

  defp entry(job, _ticket, holder_id) do
    %{
      "dir" => Path.join(job.state, to_string(job.attempt)),
      "metadata" => metadata(job),
      "transcript" => transcript_ref(job, holder_id)
    }
  end

  # Markdown rather than JSON: it is read by an agent and by a person looking at the job
  # directory, and neither wants to parse it.
  defp metadata(job) do
    """
    # #{job.state}, attempt #{job.attempt}

    - Job: `#{job.id}`
    - Status: #{job.status}
    - Outcome: #{outcome_line(job)}
    - Turns: #{job.turns}
    - Usage: #{ForgeCore.Usage.format(job.usage)} weighted tokens
    - Started: #{job.started_at || "—"}
    - Finished: #{job.finished_at || "—"}

    ## What it wrote

    #{written(job)}
    #{refused(job)}#{last_words(job)}
    ## Its transcript

    #{transcript_line(job)}
    """
  end

  defp outcome_line(%Job{outcome: nil}), do: "none yet"

  defp outcome_line(%Job{outcome: outcome, declared_outcome: nil}), do: to_string(outcome)

  defp outcome_line(%Job{outcome: outcome, declared_outcome: declared}),
    do: "#{declared} (the engine read it as #{outcome})"

  defp written(job) do
    case Forge.Artifacts.written_by(job.id) do
      [] ->
        "- nothing"

      versions ->
        Enum.map_join(versions, "\n", fn {a, v} -> "- `#{a.name}` version #{v.version}" end)
    end
  end

  # A refused document is not kept, and `job.md` is where a reader reconstructing the job looks
  # first: a job that ended `error` with nothing written says why here, or nowhere they will read.
  defp refused(job) do
    case Jobs.refusals(job) do
      refusals when map_size(refusals) == 0 ->
        ""

      refusals ->
        lines =
          refusals
          |> Enum.sort()
          |> Enum.map_join("\n", fn {name, why} ->
            "- `#{name}`, not kept:\n" <> indent(why)
          end)

        "\n## What was refused\n\n" <> lines <> "\n"
    end
  end

  defp last_words(job) do
    case Jobs.last_words(job) do
      nil -> ""
      text -> "\n## What it said last\n\n" <> quote_lines(String.slice(text, 0, 4000)) <> "\n"
    end
  end

  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))
  defp quote_lines(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("> " <> &1))

  defp transcript_line(job) do
    case transcript_key(job) do
      nil -> "Not kept."
      _key -> "`transcript.jsonl`, beside this file. One JSON object per line."
    end
  end

  # The store key and a token to read it. A job that never uploaded one — it failed before it
  # could, or the upload did — has none, and the folder says so rather than pretending.
  #
  # The worker fetches it only once the conversation's worktree is prepared, so the token has
  # to outlive the preparation as well as its own fifteen minutes (`docs/design/storage.md`
  # § Serving).
  defp transcript_ref(job, holder_id) do
    case transcript_key(job) do
      nil ->
        nil

      key ->
        token =
          Forge.Storage.Token.sign(:get, key,
            job: holder_id,
            outlasting_ms: Jobs.preparation_margin_ms()
          )

        %{"key" => key, "token" => token}
    end
  end

  defp transcript_key(job) do
    with %{blob_uri: uri} when is_binary(uri) <- newest_transcript(job),
         {:ok, key} <- Forge.Storage.key_from_uri(uri) do
      key
    else
      _none -> nil
    end
  end

  defp newest_transcript(job) do
    job.id
    |> Forge.Artifacts.written_by()
    |> Enum.filter(fn {artifact, _v} -> String.starts_with?(artifact.name, "transcript-") end)
    |> List.last()
    |> case do
      {_artifact, version} -> version
      nil -> nil
    end
  end

  @doc "Where a conversation is: its project, and its ticket when it has one."
  @spec context(Job.t()) :: %{project: Projects.Project.t(), ticket: Tickets.Ticket.t() | nil}
  def context(%Job{} = chat) do
    %{
      project: Projects.get!(chat.project_id),
      ticket: chat.ticket_id && Tickets.get!(chat.ticket_id)
    }
  end

  # -- merging into the ticket ---------------------------------------------------------------

  @doc """
  Why `chat`'s branch may not be merged into its ticket's branch right now, as `{code, words}`, or nil
  when it may (`docs/design/own-workflow.md` § A chat merges into the ticket). **One function for the
  page and for the act**, so the button and the refusal cannot disagree. Nothing moves in any of these:

    * `:switch_off` — the ticket's switch is off (the merge into the ticket exists only while it is on);
    * `:closed` — the ticket is done or cancelled;
    * `:queued` — it is in the merge queue;
    * `:merging` / `:updating` — it rests in a state that merges or brings the branch up to date;
    * `:approval_pending` — an approval waits for a person;
    * `:job_live` — a job or command of the ticket is running;
    * `:step_live` — another conversation, a chat step's, is open (**this chat's own never counts
      against itself**).

  A conversation about no ticket has none to merge into (`:no_ticket`).
  """
  @spec ticket_merge_refusal(Job.t(), Tickets.Ticket.t() | nil) :: {atom(), String.t()} | nil
  def ticket_merge_refusal(%Job{kind: :chat, ticket_id: nil}, _ticket),
    do: {:no_ticket, "this conversation is about no ticket"}

  def ticket_merge_refusal(%Job{kind: :chat} = chat, %Tickets.Ticket{} = ticket) do
    ticket_refusal(ticket) || running_refusal(chat, ticket)
  end

  # What the ticket's own standing says: its switch, its status, the queue, the state it rests in.
  defp ticket_refusal(%Tickets.Ticket{} = ticket) do
    workflow = Tickets.parsed_workflow(ticket)

    cond do
      not ticket.workflow_edits ->
        {:switch_off, "the ticket's workflow may not be changed: its switch is off"}

      ticket.status in [:done, :cancelled] ->
        {:closed, "the ticket is #{ticket.status}"}

      Forge.MergeQueue.queued?(ticket) ->
        {:queued, "the ticket is in the merge queue"}

      is_map(ticket.pending_transition) ->
        {:approval_pending, "an approval waits for a person"}

      true ->
        state_refusal(workflow, ticket)
    end
  end

  # The state it rests in: one that merges, or one that brings the branch up to date.
  defp state_refusal({:ok, _} = workflow, ticket) do
    cond do
      merging?(workflow, ticket) -> {:merging, "the ticket is merging"}
      updating?(workflow, ticket) -> {:updating, "the ticket is bringing its branch up to date"}
      true -> nil
    end
  end

  defp state_refusal(_unreadable, _ticket), do: nil

  # What is running on the ticket: a job or command, or another step's conversation.
  defp running_refusal(chat, ticket) do
    cond do
      run_live?(ticket.id) ->
        {:job_live, "a job of the ticket is running"}

      Enum.any?(Jobs.live_step_chats(ticket.id), &(&1.id != chat.id)) ->
        {:step_live, "another conversation, a step of the ticket, is open"}

      true ->
        nil
    end
  end

  defp merging?({:ok, workflow}, ticket),
    do: ForgeCore.Workflow.merges_on_enter?(workflow, ticket.state)

  defp updating?({:ok, workflow}, ticket),
    do: ForgeCore.Workflow.updates_on_enter?(workflow, ticket.state)

  # A job or a command of the ticket handed to a machine, or waiting for one: the work a push to the
  # ticket's branch could race.
  defp run_live?(ticket_id) do
    Repo.exists?(
      from j in Job,
        where:
          j.ticket_id == ^ticket_id and j.kind in [:workflow, :command] and
            j.status in [:pending, :running, :waiting, :parked]
    )
  end

  @doc """
  Merges the whole of `chat`'s branch into its ticket's branch, pressed by `user`: fast-forward, a
  merge commit `Merge chat/<id> into ticket/<n>`, or nothing when it is already in
  (`docs/design/own-workflow.md` § A chat merges into the ticket). Refused, with nothing moved, as
  `ticket_merge_refusal/2` says, and `{:error, {:conflict, paths}}` when the two conflict — the chat
  brings the ticket's branch in and tries again.

  It is recorded as a new `changeset` version authored by `user`, as a hand-back is, with
  `chat.merged_into_ticket`, and **the workflow at the new head is applied at once**, or the ticket
  stuck on it when it cannot be (`Forge.Engine.put_own_merge/4`). The conversation is not ended and its
  branch is kept: it may merge into the ticket again. Held under the ticket's update lock, so it
  never interleaves with an update step.

  `{:ok, %{kind: :current | :forwarded | :merged, to: sha}}`.
  """
  @spec merge_into_ticket(Job.t(), User.t()) :: {:ok, map()} | {:error, term()}
  def merge_into_ticket(%Job{kind: :chat, ticket_id: ticket_id} = chat, %User{} = user)
      when is_binary(ticket_id) do
    :global.trans(
      {{:forge_update, ticket_id}, self()},
      fn -> merge_into_ticket_locked(chat, user) end,
      [node()]
    )
  end

  def merge_into_ticket(%Job{kind: :chat}, %User{}), do: {:error, {:refused, :no_ticket}}

  defp merge_into_ticket_locked(%Job{} = chat, %User{} = user) do
    ticket = Tickets.get!(chat.ticket_id)
    repo = ticket |> Tickets.project_of() |> Projects.repo_path()

    with nil <- ticket_merge_refusal(chat, ticket) |> refused_as_error(),
         {:ok, source} <- Git.resolve(repo, "refs/heads/" <> Jobs.chat_branch(chat)),
         message = "Merge chat/#{chat.id} into #{ticket.branch}\n",
         {:ok, brought} <- bring_in(ticket, source, message, user) do
      own = Forge.Engine.own_change(ticket, brought.to)
      record_merge_into_ticket(ticket, chat, user, Map.put(brought, :source, source), own)
    end
  end

  defp refused_as_error(nil), do: nil
  defp refused_as_error({code, words}), do: {:error, {:refused, code, words}}

  defp bring_in(ticket, source, message, user) do
    case Forge.Update.bring_in(ticket, source, message, user) do
      {:conflict, paths} -> {:error, {:conflict, paths}}
      other -> other
    end
  end

  defp record_merge_into_ticket(ticket, chat, user, brought, own) do
    repo = ticket |> Tickets.project_of() |> Projects.repo_path()
    actor = {:user, user.id}

    Multi.new()
    |> Multi.run(:locked, fn repo_, _changes ->
      {:ok, repo_.one!(from t in Tickets.Ticket, where: t.id == ^ticket.id, lock: "FOR UPDATE")}
    end)
    |> Forge.Artifacts.put_changeset(:changeset, ticket.id, actor, brought.to)
    |> Jobs.put_base(ticket, repo, brought.to)
    |> Events.log(:merged_event, "chat.merged_into_ticket", actor, fn changes ->
      %{
        ticket_id: ticket.id,
        job_id: chat.id,
        payload: %{
          "from" => brought.from,
          "to" => brought.to,
          "chat_head" => brought.source,
          "kind" => Atom.to_string(brought.kind),
          "version_id" => changes[{:changeset, :version}].id
        }
      }
    end)
    |> Multi.merge(fn %{locked: locked} = changes ->
      moved = Forge.Engine.base_moved(locked, changes[:base])
      Forge.Engine.put_own_merge(Multi.new(), moved, own, actor)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        Events.notify(ticket.id)

        {:ok,
         Map.merge(brought, %{ticket: changes[:ticket] || changes[:repin] || changes.locked})}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end
end
