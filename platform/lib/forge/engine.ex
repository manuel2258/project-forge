defmodule Forge.Engine do
  @moduledoc """
  Applies `ForgeCore.Engine` decisions to tickets: transitions, approvals and stuck states,
  each with its event, and the next job when the target is a job state.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi

  alias Forge.{
    Actor,
    Artifacts,
    Events,
    Jobs,
    Merge,
    MergeQueue,
    OwnWorkflow,
    ReleaseRecords,
    Repo,
    Tickets
  }

  alias Forge.Events.Event
  alias Forge.Jobs.{Extension, Extensions, Job, Start}
  alias Forge.MergeQueue.Entry
  alias Forge.Spend
  alias Forge.Tickets.{CapRaise, Restart, Takeover, Ticket}
  require Forge.Tickets.Ticket
  alias ForgeCore.Engine, as: Core
  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.{State, Transition}

  @taken_out_reason "taken out of the merge queue: choose how it goes on"

  @doc """
  Runs `put_job_end/5` in its own transaction: what follows a finished job, after the workflow change
  it left on the ticket's branch is applied when the ticket's switch is on
  (`docs/design/own-workflow.md` § When a change is read).
  """
  @spec after_job(Ticket.t(), Job.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def after_job(%Ticket{} = ticket, %Job{} = job, outcome) do
    Multi.new()
    |> put_job_end(ticket, job, outcome, own_change(ticket))
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        moved = moved(changes, ticket)
        {:ok, entered(ticket, moved)}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  # The ticket as the transaction left it: moved by the edge, else by the re-pin alone, else as it was.
  defp moved(changes, %Ticket{} = ticket),
    do: Map.get(changes, :ticket) || Map.get(changes, :repin) || ticket

  # What the ticket's own branch changed in its workflow, read before the transaction that applies it
  # (`Forge.OwnWorkflow` reads git and never holds a lock): nil when the switch is off, which is
  # every ticket that never had it on. `at` is the head to read, nil for the branch's own.
  @doc false
  @spec own_change(Ticket.t(), String.t() | nil) :: nil | OwnWorkflow.result()
  def own_change(ticket, at \\ nil)

  def own_change(%Ticket{workflow_edits: true} = ticket, at) do
    case OwnWorkflow.prepare(ticket, at: at) do
      :none -> nil
      result -> result
    end
  end

  def own_change(%Ticket{}, _at), do: nil

  @doc """
  Adds what follows a finished job to `multi`, **after** the change it left in its ticket's workflow
  is applied, so the edge out of its state is chosen on the workflow the ticket then has
  (`docs/design/own-workflow.md` § When a change is read): `own` is `own_change/2`'s answer, read
  before the transaction. Under the ticket's lock the switch and the pin are read again, and a change
  prepared against anything else is not applied; a job whose ticket moved on applies nothing, as it
  decides nothing. A change that cannot be applied sticks the ticket in the job's state, on its last
  good workflow, with the job and its outcome kept for when a change does apply. With no change
  (`own` nil) the edge is chosen all the same on the row read under the lock, never on `ticket`, which
  may have been read before a branch pin was written.
  """
  @spec put_job_end(Multi.t(), Ticket.t(), Job.t(), String.t(), nil | OwnWorkflow.result()) ::
          Multi.t()
  def put_job_end(multi, %Ticket{id: id}, %Job{} = job, outcome, own) do
    key = {:own, id}

    multi
    |> Multi.run(key, fn repo, _changes -> {:ok, lock_ticket(repo, id)} end)
    |> Multi.merge(fn changes -> put_own(Map.fetch!(changes, key), job, outcome, own) end)
  end

  defp lock_ticket(repo, ticket_id),
    do: repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE"))

  # The edge is chosen on the row read under the lock, never on the one read before it: a chat's
  # merge into the ticket or a person's Re-pin may have written a branch pin between the two, and the
  # workflow of the row before it has no merge guard (`docs/design/own-workflow.md` § The merge guard).
  defp put_own(%Ticket{} = locked, %Job{} = job, outcome, own) do
    if own_current?(locked, own) and locked.state == job.state and locked.status == :active,
      do: put_own_step(own, locked, job, outcome),
      else: put_after_job(Multi.new(), locked, job, outcome)
  end

  defp put_own_step({:apply, prepared}, locked, job, outcome) do
    Multi.new()
    |> put_repin(locked, prepared, :system, job.id)
    |> Multi.merge(fn %{repin: repinned} ->
      put_after_job(Multi.new(), repinned, job, outcome)
    end)
  end

  defp put_own_step({:refuse, refusal}, locked, job, outcome) do
    facts = OwnWorkflow.stop_facts(refusal, locked, %{"job_id" => job.id, "outcome" => outcome})
    put_stuck(Multi.new(), locked, OwnWorkflow.reason(refusal), {:workflow_refused, facts})
  end

  # A change was prepared against a pin with the switch on; it is applied only if both still hold
  # under the lock.
  defp own_current?(
         %Ticket{workflow_edits: true, workflow_commit: pinned},
         {_kind, %{against: pinned}}
       ),
       do: true

  defp own_current?(%Ticket{}, _own), do: false

  # A transition the engine took by itself may land in a state with an entry action, exactly as
  # one a person approved may.
  defp entered(%Ticket{state: before}, %Ticket{state: before} = ticket), do: ticket

  defp entered(_before, %Ticket{} = ticket),
    do: enter(ticket, Tickets.workflow(ticket), ticket.state, nil)

  @doc """
  Sticks a ticket with a reason, in its own transaction.

  `cause` is `:placement` when the scheduler could not place the ticket's job — nothing to make a
  machine from, nothing to fund it with — and nil otherwise. It is recorded on the event so that
  `resume_placement/2` can find the tickets that an arrival — an assignment, a template enabled or
  edited, a machine offering more — may have unblocked.
  """
  @spec stick(
          Ticket.t(),
          String.t(),
          :placement | {:branch_moved | :workflow_refused, map()} | nil
        ) ::
          {:ok, Ticket.t()} | {:error, term()}
  def stick(%Ticket{} = ticket, reason, cause \\ nil) do
    # Locked and re-read: the scheduler decides to stick from a ticket it read earlier, and one
    # cancelled since must stay cancelled rather than come back as stuck. Only cancelled is
    # refused — a merge that fails sticks a ticket that entered its terminal state
    # (`stick_after_merge/2`), which is how it gets a way forward.
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_uncancelled(repo, ticket.id) end)
    |> Multi.merge(fn %{open: open} -> put_stuck(Multi.new(), open, reason, cause) end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: ticket}} ->
        Events.notify(ticket.id)
        {:ok, ticket}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  @doc """
  Adds what follows a finished job to `multi`: a transition, a pending approval, or stuck.
  A job whose ticket has moved on since it started (a person took a transition meanwhile)
  is recorded as orphaned and decides nothing.
  """
  @spec put_after_job(Multi.t(), Ticket.t(), Job.t(), String.t()) :: Multi.t()
  def put_after_job(
        multi,
        %Ticket{state: state, status: :active} = ticket,
        %Job{state: state} = job,
        outcome
      ) do
    workflow = Tickets.workflow(ticket)

    # The ticket row is read locked, inside the transaction, to learn whether it is on hold: the
    # struct in hand was read before, and a hold committed since is what decides whether the engine
    # may take this edge now (`docs/design/workflow-grammar-v1.md` § Holding a ticket).
    multi
    |> Multi.run(held_key(ticket), fn repo, _changes -> {:ok, locked_held?(repo, ticket.id)} end)
    |> Multi.merge(fn changes ->
      decide_after_job(workflow, ticket, job, outcome, Map.fetch!(changes, held_key(ticket)))
    end)
  end

  def put_after_job(multi, %Ticket{} = ticket, %Job{} = job, outcome) do
    Events.log(multi, :orphan_event, "job.orphaned", :system, %{
      ticket_id: ticket.id,
      job_id: job.id,
      payload: %{"job_state" => job.state, "ticket_state" => ticket.state, "outcome" => outcome}
    })
  end

  defp decide_after_job(workflow, ticket, job, outcome, held) do
    multi = Multi.new()

    if Forge.Spend.ticket_remaining(ticket, workflow) > 0 do
      rounds = rounds(ticket.id)

      case Core.step(workflow, job.state, outcome, rounds) do
        {:transition, transition} when held ->
          put_held_transition(multi, ticket, job, transition, outcome)

        {:transition, transition} ->
          put_engine_transition(multi, ticket, workflow, transition, outcome)

        {:approval, transition} ->
          # Recorded as a person's act on the edge reads it (`Workflow.approving/2`), as every other
          # path that records a pending decision does: `decide/5` checks the versions the row sent
          # against that list, and an edge out of a rebase declaring its own `approve` would
          # otherwise be refused as stale on every press for the `changeset` the row also sends.
          put_pending_approval(multi, ticket, Workflow.approving(workflow, transition), outcome)

        {:stuck, reason} ->
          put_stuck(multi, ticket, stuck_reason(reason, rounds))

        {:error, reason} ->
          put_stuck(multi, ticket, inspect(reason))
      end
    else
      put_stuck(multi, ticket, "ticket usage cap reached")
    end
  end

  defp held_key(%Ticket{id: id}), do: {:held, id}

  # The hold, read from the row under `FOR UPDATE`. Every writer that decides something for a
  # ticket on the engine's own authority asks it this way, so a hold and a decision serialise: the
  # one that comes second sees the other.
  defp locked_held?(repo, ticket_id) do
    repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE", select: t.held_at)) !=
      nil
  end

  # A transition the engine would take, kept for the release instead (`docs/design/workflow-grammar-v1.md`
  # § Holding a ticket). What is kept is the outcome *string* the engine routed on — an agent's
  # declared outcome or a command batch's mapped one — and the job it came from, which together are
  # what `put_after_job/4` takes at release, so the edge is chosen then exactly as it is now.
  defp put_held_transition(multi, ticket, %Job{} = job, %Transition{} = transition, outcome) do
    held = %{
      "job_id" => job.id,
      "state" => job.state,
      "outcome" => outcome,
      "from" => transition.from,
      "to" => transition.to
    }

    multi
    |> Multi.update(:ticket, Ticket.hold_changeset(ticket, %{held_transition: held}))
    |> Events.log(:held_transition_event, "transition.held", :system, %{
      ticket_id: ticket.id,
      job_id: job.id,
      payload: %{
        "from" => transition.from,
        "to" => transition.to,
        "outcome" => outcome,
        "job_id" => job.id
      }
    })
  end

  @doc """
  Adds taking `transition` to `multi`: ticket state, event, next job or done.

  Options:

    * `:comment` - what a person wrote as they took it, if anything. It is recorded on the event
      and handed to the job the transition creates, which is how a tester's note on sending a
      build back reaches the job that has to act on it (`docs/design/job-prompt.md` § How the job
      arrived).
    * `:source` - for a transition into the merging state, the changeset version it is taken for,
      as `Forge.Merge.changeset/1` read it when it was checked. Read now when not given. Either
      way the event names it, and the merge after the transition merges it and no later version
      (`docs/design/workflow-grammar-v1.md` § Merging). The `commit-message` version is read here
      in both cases — nothing checks it beforehand, so there is no earlier read to carry — and
      named on the same event, so what the commit says is what that version said.
    * `:commit_message_version` - the `commit-message` version to name instead of the latest, which
      is what the merge queue passes: the one that was current when the ticket was approved.
  """
  @spec put_transition(
          Multi.t(),
          Ticket.t(),
          Workflow.t(),
          Transition.t(),
          String.t() | nil,
          Events.actor(),
          keyword()
        ) :: Multi.t()
  def put_transition(
        multi,
        %Ticket{} = ticket,
        %Workflow{} = workflow,
        %Transition{} = transition,
        outcome,
        actor,
        opts \\ []
      ) do
    comment = blank_to_nil(Keyword.get(opts, :comment))

    # The outcome a job ended with, or nil when a person chose the transition with no job's outcome
    # behind it — out of a human state, or to unstick a ticket. The event has always recorded the
    # transition's own `when` in that case; the job is told only what actually happened.
    #
    # What the job is told a person wrote: this transition's own comment, then the note a rejection
    # since the last job was made with (`docs/design/ui.md` § The way forward). The event
    # records only the former; the rejection's note is on its own event.
    entered = %{
      "from" => transition.from,
      "outcome" => outcome,
      "by" => if(actor == :system, do: "engine", else: "person"),
      "comment" => with_rejection_note(comment, ticket)
    }

    payload =
      %{
        "from" => transition.from,
        "to" => transition.to,
        "outcome" => outcome || Transition.outcome(transition)
      }
      |> put_start_word(opts[:start])

    request = start_request(workflow, transition.to, transition, opts[:start], actor)

    multi
    |> put_start_check(ticket, workflow, transition.to, opts[:start], :move)
    |> put_move(
      ticket,
      workflow,
      transition.to,
      payload,
      actor,
      entered,
      opts |> Keyword.put(:comment, comment) |> Keyword.put(:request, request)
    )
  end

  # What a person chose for how the attempt this move makes begins (`Forge.Jobs.Start`), on the
  # act's event when they named one: the record that it was theirs and not the workflow's.
  defp put_start_word(payload, nil), do: payload
  defp put_start_word(payload, choice), do: Map.put(payload, "start", Atom.to_string(choice))

  # The request the entry of `to` is made with: what the workflow declares for it (the
  # transition's `start`, the state's `on_return`, `defaults`'), unless a person chose
  # (`Forge.Jobs.Start.person_request/3`).
  defp start_request(workflow, to, transition, choice, actor),
    do: Start.person_request(choice, Start.resolve(workflow, to, transition), actor)

  # A person's choice is asked of the same rule the form was drawn from (`Forge.Jobs.Start.check/5`),
  # inside the transaction and on the rows it has locked, and is refused for a state that runs no
  # agent: there is nothing there to start.
  defp put_start_check(multi, _ticket, _workflow, _to, nil, _act), do: multi

  defp put_start_check(multi, %Ticket{id: id}, workflow, to, choice, act) do
    Multi.run(multi, :start_check, fn repo, _changes ->
      checked_start(repo, id, workflow, to, choice, act)
    end)
  end

  defp checked_start(repo, ticket_id, workflow, state, choice, act) do
    if Start.agent_state?(workflow, state) do
      with :ok <- Start.check(repo, ticket_id, state, choice, act), do: {:ok, choice}
    else
      {:error, {:start, :not_an_agent_state, []}}
    end
  end

  # **A person's move is checked against the whole road it starts, not only its first state**
  # (`docs/design/workflow-grammar-v1.md` § Jumping, *Required inputs*). A required input is certain
  # to exist for a ticket the engine walks from `initial` (`Workflow.required_input?/3`); a move a
  # person makes enters part-way, and a command state such as `checking` reads nothing itself, so
  # the ticket was accepted, ran its command, and stuck on the next state's missing input.
  # `Workflow.road_needs/2` is the walk, up to where a person next decides; the versions are read
  # in the move's transaction, as the creation reads them. Most moves hold the ticket's row lock by
  # then; `decide/5`'s, a conflict's and `send_down`'s do not, which is harmless: versions are only
  # ever added, so the worst a read can be is one write behind. The engine's own moves
  # are within the guarantee once this door holds, and guarding them would only stick a ticket
  # earlier. The refusal names every document and who needs it, so one round of writing is enough.
  defp put_road(multi, _ticket, _workflow, _to, :system), do: multi

  defp put_road(multi, ticket, workflow, to, _person) do
    Multi.run(multi, :road, fn _repo, _changes ->
      case Jobs.missing_needs(ticket, workflow, to) do
        [] -> {:ok, nil}
        needs -> {:error, {:missing_input, needs}}
      end
    end)
  end

  # What every move of a ticket writes, whatever took it: a declared transition (`put_transition/7`)
  # or a jump (`put_jump/5`). The progress, the `transition.taken` event, the changeset and
  # commit-message a merging target names, and what entering the target makes — so everything that
  # reads "how did the ticket get here" reads the one shape. `payload` is the event's own keys.
  defp put_move(multi, ticket, workflow, to, payload, actor, entered, opts) do
    comment = Keyword.fetch!(opts, :comment)
    target = Workflow.state(workflow, to)
    terminal = Workflow.terminal?(workflow, to)

    multi
    |> put_road(ticket, workflow, to, actor)
    |> Tickets.put_progress(:ticket, ticket, %{
      state: to,
      status: if(terminal, do: :done, else: :active),
      pending_transition: nil,
      # A move out of the state, by whoever, is the transition a held ticket was waiting to make
      # (`put_after_job/4` takes it only after clearing it at release), or replaces it: a person's
      # own move is not taken twice (`docs/design/workflow-grammar-v1.md` § Holding a ticket).
      held_transition: nil,
      usage: ticket.usage
    })
    |> Events.log(:transition_event, "transition.taken", actor, %{
      ticket_id: ticket.id,
      payload:
        payload
        |> put_comment(comment)
        |> put_source(ticket, workflow, to, opts)
    })
    |> put_follow_up(ticket, workflow, to, target, terminal, entered, opts[:request])
  end

  # Nil is a transition nothing checked, which reads the latest version as it is taken.
  defp or_latest({:ok, %{} = source}, _ticket), do: {:ok, source}
  defp or_latest(_unchecked, ticket), do: Merge.changeset(ticket)

  # The queue names the version that was current when the ticket was approved, which is not the
  # latest by the time its turn comes; every other caller reads the latest as it takes the edge.
  defp commit_message_version(ticket, opts) do
    case Keyword.fetch(opts, :commit_message_version) do
      {:ok, version} -> version
      :error -> Merge.commit_message_version(ticket)
    end
  end

  defp put_comment(payload, nil), do: payload
  defp put_comment(payload, comment), do: Map.put(payload, "comment", comment)

  # The commit a transition into the merging state is taken for and the message it will carry,
  # named on its event: what the merge after it merges and what it says (`merge_now/3`), so
  # neither a changeset nor a `commit-message` written later is what it uses.
  defp put_source(payload, ticket, workflow, to, opts) do
    if Workflow.merges_on_enter?(workflow, to) do
      case opts |> Keyword.fetch(:source) |> or_latest(ticket) do
        {:ok, %{sha: sha, version: version}} ->
          payload
          |> Map.merge(%{"changeset" => sha, "changeset_version" => version})
          |> put_commit_message(commit_message_version(ticket, opts))

        {:error, _none} ->
          payload
      end
    else
      payload
    end
  end

  # No key where the ticket has no `commit-message` yet, the way a missing changeset leaves none:
  # `named/1` reads it as nil and `Merge.perform/4` refuses it, unless the pin could never have
  # had one (`Merge.legacy_message?/1`).
  defp put_commit_message(payload, nil), do: payload

  defp put_commit_message(payload, version),
    do: Map.put(payload, "commit_message_version", version)

  defp blank_to_nil(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_none), do: nil

  # Events that make a workflow job a note is handed to: an agent's, a chat step's conversation. A
  # rejection's note is for the first of them after it, and no later one. A command state's
  # commands are made with no arrival to hand it in, so they pass it on to the agent after them
  # rather than use it up; a conversation a person opens about the ticket logs `chat.opened` too,
  # but with no `step`, and is never handed it either (`job-prompt.md` § How the job arrived).
  @job_made ["job.created"]

  @doc """
  The note the ticket's latest rejection was made with, when no workflow job it would be handed to
  has been made on the ticket since it; nil otherwise. It is handed to the next such job in
  `entered.comment`, the way a person's comment on a transition is (`docs/design/ui.md` § The
  way forward, `job-prompt.md` § How the job arrived): a reject needs a note so that the work
  done next knows why.
  """
  @spec rejection_note(Ticket.t()) :: String.t() | nil
  def rejection_note(%Ticket{id: id}) do
    made =
      from(e in Event,
        where: e.ticket_id == ^id,
        where:
          e.type in @job_made or
            (e.type == "chat.opened" and not is_nil(e.payload["step"])),
        select: max(e.seq)
      )
      |> Repo.one() || 0

    from(e in Event,
      where: e.ticket_id == ^id and e.type == "approval.rejected" and e.seq > ^made,
      order_by: [desc: e.seq],
      limit: 1,
      select: e.payload["comment"]
    )
    |> Repo.one()
    |> blank_to_nil()
  end

  defp with_rejection_note(comment, ticket) do
    case rejection_note(ticket) do
      nil -> comment
      note -> join_note(note, comment)
    end
  end

  defp put_follow_up(multi, ticket, _workflow, to, _target, true, _entered, _request) do
    Events.log(multi, :done_event, "ticket.done", :system, %{
      ticket_id: ticket.id,
      payload: %{"state" => to}
    })
  end

  defp put_follow_up(multi, _ticket, workflow, to, _target, false, entered, request) do
    Multi.merge(multi, fn %{ticket: ticket} ->
      put_entry(Multi.new(), ticket, workflow, to, entered, true, start: request)
    end)
  end

  @doc """
  Adds what entering `state_name` makes to `multi`, **or records that it waits**: a chat step's
  conversation, an agent's job, a command state's commands — nothing for a human state or a final
  one.

  While the ticket is on hold nothing is made; the entry is written to the ticket's `held_entry`
  instead, and `release/2` makes it through this same function, so the two cannot drift
  (`docs/design/workflow-grammar-v1.md` § Holding a ticket). The hold is read from the row under
  `FOR UPDATE` here, inside the transaction that wrote the move, which is what makes a hold
  committed a moment before this a hold this respects.

  `entered` is how the ticket came in (`Forge.Jobs.put_create/7`), and `came_back` says a transition
  created it rather than a person asking for the state again: it decides whether what its commands
  said is added to the arrival (`put_batch/2`), and nothing else. **How the attempt begins is the
  `start:` option** — a request (`Forge.Jobs.Start`), kept in the held entry beside the rest and
  decided again when the hold is released, so a ticket released after the previous attempt's
  session went is not refused a carry nobody is there to refuse.

  `restart_id` (an option) is the person's *Run again* that asked for it: it reaches every job made,
  now or at release from hold (`jobs.restart_id`).
  """
  @spec put_entry(
          Multi.t(),
          Ticket.t(),
          Workflow.t(),
          String.t(),
          map() | nil,
          boolean(),
          keyword()
        ) :: Multi.t()
  def put_entry(
        multi,
        %Ticket{} = ticket,
        %Workflow{} = workflow,
        state_name,
        entered,
        came_back,
        opts \\ []
      ) do
    state = Workflow.state(workflow, state_name)

    cond do
      not makes_work?(state) ->
        multi

      locked_held?(Repo, ticket.id) ->
        entry = %{
          "state" => state_name,
          "entered" => entered,
          "came_back" => came_back,
          "restart_id" => opts[:restart_id],
          "start" => opts[:start] && Start.to_json(opts[:start])
        }

        Multi.update(
          multi,
          {:held_entry, state_name},
          Ticket.hold_changeset(ticket, %{held_entry: entry})
        )

      # An update step makes nothing here: it runs after the transaction that entered it
      # (`enter/5`), because its git is not something a transaction can roll back.
      State.updates?(state) ->
        multi

      true ->
        put_entry_now(multi, ticket, workflow, state, state_name, entered, came_back, opts)
    end
  end

  defp makes_work?(%State{chat: true}), do: true
  defp makes_work?(%State{prompt: prompt}) when is_binary(prompt), do: true
  defp makes_work?(%State{invoke: [_ | _]}), do: true

  # An update step makes no job, but entering one while the ticket is held has to be remembered, or
  # release would take no step and the ticket would stay in it with nothing running
  # (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date, Hold).
  defp makes_work?(%State{} = state), do: State.updates?(state)
  defp makes_work?(_final), do: false

  # A chat step's entry opens a conversation instead of a job: no job, no budget, no outcome from
  # the harness (`docs/design/workflow-grammar-v1.md` § Chat steps). Before the clause below
  # because a chat step has a prompt too.
  defp put_entry_now(
         multi,
         ticket,
         workflow,
         %State{chat: true},
         state_name,
         entered,
         _back,
         _opts
       ),
       do: put_step_chat(multi, :next_job, ticket, workflow, state_name, entered)

  defp put_entry_now(
         multi,
         ticket,
         workflow,
         %State{prompt: prompt},
         state_name,
         entered,
         back,
         opts
       )
       when is_binary(prompt) do
    # What its commands said is added to an arrival a transition made; a state run again keeps the
    # arrival the last attempt had, which carries it already (`again/1`).
    entered = if back, do: put_batch(entered, ticket), else: entered

    Jobs.put_create(multi, :next_job, ticket, workflow, state_name, entered,
      start: opts[:start],
      restart_id: opts[:restart_id]
    )
  end

  # A command state's entry runs its commands (`docs/design/commands.md`). How the ticket came in
  # is for an agent to read; a command has no manifest to put it in.
  defp put_entry_now(
         multi,
         ticket,
         workflow,
         %State{invoke: [_ | _]},
         state_name,
         _entered,
         _back,
         opts
       ),
       do:
         Forge.Jobs.Commands.put_for_state(multi, :next_job, ticket, workflow, state_name,
           restart_id: opts[:restart_id]
         )

  # The conversation a ticket entering a chat step gets, and its branch, cut from the ticket's.
  # (`Forge.Tickets.put_admit/5` does the same for a first state with the pieces from `Jobs`,
  # because the ticket's own branch is cut after the first state is entered.)
  defp put_step_chat(multi, key, ticket, workflow, state_name, entered) do
    multi
    |> Jobs.put_create_step(key, ticket, workflow, state_name, entered)
    |> Multi.merge(fn changes ->
      Jobs.put_step_branch(Multi.new(), {key, :branch}, changes[key], ticket)
    end)
  end

  # Out of a command state, the job is handed what its commands said — whoever took the edge, so
  # a person moving a stuck ticket on sends the log with it (`docs/design/job-prompt.md` § How
  # the job arrived). Inside the merge, so a batch decided in this same transaction is seen.
  # Found by the log and not by the workflow: only a command state's entry logs the
  # `commands.started` a batch is found by, and a re-pin can change what a state is after its
  # batch ran — the batch is still what sent the ticket on.
  defp put_batch(%{"from" => from} = entered, ticket) do
    case Forge.Jobs.Commands.decided_batch(ticket.id, from) do
      batch when is_binary(batch) -> Map.put(entered, "batch", batch)
      nil -> entered
    end
  end

  defp put_batch(entered, _ticket), do: entered

  defp put_pending_approval(multi, ticket, %Transition{} = transition, outcome) do
    pending = %{
      "from" => transition.from,
      "to" => transition.to,
      "outcome" => outcome,
      "approve" => transition.approve
    }

    multi
    |> Tickets.put_progress(:ticket, ticket, %{
      state: ticket.state,
      status: :active,
      usage: ticket.usage,
      pending_transition: pending
    })
    |> Events.log(:approval_event, "approval.requested", :system, %{
      ticket_id: ticket.id,
      payload: pending
    })
    # An integrated ticket that now needs a person's approval is no longer in the line; the
    # approval it gets is a new one and takes a new place. No row is a no-op.
    |> MergeQueue.put_leave(ticket.id, "needs_person")
  end

  # `pending_transition: nil` is part of being stuck, not an extra. A stuck ticket is one waiting
  # for a person to choose, and both surfaces that offer the choice hide it while a pending
  # transition is set — the queue shows the approve/reject card instead (`Queue.ticket_items/1`
  # matches on `pending_transition` first) and the ticket page's chooser is behind
  # `!@ticket.pending_transition`. Leaving it set is a ticket that says "waiting for you to
  # choose" and offers nothing to choose from.
  defp put_stuck(multi, ticket, reason, cause \\ nil) do
    multi
    |> Tickets.put_progress(:ticket, ticket, %{
      state: ticket.state,
      status: :stuck,
      usage: ticket.usage,
      pending_transition: nil
    })
    |> Events.log(:stuck_event, "ticket.stuck", :system, %{
      ticket_id: ticket.id,
      payload: stuck_payload(reason, cause)
    })
    # Every way a ticket sticks — rounds, placement, a failed merge — takes it out of the merge
    # queue, so the line never holds a ticket that needs a person (`put_leave/3` is a no-op for
    # one that was not in it).
    |> MergeQueue.put_leave(ticket.id, "stuck")
  end

  @doc """
  Why a stuck ticket is stuck: the reason on its latest `ticket.stuck`, or nil for a ticket that is
  not. What the queue, the push and the ticket page say beside the flag — "stuck" alone sends a
  person to the event log to find out whether a job failed, a `max` ran out or nothing matched.
  """
  @spec why_stuck(Ticket.t()) :: String.t() | nil
  def why_stuck(%Ticket{status: :stuck} = ticket), do: latest_stick(ticket)["reason"]
  def why_stuck(%Ticket{}), do: nil

  # The payload of the ticket's latest `ticket.stuck`: its reason, and its cause when it has one.
  defp latest_stick(%Ticket{id: id}) do
    case Events.latest_for_ticket(id, "ticket.stuck") do
      %Event{payload: payload} -> payload
      nil -> %{}
    end
  end

  defp stuck_payload(reason, nil), do: %{"reason" => reason}

  # A cause may carry facts of its own (`{:branch_moved, %{...}}`): they sit beside it in the payload.
  defp stuck_payload(reason, {cause, %{} = extra}),
    do: Map.merge(extra, %{"reason" => reason, "cause" => to_string(cause)})

  defp stuck_payload(reason, cause), do: %{"reason" => reason, "cause" => to_string(cause)}

  @doc """
  Brings back the tickets of `project_id` that are stuck only because their job could not be
  placed, now that something has arrived that may place it: a template, machine or credential
  assigned; a template enabled, edited in what it could hold, or back in service at the first
  report of a machine of its own; a permanent machine offering the gate something new
  (`docs/design/credentials.md` § How a job picks lists them, and what is left out).

  **Without this a placement stick was a dead end.** The ticket is stuck holding a pending job,
  and `choose/4` refuses a transition while a job for the current state is live, so once the
  missing template, machine or credential was assigned there was nothing a person could do from
  the product to get the job run (`docs/design/credentials.md` § How a job picks).

  Only a ticket whose latest stick was for placement, and that still holds a pending job for its
  state, comes back: a ticket stuck on its allowance, a rejected approval or a missing transition
  was stuck for a reason no arrival answers. If the arrival was not the missing piece, the next
  scheduling pass sticks it again — once, and pushed once, not a loop.

  **A ticket on hold is deliberately not excluded** (`docs/design/workflow-grammar-v1.md` §
  Holding a ticket). Unsticking starts nothing — `Forge.Jobs.pending/2` leaves a held ticket's job
  where it is — and leaving it stuck would make a placement stick a dead end again.
  """
  @spec resume_placement(String.t(), Forge.Events.actor()) :: non_neg_integer()
  def resume_placement(project_id, actor) do
    from(t in Ticket, where: t.project_id == ^project_id and t.status == :stuck)
    |> Repo.all()
    |> Enum.filter(&(stuck_for_placement?(&1) and pending_job?(&1)))
    |> Enum.count(&(unstick(&1, actor) == :ok))
  end

  defp stuck_for_placement?(%Ticket{} = ticket), do: latest_stick(ticket)["cause"] == "placement"

  defp pending_job?(%Ticket{id: id, state: state}) do
    Repo.exists?(
      from(j in Job, where: j.ticket_id == ^id and j.state == ^state and j.status == :pending)
    )
  end

  # **Locked and re-read, and only while it is still stuck**, as `stick/3` locks against a cancel:
  # the candidates were read without a lock, and a ticket cancelled in between was written back
  # `active` from the stale read — no live job, and `ticket.unstuck` after `ticket.cancelled`.
  # Every machine's first report reaches this now, not only a person's assignment. No test pins
  # it: the window is between two statements, and nothing in the suite can open it on demand.
  defp unstick(ticket, actor) do
    Multi.new()
    |> Multi.run(:stuck, fn repo, _changes -> lock_stuck(repo, ticket.id) end)
    |> Multi.merge(fn %{stuck: stuck} ->
      Multi.new()
      |> Tickets.put_progress(:ticket, stuck, %{
        state: stuck.state,
        status: :active,
        usage: stuck.usage,
        pending_transition: nil
      })
      |> Events.log(:event, "ticket.unstuck", actor, %{
        ticket_id: stuck.id,
        payload: %{"reason" => "something arrived that may place its job"}
      })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, _changes} ->
        Events.notify(ticket.id)
        :ok

      {:error, _step, _reason, _changes} ->
        :error
    end
  end

  defp stuck_reason({:no_transition, outcome}, _rounds),
    do: "no transition from #{inspect(outcome)}"

  # Names the loop, not only its target: *reviewing → implementing* and *verifying → implementing*
  # both lead to implementing. The count is the real one, so a loop a person has moved along past
  # its limit reads *6 of 5* (`docs/design/ui.md` § What each kind shows).
  defp stuck_reason(
         {:max_exceeded, %Transition{from: from, to: to, max: max} = transition},
         rounds
       ),
       do:
         "the #{from} → #{to} loop on #{Transition.outcome(transition)} ran out " <>
           "(#{Map.get(rounds, Transition.id(transition), 0)} of #{max})"

  @doc """
  How many times each transition has fired for the ticket, keyed like `Transition.id/1`
  (`{from, to, outcome}`), counted from the event log.

  **The one count `max` is decided on**: `put_after_job/4` and the chat step's acceptance hand it
  to `ForgeCore.Engine.step/4`, and the queue draws the same figures as a loop's rounds, so what a
  person is shown is what the engine would compare to the limit. It counts every firing of an
  edge, a person's included, and a retry takes no transition and so adds none.
  """
  @spec rounds(Ecto.UUID.t()) :: ForgeCore.Engine.counts()
  def rounds(ticket_id) do
    from(e in Event,
      where: e.ticket_id == ^ticket_id and e.type == "transition.taken",
      select: e.payload
    )
    |> Repo.all()
    # A jump is no transition's firing: it counts against no `max`, and a loop drawn from these
    # counts would otherwise show it as an edge nothing declares (`docs/design/workflow-grammar-v1.md`
    # § Jumping).
    |> Enum.reject(& &1["jump"])
    |> Enum.frequencies_by(fn p -> {p["from"], p["to"], p["outcome"]} end)
  end

  # -- human decisions ------------------------------------------------------------------------

  @doc """
  Decides the ticket's pending transition. Approving records an approval on the latest
  version of each listed artifact and takes the transition; rejecting records rejections and
  leaves the ticket where it is, pending, for an edit or a manual transition.

  A rejection needs a note: `{:error, :note_required}`, with nothing written, when `comment` is
  missing or blank. The note is the decision's comment, and the next job made on the ticket reads
  it (`rejection_note/1`).

  **`seen` is `%{document name => version}` as the person was shown it**, when the caller drew
  them: every document the transition approves must still be at exactly that version, or the
  decision is refused with `{:stale, names}` and nothing is written; and the approvals name those
  versions, not whatever is latest when they are written. Nil decides the latest, for a caller
  that showed none (the API, `mix forge.approve`).
  """
  @spec decide(
          Ticket.t(),
          String.t(),
          :approved | :rejected,
          String.t() | nil,
          %{String.t() => pos_integer()} | nil
        ) :: {:ok, Ticket.t()} | {:error, term()}
  def decide(ticket, user_id, decision, comment, seen \\ nil)

  def decide(%Ticket{pending_transition: nil}, _user_id, _decision, _comment, _seen),
    do: {:error, :nothing_pending}

  def decide(%Ticket{pending_transition: pending} = ticket, user_id, decision, comment, seen) do
    workflow = Tickets.workflow(ticket)

    with :ok <- noted(decision, comment),
         {:ok, transition} <-
           Core.choose(workflow, pending["from"], pending["to"], pending["outcome"]),
         # Read as `take/7` reads it, so a rebase's decision is checked against the `changeset`
         # the way forward drew (`Workflow.approving/2`) and not refused as a stale extra name.
         transition = Workflow.approving(workflow, transition),
         {:ok, pinned} <- as_seen(ticket, transition, seen) do
      said = %{comment: comment, pinned: pinned}
      take(ticket, workflow, transition, pending["outcome"], user_id, decision, said)
    end
  end

  # The versions a decision is made on: the latest, when the caller showed none; otherwise exactly
  # the ones it showed, each still the latest, or none at all.
  defp as_seen(_ticket, _transition, nil), do: {:ok, %{}}

  defp as_seen(ticket, %Transition{approve: names}, seen) do
    latest = Map.new(names, &{&1, Artifacts.latest(ticket.id, &1)})

    stale =
      for(name <- names, Map.get(seen, name) != (latest[name] && latest[name].version), do: name) ++
        (Map.keys(seen) -- names)

    case stale do
      [] -> {:ok, for({name, version} <- latest, version != nil, into: %{}, do: {name, version})}
      names -> {:error, {:stale, names |> Enum.uniq() |> Enum.sort()}}
    end
  end

  # **A reject needs a note** (`docs/design/ui.md` § The way forward), and the rule is here, in
  # the operation, so the API, `mix forge.approve`, a chat's request and the page all meet it:
  # nothing is written for a rejection whose comment is missing or only whitespace.
  defp noted(:rejected, comment) do
    if blank_to_nil(comment), do: :ok, else: {:error, :note_required}
  end

  defp noted(:approved, _comment), do: :ok

  @doc """
  The artifacts the ticket's pending transition is waiting to have approved, by name; none when
  nothing is pending.

  `decide/4` approves the latest version of each of these, so this is also the list of documents
  whose latest version must be the one the operator was shown. One definition for every reader —
  the queue, the ticket and review pages, and `Forge.Conversations`, which refuses a chat a new
  version of any of them until the decision is made (`docs/design/conversations.md` § Commits).
  """
  @spec awaiting_approval(Ticket.t()) :: [String.t()]
  def awaiting_approval(%Ticket{pending_transition: %{} = pending}),
    do: List.wrap(pending["approve"])

  def awaiting_approval(%Ticket{}), do: []

  @doc """
  Whether approving what the ticket waits on merges: whether the transition's target is a state
  whose `on_enter` is `merge`.

  **Asked of the workflow, not of what the approval pins.** It was read off the pinned names —
  "does this approval include `changeset`" — which is a workflow author's choice and not this
  fact: a merging state reached by an approval of something else would have drawn no commit
  message and offered Approve anyway, and a non-merging state reached by an approval of the
  changeset would have withheld Approve for want of a message nothing was going to commit. The
  operation guarded is the entry action, so the guard asks the same question the entry action
  does (`CLAUDE.md` § Rules, and `put_source/5` keys on the same `merges_on_enter?/2`).

  False for a ticket waiting on nothing, and for one whose pinned workflow no longer parses —
  there is no merging state to be sure of, and `enter/4` would not merge either.
  """
  @spec approval_merges?(Ticket.t()) :: boolean()
  def approval_merges?(%Ticket{pending_transition: %{}} = ticket) do
    case Tickets.parsed_workflow(ticket) do
      {:ok, workflow} -> merge_decision?(ticket, workflow)
      {:error, _errors} -> false
    end
  end

  def approval_merges?(%Ticket{}), do: false

  @doc """
  Whether the decision in front of the operator merges: the pending approval's target state, or —
  for a ticket resting with nothing pending — any of the transitions out of the state it rests in.

  **The same question as `approval_merges?/1`, for a caller that already holds the workflow**, and
  the one definition of "is this a merge decision" for every surface that asks. Four asked it as
  "does the decision pin `changeset`", which is a workflow author's choice and not this fact: a
  merging transition that approves something else was offered as a one-line summary with no link
  to the diff, so the merge was taken without the operator seeing the change — which is exactly
  what those surfaces exist to prevent.
  """
  @spec merge_decision?(Ticket.t(), Workflow.t()) :: boolean()
  def merge_decision?(%Ticket{pending_transition: %{"to" => to}}, %Workflow{} = workflow),
    do: Workflow.merges_on_enter?(workflow, to)

  def merge_decision?(%Ticket{state: state}, %Workflow{} = workflow) do
    workflow
    |> Workflow.transitions_from(state)
    |> Enum.any?(&Workflow.merges_on_enter?(workflow, &1.to))
  end

  @doc """
  A person takes a declared transition out of the current state: from a human state, or to
  unstick a ticket. Refused while a job for the current state is pending, running or
  waiting, and while a decision on another transition is pending. A transition that requires
  approval records the approvals as part of the choice.
  Options: `:outcome` picks between parallel edges, `:comment` is stored with approvals.
  **A target no offered edge reaches is a jump** (`jumps/2`, `docs/design/workflow-grammar-v1.md`
  § Jumping), and `jump: true | false` is the kind the caller drew: the other kind is refused with
  `{:is_edge, to}` or `{:is_jump, to}`.
  **`approving: false` refuses an edge that approves or merges** (`decision_edge?/2`) with
  `{:error, {:decides_on_ticket, to}}` and writes nothing: the queue passes it, because what such an
  edge decides is on the ticket's page and not on the queue's. Default `true`, so the page, the API
  and a conversation are unchanged.

  **The pending check is here and not on a page.** It was the ticket page's
  `:if={!@ticket.pending_transition}` alone, which was armour while clicking was the only way in
  — and a conversation asks for a transition by writing a file, not by finding a button
  (`docs/design/conversations.md` § Taking a transition). So every caller meets it at the
  operation: the chat, the API and the page. `:pending_approval` is `repinnable/2`'s name for the
  same condition, not a second one.
  """
  @spec choose(Ticket.t(), String.t(), String.t(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def choose(ticket, user_id, to, opts \\ [])

  def choose(%Ticket{status: :cancelled}, _user_id, _to, _opts),
    do: {:error, {:not_active, :cancelled}}

  def choose(%Ticket{pending_transition: %{}}, _user_id, _to, _opts),
    do: {:error, :pending_approval}

  def choose(%Ticket{} = ticket, user_id, to, opts) do
    workflow = Tickets.workflow(ticket)

    with {:ok, start} <- Start.parse(opts[:start], :move),
         {:ok, route} <- chosen(ticket, workflow, to, opts) do
      follow_route(route, ticket, workflow, user_id, to, Keyword.put(opts, :start, start))
    end
  end

  @doc """
  What `choose/4` asks before it writes anything, without writing: `:ok` for a request it would go on
  to take, the refusal it would answer otherwise. For a caller that must do something first which
  would be wrong for a request that is refused anyway (`Forge.Operator.transition/4` unpacks a
  reopened ticket). It does not see what the move itself meets inside its transaction — a conflict
  on reopening, a merge that cannot be made — so a `:ok` is not a promise.
  """
  @spec check_choose(Ticket.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def check_choose(%Ticket{status: :cancelled}, _to, _opts),
    do: {:error, {:not_active, :cancelled}}

  def check_choose(%Ticket{pending_transition: %{}}, _to, _opts), do: {:error, :pending_approval}

  def check_choose(%Ticket{} = ticket, to, opts) do
    workflow = Tickets.workflow(ticket)

    with {:ok, route} <- chosen(ticket, workflow, to, opts) do
      case route do
        {:edge, transition} ->
          approving(workflow, transition, Keyword.get(opts, :approving, true))

        :jump ->
          :ok
      end
    end
  end

  defp chosen(ticket, workflow, to, opts) do
    with :ok <- not_queued(ticket),
         :ok <- not_updating(ticket, workflow),
         :ok <- no_live_job(ticket),
         {:ok, route} <- route(ticket, workflow, to, opts),
         :ok <- kind_asked(route, to, Keyword.get(opts, :jump)) do
      {:ok, route}
    end
  end

  defp follow_route({:edge, transition}, ticket, workflow, user_id, _to, opts) do
    with :ok <- approving(workflow, transition, Keyword.get(opts, :approving, true)) do
      take(ticket, workflow, transition, nil, user_id, :approved, %{
        comment: Keyword.get(opts, :comment),
        pinned: %{},
        start: Keyword.get(opts, :start)
      })
    end
  end

  defp follow_route(:jump, ticket, workflow, user_id, to, opts),
    do: jump(ticket, workflow, user_id, to, opts[:comment], opts[:start])

  # Where the request goes: the edge the ticket is offered to the target, or a jump. A caller that
  # names an outcome asks for that edge only and meets `no_such_transition` where there is none
  # (`docs/design/api-and-ui.md`); every other caller names a target, and what is not an edge is a
  # jump (`ForgeCore.Engine.route/4`).
  defp route(ticket, workflow, to, opts) do
    case Keyword.get(opts, :outcome) do
      nil ->
        case Core.route(workflow, ticket.state, to, offered_edges(ticket, workflow)) do
          {:error, reason} -> {:error, reason}
          routed -> {:ok, routed}
        end

      outcome ->
        with {:ok, transition} <- Core.choose(workflow, ticket.state, to, outcome),
             do: {:ok, {:edge, transition}}
    end
  end

  # **The kind the caller drew.** A page draws an arrow or a row of the fold from the ticket it
  # read, and the ticket may have moved before the press: an arrow that is now a jump, or a jump
  # that is now an edge — which would approve a document the person never saw — is refused rather
  # than taken as the other kind. `jump: nil` lets the route decide (chat, API, the command line).
  defp kind_asked(:jump, to, false), do: {:error, {:is_jump, to}}
  defp kind_asked({:edge, _transition}, to, true), do: {:error, {:is_edge, to}}
  defp kind_asked(_route, _to, _asked), do: :ok

  # -- refusal words ------------------------------------------------------------------------------

  @refused_tags [:unknown_state, :missing_input, :is_jump, :is_edge, :reopen_conflict]
  @refused_merges [:no_changeset, :no_commit_message]

  @doc """
  Whether `refusal/1` has words for `reason`: the guard the operator's three surfaces ask before
  asking it, so the sentence for a jump's refusals is written here and once.
  """
  defguard refused?(reason)
           when (is_tuple(reason) and tuple_size(reason) == 2 and
                   elem(reason, 0) in @refused_tags) or
                  (is_tuple(reason) and tuple_size(reason) == 2 and
                     elem(reason, 0) == :merge_impossible and elem(reason, 1) in @refused_merges)

  @doc """
  The sentence for a refusal a **jump** (`docs/design/workflow-grammar-v1.md` § Jumping) can meet,
  for the ticket page, the API's `detail` and a chat's `chat.transition_refused`; nil for any other
  reason, which each surface words as it always has.

  A name in a reason is what a person or an agent sent, so it is clipped and quoted with
  `inspect/1`, and each surface draws the sentence as text.
  """
  @spec refusal(term()) :: String.t() | nil
  def refusal(:workflow_changed),
    do: "the ticket's workflow changed while you were reading it; read the step again"

  def refusal({:unknown_state, to}), do: "the workflow has no state called #{quoted(to)}"

  def refusal({:missing_input, [_ | _] = needs}) do
    "a later step of the run this starts needs " <>
      Enum.map_join(needs, "; ", fn {name, states} ->
        "#{quoted(name)} (for #{Enum.map_join(states, ", ", &quoted/1)})"
      end) <> ", which has no version yet; a ticket chat can write it first"
  end

  def refusal({:missing_input, name}) when is_binary(name),
    do:
      "#{quoted(name)} has no version yet and the state's job needs it; " <>
        "a ticket chat can write it first"

  def refusal({:is_jump, to}),
    do:
      "the ticket has moved since this was drawn: #{quoted(to)} is a jump now, not a " <>
        "transition; look again before choosing"

  def refusal({:is_edge, to}),
    do:
      "the ticket has moved since this was drawn: a transition now leads to #{quoted(to)}; " <>
        "look again before choosing"

  def refusal({:merge_impossible, :no_changeset}),
    do: "the ticket has no changeset yet, so there is nothing to merge"

  def refusal({:merge_impossible, :no_commit_message}),
    do:
      "the ticket has no commit-message yet, so a merge has nothing to say; run the state that writes it"

  def refusal({:reopen_conflict, paths}),
    do:
      "the branch and what the ticket's earlier merge put on the default branch conflict in " <>
        Enum.map_join(paths, ", ", &quoted/1) <> "; resolve it by hand before reopening"

  def refusal(_other), do: nil

  defp quoted(value) when is_binary(value) do
    text = if String.length(value) > 80, do: String.slice(value, 0, 80) <> "…", else: value
    inspect(text)
  end

  defp quoted(value), do: inspect(value)

  # -- jumping ----------------------------------------------------------------------------------

  @doc """
  The states of the ticket's pinned workflow a request would move it to by a **jump**, in the
  workflow's own order: every state `ForgeCore.Engine.route/4` does not send down an offered edge.
  A jump is a move to a state no declared transition (that the ticket is offered) leads to from
  where it rests (`docs/design/workflow-grammar-v1.md` § Jumping).

  The state it rests in is among them when no edge of its own reaches itself: a ticket stuck or
  done in a terminal state, or in a state whose edges to itself are ambiguous, may be jumped to
  where it is.
  """
  @spec jumps(Ticket.t(), Workflow.t()) :: [String.t()]
  def jumps(%Ticket{} = ticket, %Workflow{} = workflow) do
    offered = offered_edges(ticket, workflow)

    workflow
    |> Workflow.state_names()
    |> Enum.filter(&(Core.route(workflow, ticket.state, &1, offered) == :jump))
  end

  # A jump (`docs/design/workflow-grammar-v1.md` § Jumping): the move to a state no edge reaches.
  # It takes no transition, so it records no approval its edges would, and counts against no `max`;
  # entering the target does what entering it does, and the inputs its run will read are checked in
  # the same transaction (`put_road/5`: the target's and every later job's up to where a person
  # decides), so a missing one rolls the whole move back. A done ticket reopens (`carry/1`).
  defp jump(ticket, workflow, user_id, to, comment, start) do
    plan = %{
      from: ticket.state,
      to: to,
      comment: blank_to_nil(comment),
      user_id: user_id,
      start: start
    }

    with {:ok, carry} <- carry(ticket) do
      plan = Map.put(plan, :carry, carry)

      if Workflow.merges_on_enter?(workflow, to),
        do: jump_merging(ticket, workflow, plan),
        else: jump_now(ticket, workflow, plan)
    end
  end

  # What reopening a ticket that merged carries onto its branch (`Forge.Merge.carry_merged/1`).
  # Only a done ticket reopens: any other ticket's branch is as its last merge left it, which
  # is none.
  defp carry(%Ticket{status: :done} = ticket) do
    case Merge.carry_merged(ticket) do
      {:ok, carry} -> {:ok, carry}
      :nothing -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp carry(%Ticket{}), do: {:ok, nil}

  # **Reopening a done ticket meets what restoring a cancelled one does** (`restore/2`): a milestone
  # closed since leaves the ticket in none, and a release may not be open beside another
  # (`docs/design/ticket-types.md` § Releases). Written first in the transaction, as `restore/2`
  # writes them, for the lock order (the project's row, then the ticket's). A ticket that is not
  # done is not being reopened.
  defp put_reopening(%Ticket{status: :done} = ticket, user_id) do
    Multi.new()
    |> Forge.Milestones.put_restored(ticket, actor(user_id))
    |> Forge.ReleaseTickets.put_restorable(ticket)
  end

  defp put_reopening(%Ticket{}, _user_id), do: Multi.new()

  # The base a reopened ticket's next merge is read against, put before the move where there is a
  # job to create so that job reads the base the jump leaves (the merge queue's entry creates none,
  # and puts it after). Only the database's half: the branch moves last, in `run_jump/3`.
  defp put_carry(multi, ticket, nil), do: {multi, ticket}

  defp put_carry(multi, %Ticket{} = ticket, %{merged: merged}) do
    multi =
      multi
      |> Multi.update(:base, Ticket.base_changeset(ticket, %{base_commit: merged}))
      |> Events.log(:reopen_base_event, "ticket.base_moved", :system, %{
        ticket_id: ticket.id,
        payload: %{"from" => ticket.base_commit, "to" => merged, "reopened" => true}
      })

    # The target's job is created from the ticket as it is *after* this: its changeset is the diff
    # from the base the jump moved.
    {multi, %{ticket | base_commit: merged}}
  end

  # **The branch moves last**, as `release/2`'s does, so that nothing which can refuse runs after it
  # has moved: a branch is not rolled back with the transaction. A compare-and-swap that git
  # refuses when somebody moved the branch since the carry was built, and refuses the jump whole.
  # What can still leave it moved is the commit itself failing, or the node dying after the move:
  # the branch is then at the carry commit with the base where it was, and `Merge.carry_merged/1`
  # answers the next jump with that same carry, which `Git.move_branch/4` finds made and the base
  # follows. "A refused reopening leaves the branch and the base where they were" (`JumpTest`) fails
  # if it moves earlier: a missing input on the road refuses the jump after where it would have been.
  defp put_carry_branch(multi, _ticket, nil), do: multi

  defp put_carry_branch(multi, %Ticket{} = ticket, %{head: head, carry: carry}) do
    repo = ticket |> Tickets.project_of() |> Forge.Projects.repo_path()

    Multi.run(multi, :carry_branch, fn _repo, _changes ->
      case Forge.Git.move_branch(repo, ticket.branch, carry, head) do
        :ok -> {:ok, carry}
        {:error, _reason} -> {:error, :branch_moved}
      end
    end)
  end

  defp run_jump(multi, ticket, %{carry: carry}) do
    multi
    |> put_carry_branch(ticket, carry)
    |> Repo.transaction()
    |> case do
      {:ok, changes} -> {:ok, changes}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  # The move itself. `entered` says it was a jump, from where and by whom, with the comment: what
  # the target's job is told (`docs/design/job-prompt.md` § How the job arrived).
  defp put_jump(multi, ticket, workflow, plan, actor, opts \\ []) do
    %{from: from, to: to, comment: comment} = plan

    # **The `:system` branch of `by` is an equivalent mutant** (`"person"` is read, and tested): the
    # only jump the engine makes itself is the merge line's, into a merging state, and the validator
    # refuses a merging state that starts a job (`entry_action_shape`), so nothing reads the arrival
    # it makes. It says who made it anyway, so the next state that does can be told.
    entered = %{
      "from" => from,
      "by" => if(actor == :system, do: "engine", else: "person"),
      "jump" => true,
      "comment" => with_rejection_note(comment, ticket)
    }

    payload =
      %{"from" => from, "to" => to, "jump" => true}
      |> then(&if(ticket.status == :done, do: Map.put(&1, "reopened", true), else: &1))
      |> put_start_word(plan[:start])

    request = start_request(workflow, to, nil, plan[:start], actor)

    multi
    |> put_start_check(ticket, workflow, to, plan[:start], :move)
    |> put_move(
      ticket,
      workflow,
      to,
      payload,
      actor,
      entered,
      opts |> Keyword.put(:comment, comment) |> Keyword.put(:request, request)
    )
  end

  defp jump_now(ticket, workflow, %{to: to, user_id: user_id, carry: carry} = plan) do
    put_reopening(ticket, user_id)
    |> Multi.run(:locked, fn repo, _changes -> lock_uncancelled(repo, ticket.id) end)
    |> then(&put_carry(&1, ticket, carry))
    |> then(fn {multi, moved} -> put_jump(multi, moved, workflow, plan, actor(user_id)) end)
    |> run_jump(ticket, plan)
    |> case do
      {:ok, %{ticket: moved}} -> {:ok, enter(moved, workflow, to, user_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp jump_merging(ticket, workflow, %{to: to} = plan) do
    with {:ok, source} <- jump_source(ticket) do
      if queues_to?(workflow, to),
        do: commit_jump_enqueue(ticket, plan, source),
        else: jump_checked(ticket, workflow, plan)
    end
  end

  defp jump_checked(ticket, workflow, %{from: from, to: to} = plan) do
    case check_merge(ticket, workflow, from, to, :person) do
      {:ok, source} -> commit_jump(ticket, workflow, plan, source)
      {:conflict, edge, conflict} -> commit_jump_conflict(ticket, workflow, plan, edge, conflict)
      {:error, reason} -> {:error, reason}
    end
  end

  # What a merge needs to be attempted at all, asked before anything is written: a changeset to
  # merge and, where the pinned workflow has a state that writes one, a `commit-message`. A jump
  # that records an approval of the changeset in the name of whoever made it must not record it
  # for a merge that sticks the moment it is entered (`docs/design/workflow-grammar-v1.md`
  # § Jumping).
  defp jump_source(%Ticket{} = ticket) do
    with {:ok, source} <- Merge.changeset(ticket) |> merge_possible() do
      if Merge.commit_message_missing?(ticket),
        do: {:error, {:merge_impossible, :no_commit_message}},
        else: {:ok, source}
    end
  end

  defp merge_possible({:ok, source}), do: {:ok, source}
  defp merge_possible({:error, reason}), do: {:error, {:merge_impossible, reason}}

  # Joined only when the workflow's own transitions into the merging state do (`workflow-grammar-v1.md` § Jumping): a
  # workflow with no line never gets one from a jump.
  defp queues_to?(%Workflow{transitions: transitions}, to),
    do: Enum.any?(transitions, &(&1.to == to and Transition.queues?(&1)))

  defp commit_jump(ticket, workflow, %{to: to, user_id: user_id, carry: carry} = plan, source) do
    approvals = jump_approvals(ticket, plan, source)

    ticket
    |> put_reopening(user_id)
    |> Multi.append(approvals)
    |> then(&put_carry(&1, ticket, carry))
    |> then(fn {multi, moved} ->
      put_jump(multi, moved, workflow, plan, actor(user_id), source: source)
    end)
    |> run_jump(ticket, plan)
    |> case do
      {:ok, %{ticket: moved}} -> {:ok, enter(moved, workflow, to, user_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  # The changeset's approval, in the name of whoever made the jump and on the version the merge
  # merges (`source` is the one the check was made on) — and no other, whatever the edges into the
  # target would have approved.
  defp jump_approvals(ticket, %{from: from, to: to, comment: comment, user_id: user_id}, source) do
    put_approvals(
      ticket,
      {from, to},
      [Workflow.changeset_artifact()],
      user_id,
      :approved,
      comment,
      source,
      %{}
    )
  end

  defp commit_jump_conflict(
         ticket,
         workflow,
         %{to: to, user_id: user_id, carry: carry} = plan,
         edge,
         conflict
       ) do
    approvals = jump_approvals(ticket, plan, conflict.source)

    ticket
    |> put_reopening(user_id)
    |> Multi.append(approvals)
    |> then(&put_carry(&1, ticket, carry))
    |> then(fn {multi, moved} ->
      put_conflict(multi, moved, workflow, edge, to, conflict, actor(user_id), plan.comment)
    end)
    |> run_jump(ticket, plan)
    |> case do
      {:ok, %{ticket: moved}} -> {:ok, moved}
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit_jump_enqueue(
         ticket,
         %{from: from, to: to, user_id: user_id, carry: carry} = plan,
         source
       ) do
    approvals = jump_approvals(ticket, plan, source)

    ticket
    |> put_reopening(user_id)
    |> Multi.append(approvals)
    |> MergeQueue.put_enter(ticket, {:jump, from, to}, nil, source, user_id, %{
      comment: plan.comment,
      commit_message_version: Merge.commit_message_version(ticket)
    })
    |> Tickets.put_progress(:ticket, ticket, %{
      state: ticket.state,
      status: :active,
      pending_transition: nil,
      usage: ticket.usage
    })
    |> then(&put_carry(&1, ticket, carry))
    |> elem(0)
    |> run_jump(ticket, plan)
    |> case do
      {:ok, %{ticket: queued}} ->
        MergeQueue.kick(ticket.project_id)
        {:ok, queued}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The guard sits on the very edge `choose/4` is about to take, not on a second resolution of it.
  defp approving(_workflow, _transition, true), do: :ok

  defp approving(workflow, %Transition{to: to} = transition, false) do
    if decision_edge?(workflow, transition), do: {:error, {:decides_on_ticket, to}}, else: :ok
  end

  @doc """
  Whether taking `transition` decides something: it records an approval, or enters a state that
  merges. The one definition the queue hides a way forward by and `choose/4`'s `approving: false`
  refuses by, so — when the pinned workflow is readable and the target resolves to one edge — the
  row it does not draw is the one it would not take (`CLAUDE.md` § Rules).
  """
  @spec decision_edge?(Workflow.t(), Transition.t()) :: boolean()
  def decision_edge?(%Workflow{} = workflow, %Transition{} = transition),
    do:
      Transition.requires_approval?(transition) or
        Workflow.merges_on_enter?(workflow, transition.to)

  # **While a ticket is queued no other transition may be taken on it**, by the page, the API or a
  # conversation alike: the line owns its next step until a person takes it out. The same rule as
  # a pending decision's, enforced at the operation (`:queued` beside `:pending_approval`).
  defp not_queued(%Ticket{} = ticket) do
    if MergeQueue.queued?(ticket), do: {:error, :queued}, else: :ok
  end

  # **Nobody acts inside a running update step** (`docs/design/workflow-grammar-v1.md` § Bringing
  # the branch up to date): while a ticket is active in one it is running or about to, and a by-hand
  # move, a re-pin or an integration would race it. A step that stuck the ticket is not running, and
  # offers its one edge out. Nothing starts a step but entering it (`enter/5`): by a transition, by a
  # release replaying an entry, or by boot's recovery.
  defp not_updating(%Ticket{status: :active, state: state}, %Workflow{} = workflow) do
    if Workflow.updates_on_enter?(workflow, state), do: {:error, {:updating, state}}, else: :ok
  end

  defp not_updating(%Ticket{}, %Workflow{}), do: :ok

  # The same, for a re-pin, which must work for a ticket whose pin can no longer be built: such a pin
  # cannot be in a step the engine is running, so it is not refused.
  defp not_updating_by_pin(%Ticket{} = ticket) do
    case Tickets.parsed_workflow(ticket) do
      {:ok, workflow} -> not_updating(ticket, workflow)
      _unreadable -> :ok
    end
  end

  # **A live conversation of a chat step is a live job here**: `Jobs.live?/2` counts its row as it
  # counts a job's, so the refusal is the same one every by-hand transition, chat request and API
  # call already meets; the first branch only names it, so the person is told to Accept instead of
  # being told a job is running (`docs/design/conversations.md` § A
  # conversation that is a step). The way out of a live step is Accept.
  @doc """
  Whether nothing is live in the ticket's state: `:ok`, or `{:error, {:step_live, state}}` /
  `{:error, {:job_live, state}}`. The one check a person's act on the state makes — run again,
  extend, re-pin, a transition — and `Forge.Jobs.Extensions` makes it too, so the offer and the act
  cannot differ about it.
  """
  @spec no_live_job(Ticket.t()) :: :ok | {:error, {:step_live | :job_live, String.t()}}
  def no_live_job(%Ticket{id: id, state: state}) do
    cond do
      Jobs.live_step(id, state) != nil -> {:error, {:step_live, state}}
      Jobs.live?(id, state) -> {:error, {:job_live, state}}
      true -> :ok
    end
  end

  @doc """
  The transitions a person may take out of where the ticket rests: every edge declared from the
  current state **but none whose `approve` names a document with no version**, because taking it
  would record an approval of nothing and is refused (`workflow-grammar-v1.md` § Semantics). A
  refinement that failed left its ticket offering `planning`, which failed twice when taken.
  **"Names" is the declared `approve`**, not `ForgeCore.Workflow.approving/2`: an edge out of an
  integrating state into a merge approves `changeset` as well, and is offered when the changeset
  has no version — taking it is then refused by the merge check (`{:merge_impossible, _}`), as a
  merge of nothing is.

  The *edges*, not their targets, because the filter is per edge and two edges may reach one
  target with only one of them offerable. Everything that offers a transition reads this one
  walk — the ticket page and the queue through `offered_transitions/2` below, a conversation's
  manifest through `Forge.Jobs` — so none of them can disagree about which edge survived.
  """
  @spec offered_edges(Ticket.t(), Workflow.t()) :: [Transition.t()]
  def offered_edges(%Ticket{} = ticket, %Workflow{} = workflow) do
    workflow
    |> Workflow.transitions_from(ticket.state)
    |> Enum.filter(&(unversioned(ticket, &1) == []))
  end

  @doc """
  The states a person may move the ticket to **by a transition** from where it rests, each named
  once — two edges may share a target. `offered_edges/2`'s targets that `ForgeCore.Engine.route/4`
  sends down an edge: a target several edges reach with no bare one among them is a jump, and
  `jumps/2` has it. The ticket page and the queue both ask this, so they cannot disagree.
  """
  @spec offered_transitions(Ticket.t(), Workflow.t()) :: [String.t()]
  def offered_transitions(%Ticket{} = ticket, %Workflow{} = workflow) do
    offered = offered_edges(ticket, workflow)

    offered
    |> Enum.map(& &1.to)
    |> Enum.uniq()
    |> Enum.filter(&match?({:edge, _}, Core.route(workflow, ticket.state, &1, offered)))
  end

  defp unversioned(%Ticket{id: id}, %Transition{approve: names}),
    do: Enum.reject(names, &Artifacts.latest(id, &1))

  # -- cancelling and restoring ---------------------------------------------------------------

  # Every status a job is not finished in. Wider than `Jobs.live?/2`, which leaves out
  # `:hibernated` because it asks whether something occupies the state now: a hibernated job
  # occupies nothing but is resumable, and a cancelled ticket's job must not be.
  @live_job_statuses [:pending, :running, :waiting, :parked, :hibernated]

  @doc """
  Cancels a ticket: `cancelled`, every live job of it finished as `cancelled`, a machine running
  one told to stop, any pending approval cleared. Not a deletion — the history, the branch and the
  documents stay, and `restore/2` undoes it (`workflow-grammar-v1.md` § Cancelling a ticket).
  Refused for a ticket that is done or already cancelled.
  """
  @spec cancel(Ticket.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def cancel(%Ticket{} = ticket, user_id) do
    now = DateTime.utc_now(:second)

    # **Locked, and read inside the transaction.** The ticket row first, then its live jobs, so
    # every other writer is serialised against this one: the scheduler starting a pending job
    # (`mark_started` locks the row and requires `:pending`), a result being recorded (`record`
    # locks the row and refuses a finished job), and the scheduler sticking the ticket
    # (`stick/3` locks the ticket and refuses one no longer open). Read outside, a job that went
    # from pending to running in between was finished here and its machine never told, and a
    # result committed in between moved the cancelled ticket on to its next state. **No test
    # reaches the locks**: each race needs another writer to commit between two statements of
    # this process. What each refused writer does next is tested (`cancel_test.exs`).
    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_open(repo, ticket.id, :not_cancellable) end)
    |> Multi.run(:live, fn repo, _changes ->
      {:ok,
       repo.all(
         from(j in Job,
           where:
             j.ticket_id == ^ticket.id and j.kind in [:workflow, :command] and
               j.status in @live_job_statuses,
           lock: "FOR UPDATE"
         )
       )}
    end)
    |> Multi.merge(fn %{locked: locked, live: live} ->
      ids = Enum.map(live, & &1.id)

      Multi.new()
      |> Tickets.put_progress(:ticket, locked, %{
        state: locked.state,
        status: :cancelled,
        usage: locked.usage,
        pending_transition: nil,
        # What waited on a release is dropped with the rest of the ticket's work; `held_at` stays,
        # so a restored ticket comes back on hold and nothing runs on release that restoring said
        # would not (`docs/design/workflow-grammar-v1.md` § Holding a ticket).
        held_transition: nil,
        held_entry: nil
      })
      |> Multi.update_all(:ended, from(j in Job, where: j.id in ^ids),
        set: [status: :finished, outcome: :cancelled, finished_at: now, updated_at: now]
      )
      |> Jobs.Runs.close_all(ids, now)
      |> Forge.Grants.close_request(:access_closed, ids)
      |> MergeQueue.put_leave(ticket.id, "cancelled")
      |> Events.log(:cancel_event, "ticket.cancelled", actor(user_id), %{
        ticket_id: ticket.id,
        payload: %{"state" => locked.state, "jobs" => ids}
      })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: ticket, live: live}} ->
        # After the commit, never inside it: a machine told to stop a job the transaction then
        # rolled back would stop work that is still the ticket's. The machine is released when it
        # says it stopped (`Forge.Jobs.hibernate/4` and `complete/2`, which settle what the run
        # spent), not here, where its process is still running. `Workers.push/2` to a job with
        # no worker is an equivalent mutant of the filter: it finds no channel and does nothing.
        stop_runs(live)
        stop_step_chats(ticket, user_id)
        {:ok, ticket}

      {:error, :locked, reason, _changes} ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # Tells the machine running each of `live` (read before they were finished) to stop, and revokes
  # every one's git credential. After the commit, never inside it — see `cancel/2`.
  #
  # The push is `{:cancel, id, :ticket_cancelled}` for a stop now as well: the worker acts on the
  # cancel, not on the reason, and `WorkerChannel.why_stop/1` maps any finished-and-cancelled job to
  # it, so the worker's report of the run that follows — which is how its spend is settled — needs
  # no new message and **no protocol bump**.
  defp stop_runs(live) do
    for %Job{status: :running, worker_id: worker_id} = job <- live, worker_id != nil do
      Forge.Workers.push(worker_id, {:cancel, job.id, :ticket_cancelled})
    end

    Enum.each(live, &Forge.Git.Tokens.revoke_for_job(&1.id))

    # Their runs were closed with the ticket's jobs, on whatever credential each was on: `/usage`
    # draws what is running on a credential (`Events.notify_credentials/1`).
    Events.notify_credentials(Enum.map(live, & &1.credential_id))

    # A cancelled command's live lines are not held for ever when its machine never reports: they
    # go as a finished command's do (`Forge.Jobs.Lines.drop_later/1`).
    for %Job{kind: :command, id: id} <- live, do: Forge.Jobs.Lines.drop_later(id)
  end

  # A cancelled ticket's step conversation is stopped, its branch kept, so that restoring the
  # ticket leaves it one a message carries on (`docs/design/conversations.md` § A conversation
  # that is a step). After the commit, for the reason the jobs' pushes are.
  defp stop_step_chats(%Ticket{id: id}, user_id) do
    for chat <- Jobs.live_step_chats(id) do
      Forge.Conversations.cancel_step(chat, actor: actor(user_id))
    end

    :ok
  end

  defp lock_stuck(repo, ticket_id) do
    case repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")) do
      %Ticket{status: :stuck} = ticket -> {:ok, ticket}
      %Ticket{status: status} -> {:error, {:not_stuck, status}}
    end
  end

  defp lock_uncancelled(repo, ticket_id) do
    case repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")) do
      %Ticket{status: :cancelled} -> {:error, {:not_open, :cancelled}}
      %Ticket{} = ticket -> {:ok, ticket}
    end
  end

  # The ticket row, locked, if it is still open — active or stuck. `why` names the refusal.
  defp lock_open(repo, ticket_id, why) do
    case repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")) do
      %Ticket{status: status} = ticket when Ticket.open?(status) -> {:ok, ticket}
      %Ticket{status: status} -> {:error, {why, status}}
    end
  end

  @doc """
  Undoes `cancel/2`: the ticket is `stuck` in the state it was in, waiting for a person to run that
  state again or take a transition out of it. Nothing is started by restoring.
  """
  @spec restore(Ticket.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def restore(%Ticket{status: :cancelled} = ticket, user_id) do
    # First, for the lock order (the project's row, then the ticket's), and so that a ticket whose
    # milestone was closed while it was cancelled is back in no milestone.
    Multi.new()
    |> Forge.Milestones.put_restored(ticket, actor(user_id))
    # A release is one at a time (`docs/design/ticket-types.md` § Releases): another may have been
    # started since this one was cancelled.
    |> Forge.ReleaseTickets.put_restorable(ticket)
    |> Tickets.put_progress(:ticket, ticket, %{
      state: ticket.state,
      status: :stuck,
      usage: ticket.usage,
      pending_transition: nil
    })
    |> Events.log(:restore_event, "ticket.restored", actor(user_id), %{
      ticket_id: ticket.id,
      payload: %{"state" => ticket.state}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: ticket}} ->
        {:ok, ticket}

      {:error, :release_lock, reason, _changes} ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  def restore(%Ticket{status: status}, _user_id), do: {:error, {:not_cancelled, status}}

  # -- the hold -------------------------------------------------------------------------------

  @doc """
  Puts an open ticket on hold (`docs/design/workflow-grammar-v1.md` § Holding a ticket): from now
  the engine takes no step on it by itself. A run already going finishes and its outcome is
  recorded; the transition it would take waits for `release/2`.

  Refused with `:already_on_hold` for a ticket that is, and `{:not_holdable, status}` for one that
  is not open. The row is locked, so two holds at once are one hold and one refusal.
  """
  @spec hold(Ticket.t(), term()) :: {:ok, Ticket.t()} | {:error, term()}
  def hold(%Ticket{} = ticket, actor) do
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_open(repo, ticket.id, :not_holdable) end)
    |> Multi.run(:free, fn _repo, %{open: open} ->
      if Ticket.held?(open), do: {:error, :already_on_hold}, else: {:ok, open}
    end)
    |> Multi.update(:ticket, fn %{open: open} ->
      Ticket.hold_changeset(open, %{held_at: DateTime.utc_now(:second)})
    end)
    |> Events.log(:hold_event, "ticket.held", actor(actor), %{
      ticket_id: ticket.id,
      payload: %{"state" => ticket.state}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: held}} ->
        Events.notify(held.id)
        {:ok, held}

      {:error, step, reason, _changes} when step in [:open, :free] ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  @doc """
  Lifts a hold: what the engine would have done meanwhile is done now, and the ticket goes on.

  **A ticket that never started is refreshed first** (`Forge.Tickets.started?/1`): its workflow is
  re-pinned at the default branch's head — its own type's file, as `repin/2` reads it — and
  `ticket/N` is moved to that head, in the same transaction as the release. A job made for it
  before it was held but never taken by a machine is withdrawn and made again on the new pin. The
  release is **refused whole** when the re-pin cannot be made (the type's file is gone or does not
  parse, the new workflow has no state of the ticket's name) or when the branch is no longer where
  admission left it; the ticket stays on hold on its old pin, its branch untouched. Running months-old rules
  silently is the staleness the refresh is for.

  A started ticket is released as it is, pin and branch unchanged.

  Then, in this order and in one transaction: the hold is cleared; a transition the engine had
  waiting is taken through `put_after_job/4` with the outcome it was routed on (so `max` rounds,
  approvals and the budget are read now, as they would have been then); or else the job, command
  or conversation that waited to be made is made. The row is locked and the hold re-read under the
  lock, so of two people releasing at once one releases and the other is refused with
  `:not_on_hold`.
  """
  @spec release(Ticket.t(), term(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def release(ticket, actor, opts \\ [])

  # **A taken-over ticket is released by handing it back**, to the state it rests in and with no
  # note (`docs/design/outside-work.md` § Handing back): what was pushed meanwhile is recorded first.
  def release(%Ticket{id: id} = ticket, actor, opts) do
    case Repo.get(Ticket, id) do
      %Ticket{takeover_id: taken} when is_binary(taken) ->
        hand_back(ticket, actor, Keyword.take(opts, [:via, :allow]))

      _not_taken_over ->
        release_hold(ticket, actor)
    end
  end

  # `waits?` is false for a hand-back, which is never refused for a dependency
  # (`docs/design/workflow-grammar-v1.md` § Dependencies of a ticket's first start).
  defp release_hold(%Ticket{} = ticket, actor, waits? \\ true) do
    with {:ok, fresh} <- fresh_held(ticket),
         {:ok, prepared} <- prepare_release(fresh) do
      Multi.new()
      |> Multi.run(:open, fn repo, _changes -> lock_held(repo, ticket.id) end)
      |> Multi.run(:waits, fn repo, %{open: open} -> check_waits(repo, open, waits?) end)
      |> Multi.run(:refresh, fn repo, %{open: open} -> refresh(repo, open, prepared) end)
      |> Multi.merge(fn %{refresh: refresh} -> put_refreshed_event(Multi.new(), refresh) end)
      |> Multi.update(:released, fn %{refresh: %{ticket: before}} ->
        Ticket.hold_changeset(before, %{held_at: nil, held_transition: nil, held_entry: nil})
      end)
      |> Events.log(:release_event, "ticket.released", actor(actor), %{
        ticket_id: ticket.id,
        payload: %{"state" => ticket.state}
      })
      |> Multi.merge(fn %{refresh: %{ticket: before}, released: released} ->
        put_replay(Multi.new(), before, released)
      end)
      # Last, so that nothing which can refuse runs after the branch has moved: only the commit
      # itself can fail once it has, and the branch is not rolled back with the transaction. No test
      # fails if it is moved back: it differs only when a step after it fails, and none of the
      # replay's can be made to here.
      |> Multi.run(:branch, fn _repo, %{refresh: refresh} -> move_branch(refresh, prepared) end)
      |> Repo.transaction()
      |> case do
        {:ok, changes} ->
          moved = Map.get(changes, :ticket, changes.released)
          MergeQueue.kick(moved.project_id)
          Events.notify(moved.id)
          before = changes.refresh.ticket
          {:ok, entered(before, moved) |> replayed_update(before, moved)}

        {:error, step, reason, _changes} when step in [:open, :waits, :refresh, :branch] ->
          {:error, reason}

        {:error, step, reason, _changes} ->
          {:error, {step, reason}}
      end
    end
  end

  # A ticket that has never started cannot start while it waits on another ticket: the numbers it
  # waits on are the refusal. Read under the ticket's row lock, which `Dependencies.add/3` also
  # holds, so a release and an add cannot cross. A started ticket goes on whatever it waits on.
  defp check_waits(_repo, _open, false), do: {:ok, nil}

  defp check_waits(repo, %Ticket{} = open, true) do
    if Tickets.started?(open) do
      {:ok, nil}
    else
      case Forge.Tickets.Dependencies.blocking(repo, open.id) do
        [] -> {:ok, nil}
        numbers -> {:error, {:waits_on, numbers}}
      end
    end
  end

  # `entered/2` runs an entry action only when the state changed, and releasing a ticket that rests
  # in an update step leaves it in that state: the step is run now. **Any active ticket in a step is
  # one whose step has not run** — a run that finished moved it or stuck it — whether its entry was
  # kept as `held_entry` (a hold in place when it was entered) or a hold landed after that
  # transaction and the gate skipped the run (`update_gate/2`), which kept nothing.
  defp replayed_update(%Ticket{} = entered, %Ticket{state: state}, %Ticket{
         state: state,
         status: :active
       }) do
    workflow = Tickets.workflow(entered)

    if Workflow.updates_on_enter?(workflow, state),
      do: enter(entered, workflow, state, nil),
      else: entered
  end

  defp replayed_update(%Ticket{} = entered, _before, _moved), do: entered

  # What the row says now, read before anything is prepared: a stale struct must not decide
  # whether there is something to release.
  defp fresh_held(%Ticket{id: id}) do
    case Repo.get(Ticket, id) do
      %Ticket{held_at: nil} -> {:error, :not_on_hold}
      %Ticket{status: status} = held when Ticket.open?(status) -> {:ok, held}
      %Ticket{status: status} -> {:error, {:not_releasable, status}}
      nil -> {:error, :not_found}
    end
  end

  # The type's file at the default branch's head, read before the transaction and only for a ticket
  # that never started: git is not read under a row lock, and a ticket that has started is released
  # as it is.
  defp prepare_release(%Ticket{} = ticket) do
    if Tickets.started?(ticket),
      do: {:ok, nil},
      else: Tickets.prepare_repin(Forge.Projects.get!(ticket.project_id), ticket)
  end

  defp lock_held(repo, ticket_id) do
    case repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")) do
      %Ticket{held_at: nil} -> {:error, :not_on_hold}
      %Ticket{status: status} = ticket when Ticket.open?(status) -> {:ok, ticket}
      %Ticket{status: status} -> {:error, {:not_releasable, status}}
    end
  end

  # Under the lock: has it started, and if not, re-pin it. `prepared` is nil for a ticket that had
  # started when it was read; one that has *not* started now but did then cannot be (a held ticket
  # starts nothing), and is refused rather than refreshed without a reading.
  defp refresh(repo, %Ticket{} = open, prepared) do
    started = Tickets.started?(open)

    cond do
      started ->
        {:ok, %{ticket: open, refreshed: false}}

      prepared == nil ->
        {:error, :changed}

      Workflow.state(prepared.workflow, open.state) == nil ->
        {:error, {:no_state, open.state}}

      open.workflow_commit == prepared.base and open.base_commit == prepared.base ->
        {:ok, %{ticket: open, refreshed: false}}

      true ->
        withdrawn = withdraw_unstarted(repo, open)

        entry = open.held_entry || withdrawn

        {:ok, refreshed} =
          open
          |> Ticket.refresh_changeset(%{
            workflow: prepared.yaml_map,
            workflow_commit: prepared.base,
            base_commit: prepared.base
          })
          |> Ticket.hold_changeset(%{held_entry: entry})
          |> repo.update()

        {:ok, %{ticket: refreshed, refreshed: true, from: open.base_commit, to: prepared.base}}
    end
  end

  # A job made for the ticket before it was held, that no machine ever took, is finished as
  # cancelled and its arrival kept as the held entry, to be made again on the new pin. Returns the
  # entry, or nil when there was none.
  defp withdraw_unstarted(repo, %Ticket{id: id}) do
    now = DateTime.utc_now(:second)

    waiting =
      repo.all(
        from(j in Job,
          where:
            j.ticket_id == ^id and j.kind in [:workflow, :command] and j.status == :pending and
              is_nil(j.started_at),
          order_by: [asc: j.inserted_at],
          lock: "FOR UPDATE"
        )
      )

    case waiting do
      [] ->
        nil

      [first | _] = jobs ->
        repo.update_all(from(j in Job, where: j.id in ^Enum.map(jobs, & &1.id)),
          set: [status: :finished, outcome: :cancelled, finished_at: now, updated_at: now]
        )

        entered = if first.kind == :workflow, do: first.spec["entered"], else: nil

        %{
          "state" => first.state,
          "entered" => entered,
          "came_back" => first.kind == :workflow,
          "start" => if(first.kind == :workflow, do: Start.to_json(Start.request_of(first)))
        }
    end
  end

  defp put_refreshed_event(multi, %{refreshed: false}), do: multi

  defp put_refreshed_event(multi, %{ticket: ticket, from: from, to: to}) do
    Events.log(multi, :refresh_event, "ticket.refreshed", :system, %{
      ticket_id: ticket.id,
      payload: %{"from" => from, "to" => to}
    })
  end

  # The branch moves with the database writes' transaction still open and before any chat step's
  # own branch is cut from it. A compare-and-swap, so a branch somebody moved since admission is
  # never overwritten: git refuses, and the release is refused whole.
  defp move_branch(%{refreshed: false}, _prepared), do: {:ok, :unchanged}

  defp move_branch(%{ticket: ticket, from: from, to: to}, %{repo: repo}) do
    case Forge.Git.move_branch(repo, ticket.branch, to, from) do
      :ok -> {:ok, to}
      {:error, _reason} -> {:error, :branch_moved}
    end
  end

  # What waited, made now. A transition the engine had waiting wins; it is replayed only while the
  # ticket is still in the state it was for. Otherwise the job, command or conversation that waited
  # to be made is made, on the ticket's *current* pin.
  defp put_replay(multi, %Ticket{held_transition: %{"state" => state} = held} = before, released)
       when state == released.state do
    case Repo.get(Job, held["job_id"]) do
      %Job{} = job -> put_after_job(multi, released, job, held["outcome"])
      nil -> put_replay_entry(multi, before, released)
    end
  end

  defp put_replay(multi, %Ticket{} = before, released),
    do: put_replay_entry(multi, before, released)

  defp put_replay_entry(multi, %Ticket{held_entry: %{"state" => state} = entry}, released)
       when state == released.state do
    put_entry(
      multi,
      released,
      Tickets.workflow(released),
      state,
      entry["entered"],
      entry["came_back"] == true,
      restart_id: entry["restart_id"],
      start: held_request(entry)
    )
  end

  defp put_replay_entry(multi, _before, _released), do: multi

  # The request a held entry kept. An entry kept before the choice existed kept none: one a
  # transition made is the workflow's own, and one a person's *Run again* or a stop made began
  # fresh, as it always has.
  defp held_request(%{"start" => %{} = json}), do: Start.from_json(json)
  defp held_request(%{"came_back" => true}), do: nil
  defp held_request(_entry), do: Start.request(:fresh, :person)

  @doc """
  What a ticket on hold waits to do when released, for a surface to say: `{:transition, from, to,
  outcome}`, `{:entry, state}`, or nil. A transition wins, as it does at release.
  """
  @spec waiting_on_release(Ticket.t()) ::
          {:transition, String.t(), String.t(), String.t()} | {:entry, String.t()} | nil
  def waiting_on_release(%Ticket{held_at: nil}), do: nil

  def waiting_on_release(%Ticket{held_transition: %{"from" => from, "to" => to} = held}),
    do: {:transition, from, to, held["outcome"]}

  def waiting_on_release(%Ticket{held_entry: %{"state" => state}}), do: {:entry, state}
  def waiting_on_release(%Ticket{}), do: nil

  @doc """
  `waiting_on_release/1`, and for a ticket held with a job already made for it — admitted to start
  and held before a machine took it — what releasing does to that job: `{:entry, state}`, because a
  refreshed ticket makes it again and an unrefreshed one has it placed. One read; the lists, which
  draw many tickets, use the pure one.
  """
  @spec waiting_on_release_or_job(Ticket.t()) ::
          {:transition, String.t(), String.t(), String.t()} | {:entry, String.t()} | nil
  def waiting_on_release_or_job(%Ticket{} = ticket) do
    with nil <- waiting_on_release(ticket),
         true <- Ticket.held?(ticket),
         true <- pending_job?(ticket) do
      {:entry, ticket.state}
    else
      _nothing -> waiting_on_release(ticket)
    end
  end

  @doc """
  Whether `stop_now/2` would stop something: the ticket is on hold and a workflow job or command of
  its state is running.
  """
  @spec stoppable?(Ticket.t()) :: boolean()
  def stoppable?(%Ticket{held_at: nil}), do: false
  def stoppable?(%Ticket{} = ticket), do: running?(ticket)

  @doc """
  Whether a workflow job or command of the ticket's state is running now, held or not: what a
  take-over asks a choice about (`take_over/3`'s `:running`), so a page draws the choice only when
  there is a run to choose about.
  """
  @spec running?(Ticket.t()) :: boolean()
  def running?(%Ticket{id: id, state: state}) do
    Repo.exists?(
      from(j in Job,
        where:
          j.ticket_id == ^id and j.state == ^state and j.kind in [:workflow, :command] and
            j.status == :running
      )
    )
  end

  @doc """
  Stops the run a held ticket is still finishing, now: every live job and command of its state is
  finished as `cancelled`, a machine running one is told to stop and the run's spend is counted
  against the ticket when the machine reports it, as any run's is. The state runs again on release
  as `retry/2` would run it, and a transition the engine had waiting is dropped with the run.

  Refused with `:not_on_hold` for a ticket that is not held (`{:not_releasable, status}` when it is
  not open either) and `:nothing_running` when no run of its state is going.
  """
  @spec stop_now(Ticket.t(), term()) :: {:ok, Ticket.t()} | {:error, term()}
  def stop_now(%Ticket{} = ticket, actor) do
    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_held(repo, ticket.id) end)
    |> Multi.run(:live, fn repo, %{locked: locked} ->
      live = live_runs(repo, locked)

      if Enum.any?(live, &(&1.status == :running)),
        do: {:ok, live},
        else: {:error, :nothing_running}
    end)
    |> Multi.merge(fn %{locked: locked, live: live} -> put_stop(locked, live, actor(actor)) end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: stopped, live: live}} ->
        stop_runs(live)
        Events.notify(stopped.id)
        {:ok, stopped}

      {:error, step, reason, _changes} when step in [:locked, :live] ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # The live jobs and commands of the ticket's state, locked.
  defp live_runs(repo, %Ticket{id: id, state: state}) do
    repo.all(
      from(j in Job,
        where:
          j.ticket_id == ^id and j.state == ^state and j.kind in [:workflow, :command] and
            j.status in @live_job_statuses,
        lock: "FOR UPDATE"
      )
    )
  end

  # The stop itself, shared by `stop_now/2` and a take-over that stops the run: every live job of
  # the state finished as cancelled, the state's entry kept to run again on release, and what the
  # engine had waiting dropped with the run.
  defp put_stop(%Ticket{} = locked, live, actor) do
    now = DateTime.utc_now(:second)
    ids = Enum.map(live, & &1.id)

    entry = %{
      "state" => locked.state,
      "entered" => again(locked),
      "came_back" => false,
      "start" => Start.to_json(Start.request(:fresh, :person, actor))
    }

    Multi.new()
    |> Multi.update(
      :ticket,
      Ticket.hold_changeset(locked, %{held_transition: nil, held_entry: entry})
    )
    |> Multi.update_all(:ended, from(j in Job, where: j.id in ^ids),
      set: [status: :finished, outcome: :cancelled, finished_at: now, updated_at: now]
    )
    |> Jobs.Runs.close_all(ids, now)
    |> Forge.Grants.close_request(:access_closed, ids)
    |> Events.log(:stop_event, "ticket.stopped", actor, %{
      ticket_id: locked.id,
      payload: %{"state" => locked.state, "jobs" => ids}
    })
  end

  # -- taking over and handing back -----------------------------------------------------------

  @doc """
  Takes an open ticket over to work on outside forge (`docs/design/outside-work.md`): a hold with
  a name on it. The ticket is held as `hold/2` holds it — nothing starts, no transition is taken,
  the merge queue skips it — and a ticket already on hold keeps its `held_at` and gains the name.

  Options: `:running` is `:stop` or `:finish` and is **required when a job or command of the state
  is running** (`{:error, :running_choice}` without it, nothing written): `:stop` cancels the run
  as `stop_now/2` does and the state runs again on hand-back, `:finish` leaves it to end and its
  outcome waits. With nothing running it is ignored. `:via` is `page`, `api` or `mcp`, `:allow` the
  guard of the act, asked in the transaction (`retry/3`).

  Refused with `{:not_holdable, status}` for a done or cancelled ticket and
  `{:already_taken_over, who, since}` for one that is, **the same person included**. The row is
  locked, so of two at once one takes it and the other is refused by name.
  """
  @spec take_over(Ticket.t(), term(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def take_over(%Ticket{id: id} = ticket, who, opts \\ []) do
    actor = actor(who)
    via = via(opts, actor)
    running = Keyword.get(opts, :running)
    allow = Keyword.get(opts, :allow, fn -> :ok end)
    head = branch_head(ticket)
    now = DateTime.utc_now(:second)

    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_open(repo, id, :not_holdable) end)
    |> Multi.run(:allowed, fn _repo, _changes -> allowed(allow) end)
    |> Multi.run(:free, fn repo, %{locked: locked} -> free_of_takeover(repo, locked) end)
    |> Multi.run(:live, fn repo, %{locked: locked} -> takeover_live(repo, locked, running) end)
    |> Multi.merge(fn %{locked: locked, live: live} ->
      put_takeover(locked, live, %{actor: actor, via: via, running: running, head: head, now: now})
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{taken: taken, live: live} = changes} ->
        # `:ended` is there only when the stop was part of it.
        if Map.has_key?(changes, :ended), do: stop_runs(live)
        Events.notify(taken.id)
        {:ok, taken}

      {:error, step, reason, _changes} when step in [:locked, :allowed, :free, :live] ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  defp takeover_live(repo, locked, running) do
    live = live_runs(repo, locked)

    if Enum.any?(live, &(&1.status == :running)) and running not in [:stop, :finish],
      do: {:error, :running_choice},
      else: {:ok, live}
  end

  defp put_takeover(%Ticket{id: id} = locked, live, ctx) do
    running? = Enum.any?(live, &(&1.status == :running))

    # A run going stops only when asked. What is live but not running — a job made and not yet
    # placed, one parked on a question — is withdrawn either way: a hand-back to another step is
    # refused while one is live (`no_live_job/1`), and the state runs again on a hand-back to it.
    stopping = if running?, do: ctx.running == :stop, else: live != []

    Multi.new()
    |> Multi.insert(
      :takeover,
      Takeover.take_changeset(
        %Takeover{},
        Map.merge(Actor.columns(ctx.actor), %{
          ticket_id: id,
          via: ctx.via,
          state: locked.state,
          head: ctx.head,
          taken_at: ctx.now
        })
      )
    )
    |> Multi.append(if stopping, do: put_stop(locked, live, ctx.actor), else: Multi.new())
    |> Multi.update(:taken, fn changes ->
      base = Map.get(changes, :ticket, locked)

      Ticket.takeover_changeset(base, %{
        held_at: base.held_at || ctx.now,
        takeover_id: changes.takeover.id
      })
    end)
    |> Events.log(:takeover_event, "ticket.taken_over", ctx.actor, %{
      ticket_id: id,
      payload: %{
        "state" => locked.state,
        "via" => ctx.via,
        "running" => if(running?, do: Atom.to_string(ctx.running)),
        "jobs" => if(stopping, do: Enum.map(live, & &1.id), else: []),
        "head" => ctx.head
      }
    })
  end

  # `via` is a door's name; a caller that says nothing is a page for a person and the API for a
  # token, which is what they are when nothing else was said.
  defp via(opts, actor) do
    case Keyword.get(opts, :via) do
      via when via in ["page", "api", "mcp"] -> via
      via when via in [:page, :api, :mcp] -> Atom.to_string(via)
      _unsaid -> if token_door?(actor), do: "api", else: "page"
    end
  end

  # A token's act, a person's through one included, came in by the API.
  defp token_door?({:api, _id, _name}), do: true
  defp token_door?({:user, _id, {:via, _token_id, _name}}), do: true
  defp token_door?({:user, _id, {:via_job, _token_id, _job_id, _words}}), do: true
  defp token_door?(_actor), do: false

  # The branch head now, or nil where it cannot be read (a take-over does not depend on it: the
  # hand-back counts commits from it and counts none without).
  defp branch_head(%Ticket{branch: branch} = ticket) do
    repo = ticket |> Tickets.project_of() |> Forge.Projects.repo_path()

    case Forge.Git.resolve(repo, "refs/heads/" <> branch) do
      {:ok, sha} -> sha
      {:error, _reason} -> nil
    end
  end

  defp free_of_takeover(_repo, %Ticket{takeover_id: nil} = locked), do: {:ok, locked}

  defp free_of_takeover(repo, %Ticket{takeover_id: id}) do
    takeover = Takeover |> repo.get!(id) |> repo.preload([:token, :via_token])
    {:error, {:already_taken_over, Takeover.taker(takeover), takeover.taken_at}}
  end

  @doc """
  Hands a taken-over ticket back (`docs/design/outside-work.md` § Handing back), in two phases.

  **First, in a transaction of its own, what was pushed is recorded**: when the branch head is not
  the commit of the ticket's latest `changeset` version (or, with none, not its base) it is
  written as a new version authored by whoever hands back, and the base follows as it does for a
  job's result. It goes first so that every later check — the merge check, the approval a
  transition or a jump records, a pending approval — reads the pushed commits. **A hand-back
  refused after it leaves that version recorded and the ticket taken over**; a second try records
  nothing new.

  **Then, in one transaction, the take-over is closed and the move made**: the hand-back's half is
  written (who, door, step, note, head, the commits pushed meanwhile, the version), the hold is
  cleared and `ticket.handed_back` logged; then the ticket continues from `:to`, default the state
  it rests in:

  - another state: `choose/4` — the declared transition when one leads there, a jump otherwise,
    with the refusals each has; a refusal rolls the whole of it back;
  - the same state of a stuck ticket that `retryable?/1` accepts: `retry/3`;
  - the same state otherwise: the hold is released as `release/2` releases it, replaying what
    waited.

  Options: `:to`, `:note` (text, at most `Forge.Tickets.Takeover.note_limit/0` codepoints, the
  caller's to check), `:via`, `:allow`, and `:allow_move` — asked as well, under the lock, only when
  `:to` is a state other than the one the ticket rests in. `:start` is how the attempt the move
  makes begins (`Forge.Jobs.Start`): it goes to `choose/4` or `retry/3` as the move does, and is
  refused with `{:start, :held, []}` where the hold stays, because nothing starts then.

  **A move is refused, and the ticket stays taken over, when a job on the road it starts needs a
  document with no version** (`{:missing_input, [{document, [step that needs it]}]}`, `put_road/5`):
  the hander writes them first. That includes a hand-back to the step the ticket rests in when it
  is stuck, which runs it again. A release of a hold, which only continues what was held, asks
  nothing.
  """
  @spec hand_back(Ticket.t(), term(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def hand_back(%Ticket{id: id} = ticket, who, opts \\ []) do
    actor = actor(who)

    with {:ok, start} <- Start.parse(opts[:start], :move),
         {:ok, fresh} <- fresh_taken(ticket),
         {:ok, pushed} <- record_push(fresh, actor) do
      opts = Keyword.put(opts, :start, start)

      # With the switch on, the workflow at the head handed back is read here, before any lock, and
      # applied inside the transaction as a job's end applies it (`docs/design/own-workflow.md`).
      own = own_change(fresh, pushed.head)

      Repo.transaction(fn -> close_and_move(id, actor, opts, pushed, own) end)
      |> case do
        {:ok, moved} ->
          MergeQueue.kick(moved.project_id)
          Events.notify(moved.id)
          {:ok, moved}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Phase two, inside one transaction: a refusal anywhere rolls the whole of it back.
  defp close_and_move(id, actor, opts, pushed, own) do
    allow = Keyword.get(opts, :allow, fn -> :ok end)

    with {:ok, locked} <- lock_taken(Repo, id),
         {:ok, :allowed} <- allowed(allow),
         to = Keyword.get(opts, :to) || locked.state,
         {:ok, :allowed} <- allowed_move(opts, to, locked),
         skipped = own_skipped(locked, own),
         {:ok, cleared} <- close_takeover(locked, actor, to, pushed, opts, skipped),
         {:ok, applied} <- put_own_back(cleared, own, skipped, actor),
         {:ok, moved} <- move_on(applied, locked, to, actor, opts) do
      moved
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A change that cannot be applied sticks the ticket where it is and the hand-back's move is not made:
  # a person repairs the workflow and moves it on (`docs/design/own-workflow.md` § When a change is read).
  defp move_on({:stuck, %Ticket{} = stuck}, _locked, _to, _actor, _opts), do: {:ok, stuck}

  defp move_on({:open, %Ticket{} = ticket}, locked, to, actor, opts),
    do: move_back(ticket, locked, to, actor, opts)

  # Why a prepared change is not applied by this hand-back, said on `ticket.handed_back`: an approval
  # is waiting, whose edge the new workflow may not have, or the ticket is queued to merge.
  defp own_skipped(_locked, nil), do: nil

  defp own_skipped(%Ticket{} = locked, _own) do
    cond do
      is_map(locked.pending_transition) -> "an approval is pending"
      MergeQueue.queued?(locked) -> "the ticket is in the merge queue"
      true -> nil
    end
  end

  defp put_own_back(%Ticket{} = cleared, own, skipped, actor) do
    if is_nil(own) or skipped != nil or not own_current?(cleared, own) do
      {:ok, {:open, cleared}}
    else
      apply_own_back(cleared, own, actor)
    end
  end

  defp apply_own_back(cleared, {:apply, prepared}, actor) do
    Multi.new()
    |> put_repin(cleared, prepared, actor)
    |> Repo.transaction()
    |> case do
      {:ok, %{repin: repinned}} -> {:ok, {:open, repinned}}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  defp apply_own_back(cleared, {:refuse, refusal}, _actor) do
    facts = OwnWorkflow.stop_facts(refusal, cleared)

    Multi.new()
    |> put_stuck(cleared, OwnWorkflow.reason(refusal), {:workflow_refused, facts})
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: stuck}} -> {:ok, {:stuck, stuck}}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  defp fresh_taken(%Ticket{id: id}) do
    case Repo.get(Ticket, id) do
      %Ticket{takeover_id: taken, status: status} = ticket
      when is_binary(taken) and status in [:active, :stuck] ->
        {:ok, ticket}

      %Ticket{takeover_id: nil} ->
        {:error, :not_taken_over}

      %Ticket{status: status} ->
        {:error, {:not_releasable, status}}

      nil ->
        {:error, :not_found}
    end
  end

  defp lock_taken(repo, ticket_id) do
    case repo.one!(from(t in Ticket, where: t.id == ^ticket_id, lock: "FOR UPDATE")) do
      %Ticket{takeover_id: nil} -> {:error, :not_taken_over}
      %Ticket{status: status} = ticket when Ticket.open?(status) -> {:ok, ticket}
      %Ticket{status: status} -> {:error, {:not_releasable, status}}
    end
  end

  # Phase one. What is read of git is read before any lock, and what is written is a version of the
  # `changeset` and the base that follows it, as a finished job's result writes them.
  defp record_push(%Ticket{} = ticket, actor) do
    repo = ticket |> Tickets.project_of() |> Forge.Projects.repo_path()
    takeover = Repo.get!(Takeover, ticket.takeover_id)

    with {:ok, head} <- Forge.Git.resolve(repo, "refs/heads/" <> ticket.branch) do
      latest =
        case Merge.changeset(ticket) do
          {:ok, %{sha: sha}} -> sha
          {:error, _no_version} -> nil
        end

      commits = pushed_commits(repo, takeover, jobs_changeset(ticket), head)
      moved? = if latest, do: head != latest, else: head != ticket.base_commit

      if moved?,
        do: write_push(ticket, repo, actor, head, commits),
        else: {:ok, %{head: head, commits: commits, version_id: nil}}
    end
  end

  defp write_push(ticket, repo, actor, head, commits) do
    Multi.new()
    |> Artifacts.put_changeset(:changeset, ticket.id, actor, head)
    |> Jobs.put_base(ticket, repo, head)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        {:ok, %{head: head, commits: commits, version_id: changes[{:changeset, :version}].id}}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  # The commit of the ticket's latest `changeset` **when a job recorded it**, else nil: the one version
  # whose commits are not the hand-back's to count. A version a hand-back itself wrote — refused
  # after it, and tried again — covers the person's own commits, and counting from it would read the
  # empty range `head..head`.
  @doc false
  @spec jobs_changeset(Ticket.t()) :: String.t() | nil
  def jobs_changeset(%Ticket{} = ticket) do
    case Merge.changeset(ticket) do
      {:ok, %{sha: sha, row: %{author: %{"kind" => "job"}}}} -> sha
      _someone_elses_or_none -> nil
    end
  end

  # What was pushed while it was taken over: from the latest `changeset`'s commit when that
  # descends from the head the take-over saw (so a run let finish is not counted as the person's),
  # else from that head. At most 20 are kept and `more` counts the rest.
  @doc false
  @spec pushed_commits(Path.t(), Takeover.t(), String.t() | nil, String.t()) :: map()
  def pushed_commits(repo, %Takeover{head: taken}, latest, head) do
    from =
      if latest && taken && Forge.Git.ancestor?(repo, taken, latest), do: latest, else: taken

    case from && Forge.Git.log(repo, from, head) do
      {:ok, commits} ->
        {shown, rest} = Enum.split(commits, 20)

        %{
          "list" => Enum.map(shown, &%{"sha" => &1.sha, "subject" => &1.subject}),
          "more" => length(rest)
        }

      _unreadable ->
        %{"list" => [], "more" => 0}
    end
  end

  # Phase two's first half: the hand-back's half of the row, the hold cleared (kept for a release,
  # which replays what waited under it) and the event.
  defp close_takeover(%Ticket{} = locked, actor, to, pushed, opts, skipped) do
    keep_hold? = to == locked.state and not (locked.status == :stuck and retryable?(locked))
    back = Actor.columns(actor)

    attrs = %{
      back_user_id: back.user_id,
      back_token_id: back.token_id,
      back_via_token_id: back.via_token_id,
      back_via: via(opts, actor),
      to_state: to,
      note: Keyword.get(opts, :note),
      back_head: pushed.head,
      commits: pushed.commits,
      changeset_version_id: pushed.version_id,
      handed_back_at: DateTime.utc_now(:second)
    }

    cleared =
      if keep_hold?,
        do: %{takeover_id: nil},
        else: %{takeover_id: nil, held_at: nil, held_transition: nil, held_entry: nil}

    Multi.new()
    |> Multi.update(:takeover, fn _ ->
      Takeover.back_changeset(Repo.get!(Takeover, locked.takeover_id), attrs)
    end)
    |> Multi.update(:ticket, Ticket.takeover_changeset(locked, cleared))
    |> Events.log(:handed_back_event, "ticket.handed_back", actor, %{
      ticket_id: locked.id,
      payload:
        %{
          "from" => locked.state,
          "to" => to,
          "via" => attrs.back_via,
          "note" => attrs.note,
          "head" => pushed.head,
          "commits" => pushed.commits,
          "version_id" => pushed.version_id
        }
        |> put_workflow_skipped(skipped)
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: cleared}} -> {:ok, cleared}
      {:error, _step, %Ecto.Changeset{} = changeset, _changes} -> {:error, {:invalid, changeset}}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  # A workflow change prepared for the hand-back and left for later says why.
  defp put_workflow_skipped(payload, nil), do: payload
  defp put_workflow_skipped(payload, why), do: Map.put(payload, "workflow_not_applied", why)

  defp move_back(%Ticket{} = cleared, %Ticket{state: state}, to, actor, opts) when to == state do
    cond do
      cleared.held_at == nil -> retry(cleared, actor, start: opts[:start])
      opts[:start] != nil -> {:error, {:start, :held, []}}
      # Passing `true` here is an equivalent mutant: a ticket handed back was taken over, a
      # take-over is a start, and `check_waits/3` lets a started ticket go whatever it waits on. The
      # `false` says so, that a reader sees a hand-back is never refused for waiting.
      true -> release_hold(cleared, actor, false)
    end
  end

  defp move_back(%Ticket{} = cleared, _locked, to, actor, opts),
    do: choose(cleared, actor, to, start: opts[:start])

  # -- keeping a job's work after the branch moved ---------------------------------------------

  @doc """
  The ticket's current moved-branch stop: the payload of its latest `ticket.stuck` when the ticket
  is stuck and that event's cause is `branch_moved` (`job_id`, `outcome`, `lease`, `kept`, `head`,
  `arrived`, `pushers`), else nil. What the pages and the queue draw the three ways out from, and
  what `keep_work/4` checks a press against.
  """
  @spec branch_moved_stop(Ticket.t()) :: map() | nil
  def branch_moved_stop(%Ticket{status: :stuck} = ticket) do
    case latest_stick(ticket) do
      %{"cause" => "branch_moved"} = payload -> payload
      _other -> nil
    end
  end

  def branch_moved_stop(%Ticket{}), do: nil

  @doc """
  The ticket's current refused-change stop: the payload of its latest `ticket.stuck` when the ticket
  is stuck and that event's cause is `workflow_refused` (`commit`, `code`, `why`, `secret`,
  `stays_on` and, from a job's end, `job_id` and `outcome`), else nil
  (`docs/design/own-workflow.md` § A change that cannot be applied).
  """
  @spec workflow_refused_stop(Ticket.t()) :: map() | nil
  def workflow_refused_stop(%Ticket{status: :stuck} = ticket) do
    case latest_stick(ticket) do
      %{"cause" => "workflow_refused"} = payload -> payload
      _other -> nil
    end
  end

  def workflow_refused_stop(%Ticket{}), do: nil

  @doc """
  Keeps the work of the job a moved-branch stop names (`docs/design/outside-work.md` § Keeping the
  job's work): the commit the worker kept at `refs/forge/kept/<job id>` is merged onto the head the
  branch has now, and the ticket carries on as the job's own outcome would have.

  **Git first, then the record.** With the kept commit already an ancestor of the head nothing is
  merged; otherwise the head and the kept commit are merged in memory (`Merge.merge_tree/3`), one
  merge commit is made (parents head, kept) and pushed by the platform's own push with a lease on
  the head that was read — the update step's pattern. A clash is `{:kept_work_conflicts, paths}`
  and a push the platform could not make (the branch moved again, or a hook refused) `:keep_push_failed`; both leave the ticket stuck and
  write nothing. **Then one transaction**: a `changeset` version at the new head authored by
  whoever kept it, the base following, `ticket.work_kept`, and then `put_after_job/4` with the
  job's declared outcome when the run had one (a held or taken-over ticket defers the transition
  as any hold does) — otherwise the state runs again, as `retry/3` runs it. **That move is a
  person's, so it is checked against its road** (`put_road/5`, ticket 91) and may be refused
  `{:missing_input, needs}`; that comes after the merge commit was pushed, which stays on the
  branch with no changeset recorded, and a second press merges nothing.

  `job_id` must be the job the ticket's latest stop names and the ticket must still be stuck for
  it, so a press on a stop since left (by *Run again*, by keeping, by a hand-back) is
  `{:error, :stale_stop}` and does nothing. A stop with no kept commit is `{:error, :nothing_kept}`.
  Options: `:via`, `:allow` (asked first, so a refused actor merges nothing, and again in the
  transaction).
  """
  @spec keep_work(Ticket.t(), term(), String.t(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def keep_work(%Ticket{id: id}, who, job_id, opts \\ []) do
    actor = actor(who)
    allow = Keyword.get(opts, :allow, fn -> :ok end)

    with {:ok, :allowed} <- allowed(allow),
         %Ticket{} = fresh <- Repo.get(Ticket, id) || {:error, :not_found},
         {:ok, stop} <- stop_for(fresh, job_id),
         {:ok, kept} <- kept_commit(fresh, stop, job_id),
         {:ok, merged} <- merge_kept(fresh, kept, job_id) do
      # The kept work may carry a workflow change, which applies as a job's end applies it.
      own = own_change(fresh, merged.to)
      record_kept(fresh, {actor, allow, via(opts, actor)}, {stop, job_id, merged, own})
    end
  end

  # The record, once the git work is done: one transaction that re-reads the stop under the lock.
  defp record_kept(%Ticket{id: id} = fresh, {actor, allow, via}, {stop, job_id, merged, own}) do
    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_stuck(repo, id) end)
    |> Multi.run(:allowed, fn _repo, _changes -> allowed(allow) end)
    |> Multi.run(:still, fn _repo, %{locked: locked} ->
      if match?(%{"job_id" => ^job_id}, branch_moved_stop(locked)),
        do: {:ok, :still},
        else: {:error, :stale_stop}
    end)
    |> Multi.merge(fn %{locked: locked} ->
      put_kept(locked, actor, stop, job_id, {merged, own}, via)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        after_keep(changes, fresh)

      {:error, :locked, {:not_stuck, _status}, _changes} ->
        {:error, :stale_stop}

      {:error, step, reason, _changes}
      when step in [:locked, :allowed, :still, :retryable, :road, :figures, :cap] ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  defp stop_for(%Ticket{status: :stuck} = ticket, job_id) do
    case branch_moved_stop(ticket) do
      %{"job_id" => ^job_id} = stop -> {:ok, stop}
      _stale -> {:error, :stale_stop}
    end
  end

  defp stop_for(%Ticket{}, _job_id), do: {:error, :stale_stop}

  # The commit the job's token pushed to its own ref, read from the repository and not from the
  # event: the event says where the worker meant to keep it, the ref says it is there.
  defp kept_commit(%Ticket{} = ticket, %{"kept" => kept}, job_id) when is_binary(kept) do
    repo = ticket |> Tickets.project_of() |> Forge.Projects.repo_path()

    case Forge.Git.resolve(repo, "refs/forge/kept/" <> job_id) do
      {:ok, sha} -> {:ok, sha}
      {:error, _gone} -> {:error, :nothing_kept}
    end
  end

  defp kept_commit(_ticket, _stop, _job_id), do: {:error, :nothing_kept}

  defp merge_kept(%Ticket{} = ticket, kept, job_id) do
    repo = ticket |> Tickets.project_of() |> Forge.Projects.repo_path()
    ref = "refs/heads/" <> ticket.branch

    with {:ok, head} <- Forge.Git.resolve(repo, ref) do
      if Forge.Git.ancestor?(repo, kept, head) do
        {:ok, %{repo: repo, from: head, to: head, kept: kept, merged: false}}
      else
        merge_kept_onto(repo, ref, head, kept, job_id)
      end
    end
  end

  defp merge_kept_onto(repo, ref, head, kept, job_id) do
    message =
      "Keep the work of job #{job_id} on #{String.replace_prefix(ref, "refs/heads/", "")}\n"

    with {:ok, tree} <- merge_tree_result(Merge.merge_tree(repo, head, kept)),
         {:ok, sha} <- Merge.commit_tree(repo, tree, [head, kept], message, nil),
         :ok <- push_kept(repo, ref, sha, head) do
      {:ok, %{repo: repo, from: head, to: sha, kept: kept, merged: true}}
    end
  end

  defp merge_tree_result({:ok, tree}), do: {:ok, tree}
  defp merge_tree_result({:conflict, paths}), do: {:error, {:kept_work_conflicts, paths}}
  defp merge_tree_result({:error, reason}), do: {:error, {:merge_failed, reason}}

  defp push_kept(repo, ref, sha, head) do
    case Forge.Git.push_internal(repo, "#{sha}:#{ref}", lease: {ref, head}) do
      :ok -> :ok
      {:error, _refused} -> {:error, :keep_push_failed}
    end
  end

  defp put_kept(%Ticket{} = locked, actor, stop, job_id, {merged, own}, via) do
    job = Repo.get!(Job, job_id)
    outcome = stop["outcome"]

    Multi.new()
    |> Artifacts.put_changeset(:changeset, locked.id, actor, merged.to)
    |> Jobs.put_base(locked, merged.repo, merged.to)
    |> Events.log(:kept_event, "ticket.work_kept", actor, %{
      ticket_id: locked.id,
      payload: %{
        "job_id" => job_id,
        "kept" => merged.kept,
        "from" => merged.from,
        "to" => merged.to,
        "merged" => merged.merged,
        "via" => via
      }
    })
    # **The ticket the next step reads is the one whose base moved**: a job made next is handed a
    # `changeset` diffed from `base_commit` of the struct it is built from, and `put_base/5` above
    # wrote the new base to the row only (`Forge.Jobs` does the same with `moved_base/2`).
    |> Multi.merge(fn changes ->
      put_kept_own(base_moved(locked, changes[:base]), own, actor, job, outcome)
    end)
  end

  # The change the kept work carried, applied before what follows it is chosen, or the ticket stuck on it.
  defp put_kept_own(%Ticket{} = ticket, own, actor, job, outcome) do
    cond do
      is_nil(own) or not own_current?(ticket, own) ->
        put_kept_next(ticket, actor, job, outcome)

      match?({:apply, _}, own) ->
        {:apply, prepared} = own

        Multi.new()
        |> put_repin(ticket, prepared, actor, job.id)
        |> Multi.merge(fn %{repin: repinned} -> put_kept_next(repinned, actor, job, outcome) end)

      true ->
        {:refuse, refusal} = own

        facts =
          OwnWorkflow.stop_facts(refusal, ticket, %{"job_id" => job.id, "outcome" => outcome})

        put_stuck(Multi.new(), ticket, OwnWorkflow.reason(refusal), {:workflow_refused, facts})
    end
  end

  @doc false
  @spec base_moved(Ticket.t(), Ticket.t() | nil) :: Ticket.t()
  def base_moved(%Ticket{} = ticket, nil), do: ticket

  def base_moved(%Ticket{} = ticket, %Ticket{base_commit: base}),
    do: %{ticket | base_commit: base}

  @doc """
  Adds to `multi` what a chat's merge into the ticket does to the workflow
  (`docs/design/own-workflow.md` § A chat merges into the ticket): applies `own`, the change read at
  the new head (`own_change/2`), by the person's name, or sticks the ticket on it — in the state it is
  in, with no job and no outcome to defer. A change applied to a ticket stuck on an earlier refusal ends
  that stop (`put_unstick_applied/4`). Nothing when there is no change, or when the switch or the pin
  is no longer what it was read against.
  """
  @spec put_own_merge(Multi.t(), Ticket.t(), nil | OwnWorkflow.result(), Forge.Actor.t()) ::
          Multi.t()
  def put_own_merge(multi, %Ticket{} = locked, own, actor) do
    cond do
      is_nil(own) or not own_current?(locked, own) ->
        multi

      match?({:apply, _}, own) ->
        {:apply, prepared} = own

        multi
        |> put_repin(locked, prepared, actor)
        |> Multi.merge(fn %{repin: repinned} ->
          put_unstick_applied(Multi.new(), locked, repinned, actor)
        end)

      true ->
        {:refuse, refusal} = own
        facts = OwnWorkflow.stop_facts(refusal, locked)
        put_stuck(multi, locked, OwnWorkflow.reason(refusal), {:workflow_refused, facts})
    end
  end

  # What follows a kept job's work: its own outcome, as `put_after_job/4` takes it from an active
  # ticket, or — a run with no outcome — the state again. `put_after_job/4` and `put_retry/3` each
  # write the ticket row themselves.
  defp put_kept_next(%Ticket{} = ticket, actor, job, outcome) when is_binary(outcome) do
    active = %{ticket | status: :active, pending_transition: nil}

    Multi.new()
    |> Tickets.put_progress(:unstuck, ticket, %{
      state: ticket.state,
      status: :active,
      usage: ticket.usage,
      pending_transition: nil
    })
    |> Events.log(:unstuck_event, "ticket.unstuck", actor, %{
      ticket_id: ticket.id,
      payload: %{"reason" => "the job's work was kept"}
    })
    |> put_after_job(active, job, outcome)
  end

  defp put_kept_next(%Ticket{} = ticket, actor, _job, _no_outcome),
    do: put_retry(ticket, actor, [])

  defp after_keep(changes, %Ticket{} = before) do
    moved = changes[:ticket] || changes[:unstuck] || Repo.get!(Ticket, before.id)
    MergeQueue.kick(moved.project_id)
    Events.notify(moved.id)

    if Map.has_key?(changes, :unstuck),
      do: {:ok, entered(changes.unstuck, moved)},
      else: {:ok, moved}
  end

  # -- running a state again ------------------------------------------------------------------

  @doc """
  Runs the ticket's current state again: the next attempt of its job, or its commands again, with
  the arrival the last attempt had. Clears a pending approval, whose documents are about to be
  replaced, and unsticks the ticket. Takes no transition, so no `max` counts it
  (`workflow-grammar-v1.md` § Running a state again).

  Refused, with why, on a ticket that is done, in a state no job runs in, or with a job still live
  in its state — `retryable/1` is the same check, for a surface deciding whether to offer it.

  Options:

  - `:note` — what the person says about why, carried as the new attempt's arrival comment after
    any rejection note (`job-prompt.md` § How the job arrived) and recorded with the decision
    (`ticket_restarts`). At most 4,000 characters.
  - `:raise` — weighted tokens to add to the ticket's cap with this run (`ticket_cap_raises`),
    a number or what `ForgeCore.Usage.parse/1` reads. An agent state is refused when the ticket has
    nothing left unless the raise covers the state's budget; with something left but less than the
    state's budget the run is lowered to what is left, unless raised. A raise that nothing needs is
    refused.
  - `:allow` — a zero-arity function, called inside the transaction straight after the ticket is
    locked, returning `:ok` or `{:error, reason}`: the guard of the act (`Forge.Operator`), made in
    the transaction it guards (`identity.md`). Absent, nothing is asked.
  - `:start` — how the attempt begins: `auto`, `resume`, `compact` or `fresh` (`Forge.Jobs.Start`).
    **It opens on fresh**, which is what running a state again has always done; a person who wants
    the session carried on says so. A carry is refused with `{:start, :nothing_to_carry, allowed}`
    when the previous attempt kept no session, and any choice for a state that runs no agent with
    `{:start, :not_an_agent_state, []}`.

  **The ticket is locked and everything is read from the locked row**: the state, the live jobs
  and the cap. A struct read before the lock may be stale.
  """
  @spec retry(Ticket.t(), Forge.Actor.t() | String.t(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def retry(%Ticket{id: ticket_id}, who, opts \\ []) do
    actor = actor(who)
    allow = Keyword.get(opts, :allow, fn -> :ok end)

    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_open(repo, ticket_id, :not_retryable) end)
    |> Multi.run(:allowed, fn _repo, _changes -> allowed(allow) end)
    |> Multi.merge(fn %{locked: locked} -> put_retry(locked, actor, opts) end)
    |> Repo.transaction()
    |> finish_act([:locked, :allowed, :retryable, :road, :figures, :cap, :start_choice])
  end

  # The guard of an act, asked inside its transaction (`Forge.Operator`): `:ok` or the refusal.
  # A hand-back to a step other than the one the ticket rests in is a transition (`choose/3`), which
  # approves the edge's documents or jumps: the caller's `:allow_move` is asked for that, against the
  # state under the lock and not the one the caller read.
  defp allowed_move(opts, to, %Ticket{state: state}) when to != state do
    allowed(Keyword.get(opts, :allow_move, fn -> :ok end))
  end

  defp allowed_move(_opts, _to, _locked), do: {:ok, :allowed}

  defp allowed(allow) do
    case allow.() do
      :ok -> {:ok, :allowed}
      {:error, _reason} = refused -> refused
    end
  end

  # The act's own errors are the person's and come back as they are; anything else failing is a
  # step of the transaction, named.
  defp finish_act(result, own) do
    case result do
      {:ok, %{ticket: ticket}} ->
        Events.notify(ticket.id)
        {:ok, ticket}

      {:error, step, reason, _changes} ->
        if step in own, do: {:error, reason}, else: {:error, {step, reason}}
    end
  end

  defp put_retry(%Ticket{} = locked, actor, opts) do
    # Read while the ticket is still stuck: a run again after a refused change is told why
    # (`docs/design/own-workflow.md` § Running the state again).
    refused = workflow_refused_stop(locked)
    workflow = Tickets.workflow(locked)
    left = Spend.ticket_remaining(locked, workflow)
    need = Extensions.restart_need(workflow, locked.state)

    Multi.new()
    |> Multi.run(:retryable, fn _repo, _changes ->
      with :ok <- retryable(locked, workflow), do: {:ok, :retryable}
    end)
    |> put_road(locked, workflow, locked.state, actor)
    |> Multi.run(:start_choice, fn repo, _changes ->
      run_again_choice(repo, locked, workflow, opts[:start])
    end)
    |> Multi.run(:figures, fn _repo, _changes ->
      Extensions.parse_restart(%{note: opts[:note], raise: opts[:raise]})
    end)
    |> Multi.run(:cap, fn _repo, %{figures: figures} ->
      Extensions.check_cap(need, left, figures.raise, left == 0)
    end)
    |> Multi.insert(:restart, fn %{figures: figures} ->
      Restart.changeset(
        %Restart{},
        Map.merge(Actor.columns(actor), %{
          ticket_id: locked.id,
          state: locked.state,
          note: figures.note
        })
      )
    end)
    |> put_cap_raise(locked, workflow, actor, :restart_id, :restart)
    |> Multi.update(:ticket, fn changes ->
      Ticket.progress_changeset(locked, %{
        state: locked.state,
        status: :active,
        usage: locked.usage,
        cap_raise: locked.cap_raise + (changes.cap || 0),
        pending_transition: nil,
        held_transition: nil
      })
    end)
    |> Events.log(:retry_event, "ticket.retried", actor, fn %{restart: restart} = changes ->
      %{
        ticket_id: locked.id,
        payload:
          put_start_word(
            %{"state" => locked.state, "note" => restart.note, "restart_id" => restart.id},
            changes.start_choice
          )
      }
    end)
    |> Multi.merge(fn %{ticket: ticket, restart: restart, start_choice: choice} ->
      put_entry(
        Multi.new(),
        ticket,
        workflow,
        ticket.state,
        refused_arrival(again(ticket, restart.note), refused, ticket),
        false,
        restart_id: restart.id,
        start: Start.person_request(choice, Start.request(:fresh, :person), actor)
      )
    end)
  end

  # The arrival the run again is told, with the refused change added when the stop was one — and an
  # earlier run's copy of one removed, which the arrival it was read from carries on.
  defp refused_arrival(nil, nil, _ticket), do: nil
  defp refused_arrival(entered, nil, _ticket), do: Map.delete(entered, "workflow_refused")

  defp refused_arrival(entered, stop, %Ticket{state: state}) do
    (entered || %{"from" => state, "by" => "person", "comment" => nil})
    |> Map.put("workflow_refused", Map.take(stop, ["commit", "why", "stays_on"]))
  end

  # What a person asked of how a state run again begins, read under the lock: the word, and that a
  # carry is something there is to carry (`Forge.Jobs.Start.check/5`, the rule the form is drawn
  # from). Any word for a state that starts no agent is refused: there is no session there.
  defp run_again_choice(repo, %Ticket{id: id, state: state}, workflow, raw) do
    case Start.parse(raw, :again) do
      {:ok, nil} -> {:ok, nil}
      {:ok, choice} -> checked_start(repo, id, workflow, state, choice, :again)
      {:error, _refusal} = refused -> refused
    end
  end

  # The raise a person made with the act, as its own record: who, the cap before and after as the
  # numbers they were, and the extension or restart it came with (`ticket_cap_raises`), and the
  # event that says so. Adds nothing when there is none. The amount is `:cap`'s, which the ticket's
  # own column reads.
  defp put_cap_raise(multi, %Ticket{} = locked, workflow, actor, origin_key, origin) do
    Multi.merge(multi, fn
      %{cap: nil} ->
        Multi.new()

      %{cap: raise} = changes ->
        from = Spend.ticket_cap(locked, workflow)

        Multi.new()
        |> Multi.insert(
          :cap_raise,
          CapRaise.changeset(
            %CapRaise{},
            actor
            |> Forge.Actor.columns()
            |> Map.merge(%{ticket_id: locked.id, from_tokens: from, to_tokens: from + raise})
            |> Map.put(origin_key, Map.fetch!(changes, origin).id)
          )
        )
        |> Events.log(:cap_event, "ticket.cap_raised", actor, fn %{cap_raise: record} ->
          %{
            ticket_id: locked.id,
            payload: %{
              "from" => record.from_tokens,
              "to" => record.to_tokens,
              "raise_id" => record.id,
              origin_payload_key(origin_key) => Map.fetch!(changes, origin).id
            }
          }
        end)
    end)
  end

  defp origin_payload_key(:restart_id), do: "restart_id"
  defp origin_payload_key(:extension_id), do: "extension_id"

  @doc """
  Reopens the job that ran out of budget, with what a person gives it (`workflow-grammar-v1.md`
  § Extending a job): the same job row and attempt goes back to `pending` and runs once more on
  its own session, on the tokens and turns given — *on top of* what it has used, never a new total
  — and a note it reads first. Its `spec` is not touched; the figures are an `Extension` record
  and the run reads them in place of the spec's (`Forge.Jobs` builds its budget from them at assignment). Takes no transition,
  so no `max` counts it; clears a pending approval and unsticks the ticket, as running a state
  again does.

  `attrs` are the form's fields: `tokens`, `turns`, `note` and `raise` (`Forge.Jobs.Extensions.parse/2`).
  The cap: tokens past what the ticket has left are refused unless `raise` covers the shortfall,
  and a raise nothing needs is refused; a refusal writes nothing.

  **One transaction, in the order `cancel/2` locks in**: the ticket row, then `allow` — the guard of
  the act, a zero-arity function returning `:ok` or `{:error, reason}`, so that what is checked
  is what is acted on (`identity.md`) — then the job row. What is then checked is
  `Forge.Jobs.Extensions.extendable/3`'s, on the locked rows, and is also what the offer is drawn
  from. The job named has to be the ticket's: another ticket's, or an unknown id, is `:not_found`.
  """
  @spec extend(Ticket.t(), String.t(), Forge.Actor.t() | String.t(), map(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def extend(%Ticket{id: ticket_id}, job_id, who, attrs, opts \\ []) do
    actor = actor(who)
    allow = Keyword.get(opts, :allow, fn -> :ok end)

    Multi.new()
    |> Multi.run(:locked, fn repo, _changes -> lock_open(repo, ticket_id, :not_extendable) end)
    |> Multi.run(:allowed, fn _repo, _changes -> allowed(allow) end)
    |> Multi.run(:job, fn repo, %{locked: locked} -> lock_job(repo, locked, job_id) end)
    |> Multi.merge(fn %{locked: locked, job: job} ->
      put_extension(locked, job, actor, attrs, opts[:start])
    end)
    |> Repo.transaction()
    |> finish_act([:locked, :allowed, :job, :extendable, :figures, :cap, :start_choice])
  end

  # The job, locked, if it is this ticket's. Another ticket's job is not found, whatever the
  # request said about the ticket it belongs to.
  defp lock_job(repo, %Ticket{id: ticket_id}, job_id) do
    with {:ok, id} <- Ecto.UUID.cast(job_id),
         %Job{} = job <-
           repo.one(
             from(j in Job, where: j.id == ^id and j.ticket_id == ^ticket_id, lock: "FOR UPDATE")
           ) do
      {:ok, job}
    else
      _unknown -> {:error, :not_found}
    end
  end

  defp put_extension(%Ticket{} = locked, %Job{} = job, actor, attrs, start) do
    case Tickets.parsed_workflow(locked) do
      {:ok, workflow} ->
        put_extension(locked, job, actor, attrs, start, workflow)

      {:error, _errors} ->
        Multi.error(Multi.new(), :extendable, {:not_extendable, :workflow_broken})
    end
  end

  defp put_extension(%Ticket{} = locked, %Job{} = job, actor, attrs, start, workflow) do
    bounded = ForgeCore.Harness.bounds_turns?(job.harness)
    left = Spend.ticket_remaining(locked, workflow)

    Multi.new()
    |> Multi.run(:extendable, fn _repo, _changes ->
      with :ok <- Extensions.extendable(locked, job, workflow), do: {:ok, :extendable}
    end)
    |> Multi.run(:start_choice, fn _repo, _changes -> Extensions.start_choice(start) end)
    |> Multi.run(:figures, fn _repo, _changes -> Extensions.parse(attrs, bounded) end)
    |> Multi.run(:cap, fn _repo, %{figures: figures} ->
      Extensions.check_cap(figures.tokens, left, figures.raise, true)
    end)
    |> Multi.run(:decision, fn repo, %{start_choice: choice} ->
      Extensions.decide_start(repo, job, choice, actor)
    end)
    |> Multi.insert(:extension, fn %{figures: figures, decision: decision} ->
      attrs = extension_attrs(figures, locked, job, actor)
      Extension.changeset(%Extension{}, Map.merge(attrs, Start.extension_columns(decision)))
    end)
    |> put_cap_raise(locked, workflow, actor, :extension_id, :extension)
    # `finished → pending`, the one move a finished job makes: what the stop wrote is cleared, so
    # the row says how the job ends *now* once the reopened run finishes, and what it used, its
    # turns and its session stay (`data-model.md` § job).
    |> Multi.update(
      :reopened,
      Job.progress_changeset(job, %{
        status: :pending,
        outcome: nil,
        declared_outcome: nil,
        exhausted: nil,
        finished_at: nil,
        worker_id: nil
      })
    )
    |> Multi.update(:ticket, fn changes ->
      Ticket.progress_changeset(locked, %{
        state: locked.state,
        status: :active,
        usage: locked.usage,
        cap_raise: locked.cap_raise + (changes.cap || 0),
        pending_transition: nil,
        held_transition: nil
      })
    end)
    |> Events.log(:extended_event, "job.extended", actor, fn %{extension: extension} = changes ->
      %{
        ticket_id: locked.id,
        job_id: job.id,
        payload: put_start_word(extended_payload(extension), changes.start_choice)
      }
    end)
  end

  # What the record keeps: who, the figures, and the stop it extended (`data-model.md`
  # § job_extension), read from the locked job.
  defp extension_attrs(figures, %Ticket{} = locked, %Job{} = job, actor) do
    actor
    |> Forge.Actor.columns()
    |> Map.merge(%{
      job_id: job.id,
      ticket_id: locked.id,
      tokens: figures.tokens,
      turns: figures.turns,
      # What the extended run is actually allowed: the box, or the job's own limit where it was
      # left empty, so no row records "nothing" for a run that had a limit.
      timeout_ms: figures.timeout || Jobs.own_timeout_ms(job),
      note: figures.note,
      exhausted: job.exhausted,
      stopped_at: job.finished_at,
      usage_before: job.usage,
      turns_before: job.turns,
      runs_before: Repo.aggregate(from(r in Jobs.Run, where: r.job_id == ^job.id), :count)
    })
  end

  defp extended_payload(%Extension{} = extension) do
    %{
      "extension_id" => extension.id,
      "tokens" => extension.tokens,
      "turns" => extension.turns,
      "timeout_ms" => extension.timeout_ms,
      "note" => extension.note,
      "exhausted" => extension.exhausted && Atom.to_string(extension.exhausted),
      "stopped_at" => extension.stopped_at,
      "usage_before" => extension.usage_before
    }
  end

  @doc """
  Re-pins the ticket's workflow to the project's default branch as it is now: its definition, its
  prompts and its command scripts are read from the new commit for every job made after this one.
  The branch, its base and everything already written stay as they were. What is read is the
  ticket's own type's file, so a ticket never changes type by being re-pinned; a type whose file
  is gone refuses (`docs/design/ticket-types.md` § Pinning and re-pinning).

  **What it is for** is a ticket that cannot pass a state because of a file no job on it may edit
  — a command script is read at the pin, never from the branch (`docs/design/commands.md` § The
  shape). The fix lands on the default branch; without this, the ticket kept failing on the old
  script for ever. Re-pinning is a person's act because it changes what "the build passed" means
  for this ticket, which is exactly what no job may do. **The one exception is the engine's own**:
  an update step re-pins the ticket at the commit it brought the branch up to (`update_now/3`,
  `docs/design/workflow-grammar-v1.md` § Pinning), and records it as the engine's.

  Refused while a job for the state is live — it was made from the old pin, and would run on it
  — while an approval is pending, whose transition the new workflow may not have, when the new
  workflow has no state the ticket is in, and when there is nothing new to pin.
  """
  @spec repin(Ticket.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def repin(%Ticket{} = ticket, user_id) do
    with {:ok, prepared} <- repin_read(ticket) do
      actor = actor(user_id)

      Multi.new()
      |> Multi.run(:open, fn repo, _changes -> lock_open(repo, ticket.id, :not_repinnable) end)
      |> Multi.run(:repinnable, fn _repo, %{open: open} -> repinnable(open, prepared) end)
      |> Multi.merge(fn %{open: open} -> put_repin_unstick(open, prepared, actor) end)
      |> Repo.transaction()
      |> case do
        {:ok, changes} ->
          moved = moved(changes, ticket)
          Events.notify(moved.id)
          {:ok, entered(ticket, moved)}

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    end
  end

  defp put_repin_unstick(open, prepared, actor) do
    Multi.new()
    |> put_repin(open, prepared, actor)
    |> Multi.merge(fn %{repin: repinned} ->
      put_unstick_applied(Multi.new(), open, repinned, actor)
    end)
  end

  # What a person's Re-pin reads: the default branch's workflow as it is now — or, **while the ticket's
  # switch is on, the ticket's own branch** (`docs/design/own-workflow.md` § When a change is read),
  # never the default branch, so a Re-pin does not throw away the ticket's own changes. A refusal of
  # a change is shown on the act and does not stick the ticket.
  defp repin_read(%Ticket{workflow_edits: true} = ticket) do
    case OwnWorkflow.prepare(ticket) do
      :none -> {:error, :already_pinned}
      {:apply, prepared} -> {:ok, prepared}
      {:refuse, refusal} -> {:error, {:workflow_refused, refusal}}
    end
  end

  defp repin_read(%Ticket{} = ticket),
    do: Tickets.prepare_repin(Forge.Projects.get!(ticket.project_id), ticket)

  # The update and its event, shared by a person's re-pin and an update step's
  # (`docs/design/workflow-grammar-v1.md` § Pinning). Keyed `:repin`, not `:ticket`: the step takes
  # its edge out in the same transaction and `put_transition` and `put_stuck` write `:ticket`.
  #
  # **A pin read from the ticket's own branch** (`Forge.OwnWorkflow`) is written with where it was read
  # from and the secrets baseline, its commit is kept reachable once the row is written, and its event
  # says the branch. `job_id` is the job whose end applied it, nil for a person's, a merge's or the
  # engine's.
  defp put_repin(multi, %Ticket{} = open, prepared, actor, job_id \\ nil) do
    multi
    |> Multi.update(
      :repin,
      Ticket.repin_changeset(
        open,
        Map.merge(
          %{workflow: prepared.yaml_map, workflow_commit: prepared.base},
          OwnWorkflow.columns(prepared)
        )
      )
    )
    |> Multi.run(:workflow_ref, fn _repo, %{repin: repinned} ->
      with :ok <- OwnWorkflow.pin(repinned, prepared), do: {:ok, :kept}
    end)
    |> Events.log(:repin_event, "ticket.repinned", actor, %{
      ticket_id: open.id,
      job_id: job_id,
      payload: repin_event_payload(open, prepared)
    })
  end

  defp repin_event_payload(%Ticket{} = open, %{source: :branch} = prepared),
    do: %{
      "from" => open.workflow_commit,
      "to" => prepared.base,
      "branch" => open.branch
    }

  defp repin_event_payload(%Ticket{} = open, prepared),
    do: %{"from" => open.workflow_commit, "to" => prepared.base}

  # **Unsticking** (`docs/design/own-workflow.md` § Unsticking): a change that applies to a ticket whose
  # latest stick was a refused change ends the stop. With the job and the outcome the stop kept, the
  # edge the job's end deferred is chosen now, on the workflow the change brought; without one (a
  # chat's merge, a hand-back), a state that runs no job — a human state, a chat step — is waiting for
  # a person and goes back to `active`, and any other stays stuck with the notice gone, offering
  # Run again and its edges.
  defp put_unstick_applied(multi, %Ticket{status: :stuck} = open, %Ticket{} = repinned, actor) do
    case workflow_refused_stop(open) do
      nil -> multi
      stop -> put_unstick_refused(multi, repinned, stop, actor)
    end
  end

  defp put_unstick_applied(multi, _open, _repinned, _actor), do: multi

  defp put_unstick_refused(multi, %Ticket{} = repinned, stop, actor) do
    workflow = Tickets.workflow(repinned)

    cond do
      job = deferred_job(stop, repinned) ->
        multi
        |> put_active(repinned, actor)
        |> Multi.merge(fn %{unstuck: active} ->
          put_after_job(Multi.new(), active, job, stop["outcome"])
        end)

      waits_for_person?(workflow, repinned.state) ->
        put_active(multi, repinned, actor)

      true ->
        put_stuck(
          multi,
          repinned,
          "its workflow change was applied; run the step again or choose a way on"
        )
    end
  end

  # The job whose end a refused change deferred, when it is still this state's.
  defp deferred_job(%{"job_id" => job_id, "outcome" => outcome}, %Ticket{state: state})
       when is_binary(job_id) and is_binary(outcome) do
    case Repo.get(Job, job_id) do
      %Job{state: ^state} = job -> job
      _gone_or_another_states -> nil
    end
  end

  defp deferred_job(_stop, _ticket), do: nil

  # A state no job of its own is running in: a human state, or a chat step.
  defp waits_for_person?(%Workflow{} = workflow, name) do
    case Workflow.state(workflow, name) do
      nil -> false
      %State{} = state -> not State.runs?(state) or State.chat?(state)
    end
  end

  defp put_active(multi, %Ticket{} = ticket, actor) do
    multi
    |> Multi.update(
      :unstuck,
      Ticket.progress_changeset(ticket, %{
        state: ticket.state,
        status: :active,
        usage: ticket.usage,
        pending_transition: nil
      })
    )
    |> Events.log(:unstuck_event, "ticket.unstuck", actor, %{
      ticket_id: ticket.id,
      payload: %{"reason" => "its workflow change was applied"}
    })
  end

  # A Re-pin writes what it read, so it is made only on the switch and the pin it read them under:
  # a change prepared from the branch needs the switch still on and the pin it was prepared against,
  # a read of the default branch needs the switch still off (`Forge.OwnWorkflow` moduledoc).
  defp repin_current?(%Ticket{} = open, %{source: _branch_or_default, against: against}),
    do: open.workflow_edits and open.workflow_commit == against

  defp repin_current?(%Ticket{} = open, _prepared_from_the_default_branch),
    do: not open.workflow_edits

  defp repinnable(%Ticket{} = ticket, %{base: base, workflow: workflow} = prepared) do
    cond do
      not repin_current?(ticket, prepared) ->
        {:error, :stale_repin}

      ticket.workflow_commit == base ->
        {:error, :already_pinned}

      is_map(ticket.pending_transition) ->
        {:error, :pending_approval}

      Workflow.state(workflow, ticket.state) == nil ->
        {:error, {:no_state, ticket.state}}

      true ->
        with :ok <- not_queued(ticket),
             :ok <- not_updating_by_pin(ticket),
             :ok <- no_live_job(ticket),
             do: {:ok, :repinnable}
    end
  end

  @doc "Whether `retry/2` would run the ticket's state again, for a surface deciding to offer it."
  @spec retryable?(Ticket.t()) :: boolean()
  def retryable?(%Ticket{} = ticket), do: retryable(ticket, Tickets.workflow(ticket)) == :ok

  defp retryable(%Ticket{status: status}, _workflow) when not Ticket.open?(status),
    do: {:error, {:not_retryable, status}}

  defp retryable(%Ticket{} = ticket, workflow) do
    case Workflow.state(workflow, ticket.state) do
      # A chat step is never run again as a job: a message carries its conversation on, and a new visit
      # comes only from the workflow's own edges.
      %State{chat: true} -> {:error, {:no_job_in, ticket.state}}
      %State{prompt: prompt} when is_binary(prompt) -> queued_or_live(ticket)
      %State{invoke: [_ | _]} -> queued_or_live(ticket)
      _human_or_missing -> {:error, {:no_job_in, ticket.state}}
    end
  end

  # **A Run again that waits on a hold is a job that is going to be live**: it writes `held_entry`
  # with its `restart_id` and makes no job until the release, so a second one would write another
  # restart record and overwrite the first one's note (criterion 20 of ticket 58: only one takes
  # effect). Refused as a live job is. Only an entry a Run again wrote: *Stop now* leaves an entry
  # with no `restart_id` key, and a move made by hand on a hold leaves one for the state the ticket
  # now rests in with the key nil (`put_entry/7`); Run again over those is what it was, and replaces
  # the entry, carrying its note to the release.
  defp queued_or_live(%Ticket{held_entry: %{"state" => state, "restart_id" => restart}} = ticket)
       when state == ticket.state and not is_nil(restart),
       do: {:error, {:job_live, state}}

  defp queued_or_live(ticket), do: with(:ok <- not_queued(ticket), do: no_live_job(ticket))

  # How the last attempt of this state arrived, so the next is told the same: the comment a tester
  # sent a build back with is still what the job has to act on (`job-prompt.md` § How the job
  # arrived). Nil when no attempt ran here, which is how a ticket's first state arrives anyway.
  #
  # With a rejection made since that attempt, the arrival carries the transition's own comment and
  # that rejection's note, and no other: running a state again after rejecting what it wrote is how
  # the note reaches the job that writes it again, and every older note was for an attempt that has
  # since acted on it. The own comment is read from the transition's event, which records it
  # without any note (`put_transition/7`), so a note an earlier attempt was handed — and every run
  # again since has copied — is never in it. With none, the attempt is told exactly what the last
  # one was, note included: a run that failed has not acted on it.
  defp again(ticket) do
    case {arrival(ticket), rejection_note(ticket)} do
      {nil, nil} ->
        nil

      {entered, nil} ->
        entered

      # A first state has no arrival to add to. The prompt names where an arrival came from
      # (`ForgeCore.Prompt`), and it came from this state, run again by a person.
      {nil, note} ->
        %{"from" => ticket.state, "by" => "person", "comment" => note}

      {entered, note} ->
        Map.put(entered, "comment", join_note(note, own_comment(ticket)))
    end
  end

  # The arrival a state run again by a person has, with their note: the note is joined after what
  # the arrival carries, as a rejection's is (`join_note/2`), and a first state — which has no
  # arrival to add to — is told it came from itself, by a person, with the note.
  defp again(ticket, note) do
    case {again(ticket), note} do
      {entered, nil} ->
        entered

      {nil, note} ->
        %{"from" => ticket.state, "by" => "person", "comment" => note}

      {entered, note} ->
        Map.put(entered, "comment", join_note(note, entered["comment"]))
    end
  end

  # After a comment the transition carries of its own (`job-prompt.md` § How the job arrived).
  defp join_note(note, nil), do: note
  defp join_note(note, comment), do: comment <> "\n\n" <> note

  # What the transition that brought the ticket into the state it is in was written with: its own
  # comment, never a note. Nil for a first state no transition has entered, whose arrival is the
  # one `again/1` makes up.
  defp own_comment(%Ticket{id: id, state: state}) do
    Repo.one(
      from(e in Event,
        where:
          e.ticket_id == ^id and e.type == "transition.taken" and
            fragment("?->>'to'", e.payload) == ^state,
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload["comment"]
      )
    )
  end

  defp arrival(%Ticket{id: id, state: state}) do
    Repo.one(
      from(j in Job,
        where: j.ticket_id == ^id and j.state == ^state and j.kind == :workflow,
        order_by: [desc: j.attempt],
        limit: 1,
        select: j.spec["entered"]
      )
    )
  end

  # Records approvals (or rejections) for the transition's artifacts, then takes it if approved —
  # or, when the merge it leads to conflicts and the merging state says where a conflict goes,
  # takes that edge instead.
  #
  # `said` is what the person decided with: the `comment`, and the versions `pinned` by what they
  # were shown (`decide/5`), empty for the latest.
  #
  # **The edge is read as a person's act records it** (`Workflow.approving/2`): out of an
  # integrating state into a merging one it approves `changeset` whether or not it lists it, so
  # nothing a person takes from the rebase state merges a changeset with no approval on record.
  defp take(ticket, workflow, transition, outcome, user_id, decision, said) do
    transition = Workflow.approving(workflow, transition)

    if decision == :approved and queues?(workflow, transition) do
      commit_enqueue(ticket, transition, outcome, user_id, said)
    else
      take_now(ticket, workflow, transition, outcome, user_id, decision, said)
    end
  end

  defp take_now(ticket, workflow, transition, outcome, user_id, decision, said) do
    case mergeable(ticket, workflow, transition, decision) do
      {:ok, source} ->
        commit_take(ticket, workflow, transition, outcome, user_id, decision, said, source)

      {:conflict, edge, conflict} ->
        commit_conflict(ticket, workflow, transition, edge, conflict, user_id, said)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A git side effect can live neither inside the transaction, which may roll back, nor simply
  # after it: a conflict would then leave the ticket reading `merged` while the default branch
  # never moved, and a terminal state has no edges to get out by. So the merge is checked first,
  # with no side effect, on the commit the transition will name — and a conflict either refuses
  # the approval while the ticket still has a way forward, or, when the merging state names an
  # `on_conflict`, is where the ticket goes (`docs/design/workflow-grammar-v1.md` § Merging).
  defp mergeable(ticket, workflow, %Transition{to: to} = transition, :approved) do
    if Workflow.merges_on_enter?(workflow, to) do
      check_merge(ticket, workflow, transition, :person)
    else
      {:ok, nil}
    end
  end

  defp mergeable(_ticket, _workflow, _transition, _decision), do: {:ok, nil}

  # The check before a transition into the merging state, for whoever is taking it: the commit it
  # will name, and what a conflict on it does. `{:ok, source}` takes the transition as asked.
  defp check_merge(ticket, workflow, %Transition{} = transition, by),
    do: check_merge(ticket, workflow, transition.from, transition.to, by)

  defp check_merge(ticket, workflow, from, to, by) do
    case Merge.changeset(ticket) do
      {:ok, source} ->
        case Merge.check(ticket, source.sha) do
          :ok ->
            {:ok, source}

          {:conflict, paths, head} ->
            conflict = %{paths: paths, head: head, source: source, by: by}
            on_conflict(ticket, workflow, from, to, conflict)

          {:error, reason} ->
            {:error, {:merge_impossible, reason}}
        end

      {:error, reason} ->
        {:error, {:merge_impossible, reason}}
    end
  end

  defp on_conflict(ticket, workflow, from, to, %{by: by} = conflict) do
    # A person is never bounded (`ForgeCore.Engine.conflict/5`), so what is passed for one is an
    # equivalent mutant; nought spares counting the engine's rounds for nothing.
    rounds = if by == :engine, do: engine_rounds(ticket.id), else: 0

    case Core.conflict(workflow, from, to, by, rounds) do
      {:route, edge} -> {:conflict, edge, conflict}
      {:stuck, {:conflict_rounds, n}} -> {:stuck, n, conflict}
      :refuse -> {:error, {:merge_conflict, conflict.paths}}
    end
  end

  # How many times the engine has sent this ticket down `on_conflict` by itself since a person last
  # moved it — took a transition, ran its state again or put it in the merge queue: the count the
  # loop round an integrating state is bounded by (`ForgeCore.Engine.conflict/5`). `>` and `>=`
  # against the person's event are equivalent mutants: it is never itself a
  # `ticket.merge_conflicted`.
  defp engine_rounds(ticket_id) do
    person =
      Repo.one(
        from(e in Event,
          where:
            e.ticket_id == ^ticket_id and
              e.type in ["transition.taken", "ticket.retried", "merge_queue.entered"] and
              fragment("?->>'kind'", e.actor) == "user",
          select: max(e.seq)
        )
      ) || 0

    Repo.one(
      from(e in Event,
        where:
          e.ticket_id == ^ticket_id and e.type == "ticket.merge_conflicted" and e.seq > ^person and
            fragment("?->>'by'", e.payload) == "engine",
        select: count()
      )
    )
  end

  # The engine's own transition. Into a merging state it is the merge queue's when the ticket is in
  # it (back in its place after an integration) or the edge queues (a new place); a ticket a person
  # took out of the queue meanwhile is not merged, and sticks with its edges offered. Into a merging
  # state that names an `on_conflict` it is checked first, as a person's approval is; into any other
  # state — a merging state that names none included, so a workflow without the key behaves as it
  # always did — it is simply taken.
  defp put_engine_transition(multi, ticket, workflow, %Transition{to: to} = transition, outcome) do
    if Workflow.merges_on_enter?(workflow, to) do
      # **Locked, then decided.** Whether the ticket is in the line, and whether a person took it
      # out, are read after the ticket row is held: `take_out/2` holds the same lock, so the two
      # are serialised and each sees the other's result. Read while the multi was built, a
      # take-out in between left `put_return` updating a row that was gone (a raise out of the
      # transaction, and a ticket stranded), and the other order returned a row underneath it. The
      # test reaches the deferral (the multi is built before the take-out and run after); the
      # `FOR UPDATE` that serialises two writers committing at once is an equivalent mutant as far
      # as a single-process test can tell.
      multi
      |> Multi.run({:queue_lock, System.unique_integer([:positive])}, fn repo, _changes ->
        {:ok, repo.one!(from(t in Ticket, where: t.id == ^ticket.id, lock: "FOR UPDATE"))}
      end)
      |> Multi.merge(fn _changes ->
        decide_merging_edge(Multi.new(), ticket, workflow, transition, outcome)
      end)
    else
      multi
      |> put_transition(ticket, workflow, transition, outcome, :system)
      |> MergeQueue.put_leave(ticket.id, "needs_person")
    end
  end

  defp decide_merging_edge(multi, ticket, workflow, %Transition{to: to} = transition, outcome) do
    cond do
      entry = MergeQueue.entry(ticket) ->
        put_back_in_line(multi, ticket, entry, transition, outcome)

      taken_out_since_entered?(ticket) ->
        put_stuck(multi, ticket, @taken_out_reason)

      # **The rebase merges on its own only for a ticket a person approved**: route (b) carries no
      # `approve` because it is meant for one the queue sent here, and nothing else said the
      # ticket had been approved. Read here, in the one function every engine edge into a merging
      # state passes, after the ticket row is locked, so the record is read when the edge is
      # taken and not when the job ended (`workflow-grammar-v1.md` § Merging, *What follows the
      # rebase*). Not in `ForgeCore.Engine.step/4`, which would ask
      # where the record stands as well.
      not approved_for_rebase_merge?(ticket, workflow, transition) ->
        put_pending_approval(multi, ticket, Workflow.approving(workflow, transition), outcome)

      Transition.queues?(transition) ->
        put_engine_enqueue(multi, ticket, workflow, transition, outcome)

      Workflow.on_conflict(workflow, to) != nil ->
        put_checked_transition(multi, ticket, workflow, transition, outcome)

      true ->
        put_transition(multi, ticket, workflow, transition, outcome, :system)
    end
  end

  # An edge that is not out of an integrating state is not read: a release's `publishing → merged`
  # merges as it always did (`ForgeCore.Workflow.integrates_into_merge?/2`).
  defp approved_for_rebase_merge?(ticket, workflow, transition) do
    not Workflow.integrates_into_merge?(workflow, transition) or
      Artifacts.changeset_decision(ticket.id) == :stands
  end

  @doc """
  Why the ticket's pending decision is a rebase that did not merge on its own, or nil when it is
  not one: `:none`, `:rejected` or `:withdrawn`, which is `Forge.Artifacts.changeset_decision/1`
  read now. What the way forward's sheet says above Approve, so the sentence and the guard use one
  reading.
  """
  @spec rebase_decision_reason(Ticket.t()) :: Artifacts.changeset_decision() | nil
  def rebase_decision_reason(%Ticket{pending_transition: %{"from" => from, "to" => to}} = ticket) do
    with {:ok, workflow} <- Tickets.parsed_workflow(ticket),
         true <- Workflow.integrates_into_merge?(workflow, %Transition{from: from, to: to}),
         reason when reason != :stands <- Artifacts.changeset_decision(ticket.id) do
      reason
    else
      _not_such_a_decision -> nil
    end
  end

  def rebase_decision_reason(%Ticket{}), do: nil

  @doc """
  What a rebase sent from here would do when it ends `done`, read from the record now: `:merge` when
  the ticket's approval stands, `:ask` when it would wait for a person. Nil when the ticket has no rebase to send it
  to (`integrates_to/2` is nil), or the rebase state has no edge into a merge. For the confirmation in front of
  *Send to rebasing*.
  """
  @spec rebase_outcome(Ticket.t(), Workflow.t()) :: :merge | :ask | nil
  def rebase_outcome(%Ticket{} = ticket, %Workflow{} = workflow) do
    case integrates_to(ticket, workflow) do
      nil ->
        nil

      target ->
        edge =
          workflow
          |> Workflow.transitions_from(target)
          |> Enum.find(&Workflow.merges_on_enter?(workflow, &1.to))

        cond do
          # A rebase state whose edges do not lead into a merge (routes (a), `:reviewed`, `:human`
          # of `conflict_workflow/1`) goes back to a person whatever the record says.
          edge == nil -> nil
          # An edge that declares an approval is always asked (`Core.step/4`), standing or not.
          edge.approve != [] -> :ask
          Artifacts.changeset_decision(ticket.id) == :stands -> :merge
          true -> :ask
        end
    end
  end

  defp put_checked_transition(multi, ticket, workflow, %Transition{to: to} = transition, outcome) do
    case check_merge(ticket, workflow, transition, :engine) do
      {:ok, source} ->
        put_transition(multi, ticket, workflow, transition, outcome, :system, source: source)

      {:conflict, edge, conflict} ->
        put_conflict(multi, ticket, workflow, edge, to, conflict, :system, nil)

      {:stuck, rounds, conflict} ->
        multi
        |> put_conflict_event(ticket, nil, to, conflict, :system, "check")
        |> put_stuck(ticket, rounds_reason(rounds))

      # Nothing to merge, or nowhere to merge it: stuck where it is, with its edges out, rather
      # than in a terminal state that would offer none.
      {:error, {:merge_impossible, reason}} ->
        put_stuck(multi, ticket, "could not merge: #{inspect(reason)}")
    end
  end

  defp rounds_reason(rounds) do
    "merge still conflicts after #{rounds} integrations in a row: " <>
      "the integrate-then-merge loop stops here"
  end

  # The engine's edge into a merging state, declared to queue, takes no transition: the ticket
  # stays where it is, in line, and the runner takes the edge in its turn.
  #
  # **Out of an integrating state the row carries the approval the ticket stood on**, so taking the
  # ticket out of the line withdraws it as it withdraws one a person gave when entering. Without
  # it the record would still stand after a take-out and the next rebase would merge on it.
  defp put_engine_enqueue(multi, ticket, workflow, transition, outcome) do
    case Merge.changeset(ticket) do
      {:ok, source} ->
        MergeQueue.put_enter(multi, ticket, transition, outcome, source, :system, %{
          commit_message_version: Merge.commit_message_version(ticket),
          approval_ids: standing_approval_ids(ticket, workflow, transition)
        })

      {:error, reason} ->
        put_stuck(multi, ticket, "could not merge: #{inspect(reason)}")
    end
  end

  defp standing_approval_ids(ticket, workflow, transition) do
    with true <- Workflow.integrates_into_merge?(workflow, transition),
         %{id: id} <- Artifacts.standing_changeset_approval(ticket.id) do
      [id]
    else
      _none -> []
    end
  end

  # An integrated ticket whose edge leads straight to the merging state keeps its place and is
  # checked again in its turn, on the changeset the integration produced.
  defp put_back_in_line(multi, ticket, entry, transition, outcome) do
    case Merge.changeset(ticket) do
      {:ok, source} ->
        MergeQueue.put_return(
          multi,
          entry,
          transition,
          outcome,
          source,
          Merge.commit_message_version(ticket)
        )

      {:error, reason} ->
        put_stuck(multi, ticket, "could not merge: #{inspect(reason)}")
    end
  end

  # Whether a person took the ticket out of the merge queue since it came into the state it is in:
  # an integration that was running at the time finishes, and the edge it would have taken into the
  # merging state is not taken (`workflow-grammar-v1.md` § The merge queue). Ordered by the event
  # sequence, which a clock cannot reorder. Running the state again starts it afresh, as entering
  # it does.
  defp taken_out_since_entered?(%Ticket{id: id, state: state}) do
    entered =
      Repo.one(
        from(e in Event,
          where:
            e.ticket_id == ^id and
              ((e.type == "transition.taken" and fragment("?->>'to'", e.payload) == ^state) or
                 e.type == "ticket.retried"),
          select: max(e.seq)
        )
      ) || 0

    Repo.exists?(
      from(e in Event,
        where: e.ticket_id == ^id and e.type == "merge_queue.taken_out" and e.seq > ^entered
      )
    )
  end

  # The edge to the merging state's `on_conflict`, taken in place of the transition into it, and
  # the conflict that sent it, in one: the timeline shows the move, and the event says why.
  defp put_conflict(multi, ticket, workflow, edge, merging, conflict, actor, comment) do
    multi
    |> put_transition(ticket, workflow, edge, Workflow.merge_conflict_outcome(), actor,
      comment: comment
    )
    |> put_conflict_event(ticket, edge, merging, conflict, actor, stage(edge, merging))
  end

  # A conflict found by the check, before anything moved, or by the merge itself after the race.
  defp stage(%Transition{from: merging}, merging), do: "merge"
  defp stage(_edge, _merging), do: "check"

  defp put_conflict_event(multi, ticket, edge, merging, conflict, actor, stage) do
    Events.log(multi, :conflict_event, "ticket.merge_conflicted", actor, %{
      ticket_id: ticket.id,
      payload: %{
        "state" => merging,
        "from" => edge && edge.from,
        "to" => edge && edge.to,
        "paths" => conflict.paths,
        "head" => conflict.head,
        "changeset" => conflict.source.sha,
        "changeset_version" => conflict.source.version,
        "by" => Atom.to_string(conflict.by),
        "stage" => stage
      }
    })
  end

  # A person's approval whose merge conflicted, sent down `on_conflict`: the approval is recorded
  # against the version it approved — that is what the person did — and the ticket moves to the
  # target rather than into the merging state. Nothing is merged, so there is no entry action.
  defp commit_conflict(ticket, workflow, transition, edge, conflict, user_id, said) do
    %{comment: comment, pinned: pinned} = said

    ticket
    |> put_decisions(transition, user_id, :approved, comment, conflict.source, pinned)
    |> put_conflict(ticket, workflow, edge, transition.to, conflict, actor(user_id), comment)
    |> Repo.transaction()
    |> case do
      # `Forge.Operator` announces what a person's act did, as it does for every other.
      {:ok, %{ticket: moved}} -> {:ok, moved}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  defp commit_take(ticket, workflow, transition, outcome, user_id, decision, said, source) do
    %{comment: comment, pinned: pinned} = said
    multi = put_decisions(ticket, transition, user_id, decision, comment, source, pinned)

    multi =
      case decision do
        :approved ->
          put_transition(multi, ticket, workflow, transition, outcome, actor(user_id),
            comment: comment,
            source: source,
            start: said[:start]
          )

        # `docs/design/workflow-grammar-v1.md` § Approval: "Rejection keeps the ticket in `from`
        # and the operator chooses what happens next, including editing the artifact (which
        # creates a new version) and approving that."
        #
        # Keeping it in `from` was the whole of what this did, and that left the decision itself
        # pending for ever: the card never closed, the queue kept offering the same approve or
        # reject, and the chooser the sentence promises stayed hidden behind it. `:stuck` is the
        # status that already means "waiting for you to choose", and it is what the operator
        # needs to be in to do any of the things that sentence lists.
        :rejected ->
          put_stuck(multi, ticket, "approval rejected")
      end

    multi
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        moved = Map.get(changes, :ticket, ticket)
        {:ok, run_entry_actions(moved, workflow, transition, decision, user_id)}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  # The approvals (or rejections) a transition records on the latest version of each artifact it
  # lists, and the decision's event — `changeset`'s on the version the check before the merge was
  # made on, when there was one, so the approval and the commit the transition names are one read
  # (`docs/design/workflow-grammar-v1.md` § Merging). Read again, they would differ only if a
  # version were recorded between the check and the transaction, which nothing here can open: the
  # only writer of a changeset is a job's result, and no job is live while a person takes an edge.
  # So reading it again is an equivalent mutant as far as any test can tell.
  defp put_decisions(
         ticket,
         %Transition{} = transition,
         user_id,
         decision,
         comment,
         source,
         pinned
       ) do
    put_approvals(
      ticket,
      {transition.from, transition.to},
      transition.approve,
      user_id,
      decision,
      comment,
      source,
      pinned
    )
  end

  # `names` are the documents approved, and `{from, to}` the move they are recorded against: a
  # declared transition's, or a jump's (which approves the changeset and nothing else).
  defp put_approvals(ticket, {from, to}, names, user_id, decision, comment, source, pinned) do
    transition_map = %{"from" => from, "to" => to}

    multi =
      Enum.reduce(names, Multi.new(), fn name, multi ->
        # `pinned` is Accept's versions, or a decision's (`decide/5`), each checked against what
        # the person was shown. Reading
        # the latest here instead is an equivalent mutant as far as a test can tell: a conversation's
        # turn takes the ticket lock Accept holds, so only a writer that takes none — a person
        # editing a document through the API — could commit a newer version in between, and a test
        # cannot interleave one. Passed so the approval names the version the check named when one does.
        case checked(name, source) || Map.get(pinned, name) || Artifacts.latest(ticket.id, name) do
          nil ->
            Multi.error(multi, {:approval, name}, {:no_version, name})

          version ->
            Artifacts.put_approval(
              multi,
              {:approval, name},
              version,
              user_id,
              decision,
              transition_map,
              comment
            )
        end
      end)

    if names == [] do
      multi
    else
      Events.log(multi, :decision_event, "approval.#{decision}", actor(user_id), %{
        ticket_id: ticket.id,
        payload: Map.put(transition_map, "comment", comment)
      })
    end
  end

  defp checked(name, %{row: row}) when is_binary(name) do
    if name == Workflow.changeset_artifact(), do: row
  end

  defp checked(_name, nil), do: nil

  # -- accepting a chat step -------------------------------------------------------------------

  @doc """
  The person ends a chat step: the ticket takes the edge for `outcome` as it would after a job,
  and the step's conversation is ended (`docs/design/conversations.md` § A conversation that is
  a step).

  **Accept is the approval.** When the edge asks for approval, the latest version of each
  document it names is approved by `user_id`, as `choose/4` would, with no second decision.

  **`seen` is `%{document name => version}` as the person was shown it**, and every declared
  document must still be at exactly that version — one written since, or one the page showed as
  not written, refuses with `{:stale, names}` and approves nothing unseen. In one transaction
  under the ticket's lock, which a step's turn also takes to record its documents, so the
  versions read are the versions approved. Refused, nothing changed, when the ticket is not open,
  is in the merge queue (`:queued`, as `choose/4` refuses) or is no longer in the step, `chat` is
  not the visit's latest or was already accepted (so a second
  press, or a replay after a reconnect, moves the ticket once), a turn is in flight, the outcome
  is not one the step declares or has no edge left (`max`), or a document it must produce has no
  version.
  """
  @spec accept(Ticket.t(), Job.t(), String.t(), String.t() | nil, %{String.t() => pos_integer()}) ::
          {:ok, Ticket.t()} | {:error, term()}
  def accept(%Ticket{} = ticket, %Job{} = chat, user_id, outcome, seen) do
    with {:ok, workflow} <- Tickets.parsed_workflow(ticket),
         {:ok, transition} <- accepted_edge(ticket, workflow, chat, outcome),
         {:ok, source} <- accepted_merge(ticket, workflow, transition) do
      Multi.new()
      |> Multi.run(:locked, fn repo, _changes -> lock_same_workflow(repo, ticket) end)
      |> Multi.run(:step, fn repo, %{locked: locked} ->
        accepted_step(repo, locked, workflow, chat, outcome, seen)
      end)
      |> Multi.merge(fn %{locked: locked, step: %{transition: edge, versions: versions}} ->
        put_decisions(locked, edge, user_id, :approved, nil, source, versions)
        |> put_transition(locked, workflow, edge, outcome, actor(user_id), source: source)
        |> Events.log(:accepted_event, "step.accepted", actor(user_id), %{
          ticket_id: ticket.id,
          job_id: chat.id,
          payload: %{
            "state" => chat.state,
            "visit" => chat.attempt,
            "outcome" => outcome,
            "to" => edge.to,
            "approved" => edge.approve,
            "versions" => Map.new(versions, fn {name, version} -> {name, version.version} end)
          }
        })
      end)
      |> Repo.transaction()
      |> case do
        {:ok, changes} ->
          moved = Map.get(changes, :ticket, ticket)
          # The conversation is over with the step: its machine released, its branch dealt with as
          # ending any conversation does. After the commit, never inside it.
          Forge.Conversations.end_step(chat, actor: actor(user_id))

          {:ok,
           run_entry_actions(moved, workflow, accepted_transition(changes), :approved, user_id)}

        {:error, step, reason, _changes} when step in [:locked, :step, :road] ->
          {:error, reason}

        # A document the edge approves that no state has written: the refusal the page words,
        # not the step of the transaction it was found in.
        {:error, {:approval, _name}, {:no_version, _name2} = reason, _changes} ->
          {:error, reason}

        {:error, step, reason, _changes} ->
          {:error, {step, reason}}
      end
    end
  end

  # **Accept is decided on the workflow the person was shown.** A chat's merge into the ticket
  # mid-step may have pinned another since (`docs/design/own-workflow.md` § A chat merges into the
  # ticket), and the outcomes and edges read here are the old one's: refused, and the page read
  # again shows the new.
  defp same_workflow(
         %Ticket{workflow_commit: commit, workflow_from: from} = locked,
         %Ticket{workflow_commit: commit, workflow_from: from}
       ),
       do: {:ok, locked}

  defp same_workflow(%Ticket{}, %Ticket{}), do: {:error, :workflow_changed}

  defp lock_same_workflow(repo, %Ticket{id: id} = ticket) do
    with {:ok, locked} <- lock_open(repo, id, :not_active), do: same_workflow(locked, ticket)
  end

  defp accepted_transition(changes) do
    %{step: %{transition: transition}} = changes
    transition
  end

  # The edge `outcome` takes, found outside the transaction so a merge into the next state can be
  # checked with no side effect, and found again inside it (`accepted_step/6`) so the answer used
  # is the one the locked ticket gives.
  def accepted_edge(ticket, workflow, chat, outcome) do
    declared = (Workflow.state(workflow, chat.state) || %State{name: chat.state}).outcomes

    # Reached only by a conversation of a state its ticket's workflow lacks, so no test is written:
    # the parser gives every state with a prompt `[done]` when it names no outcomes
    # (`ForgeCore.Workflow.Parser`), a chat step included, so `nil` is only the fallback state
    # above. Deleting the default would make `outcome in nil` raise for that, and for nothing else.
    declared = declared || [Workflow.default_outcome()]

    if outcome in declared do
      case Core.step(workflow, chat.state, outcome, rounds(ticket.id)) do
        {:transition, transition} -> {:ok, Workflow.approving(workflow, transition)}
        {:approval, transition} -> {:ok, Workflow.approving(workflow, transition)}
        {:stuck, {:no_transition, _outcome}} -> {:error, {:no_edge, outcome}}
        {:stuck, {:max_exceeded, _transition}} -> {:error, {:max_spent, outcome}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, {:unknown_outcome, outcome}}
    end
  end

  defp accepted_merge(ticket, workflow, transition) do
    case mergeable(ticket, workflow, transition, :approved) do
      {:ok, source} -> {:ok, source}
      {:conflict, _edge, conflict} -> {:error, {:merge_conflict, conflict}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp accepted_step(repo, ticket, workflow, chat, outcome, seen) do
    row = repo.get!(Job, chat.id)

    latest =
      repo.one(
        from(j in Job,
          where: j.ticket_id == ^ticket.id and j.state == ^chat.state and j.kind == :chat,
          select: max(j.attempt)
        )
      )

    cond do
      ticket.state != chat.state ->
        {:error, {:not_in_step, chat.state}}

      # Accept takes an edge by hand, so it meets the rule `choose/4` does: a queued ticket — one
      # whose conflict route led into this step — moves only once a person takes it out. Under the
      # lock `take_out/2` holds, so the two are serialised.
      MergeQueue.queued?(ticket) ->
        {:error, :queued}

      # Before `superseded`, so that on an edge back into this state — where the press opened a newer
      # visit — a second press on the old conversation is told it was accepted, not that the
      # ticket has been round again.
      Forge.Conversations.accepted?(chat.id) ->
        {:error, :already_accepted}

      latest != row.attempt ->
        {:error, :superseded}

      Forge.Conversations.in_flight?(row) ->
        {:error, :in_flight}

      true ->
        accepted_documents(ticket, workflow, chat, outcome, seen)
    end
  end

  # **Every document Accept records or approves is pinned to the version the person was shown**:
  # the step's own `produces` and the documents the chosen edge approves, which may be an earlier
  # state's. An approved document the step does not produce used to be read as the latest and not
  # checked, so a version written meanwhile — by the step's agent, a plain chat or a person through
  # the API — was approved unseen. The page lists and sends it like any other
  # (`Forge.Steps.view/2`), so it is checked here the same way.
  defp accepted_documents(ticket, workflow, chat, outcome, seen) do
    state = Workflow.state(workflow, chat.state)

    with {:ok, transition} <- accepted_edge(ticket, workflow, chat, outcome) do
      own = for name <- state.produces, Workflow.document?(name), do: name
      approved = for name <- transition.approve, Workflow.document?(name), do: name
      names = Enum.uniq(own ++ approved)
      latest = Map.new(names, &{&1, Artifacts.latest(ticket.id, &1)})

      # An optional document the step never wrote is not missing — unless the edge approves it,
      # when there is nothing to approve.
      missing =
        for name <- names,
            latest[name] == nil,
            name not in state.optional or name in approved,
            do: name

      missing = missing ++ unwritten_pages(ticket, state)

      stale =
        for name <- names,
            Map.get(seen, name) != (latest[name] && latest[name].version),
            do: name

      with [] <- missing |> Enum.sort() |> none_or({:no_version, missing}),
           [] <- stale |> Enum.sort() |> none_or({:stale, stale}) do
        {:ok,
         %{
           transition: transition,
           versions: for({n, v} <- latest, v != nil, into: %{}, do: {n, v})
         }}
      else
        {tag, names} -> {:error, {tag, Enum.sort(names)}}
      end
    end
  end

  # A page the step declares and does not list as optional is required, as a document is: named as
  # the state spells it, `form@`, so that it is not read as a document. The page is the ticket's,
  # whether this chat wrote it or an earlier job did.
  @doc false
  @spec unwritten_pages(Ticket.t(), State.t()) :: [String.t()]
  def unwritten_pages(ticket, state) do
    written = for %{page: page} <- Forge.Pages.list({:ticket, ticket.id}), do: page.name

    for name <- Workflow.page_names(state.produces),
        name not in state.optional,
        name not in written,
        do: name <> "@"
  end

  defp none_or([], _refusal), do: []
  defp none_or(_names, refusal), do: refusal

  # -- sending a ticket down the conflict route ------------------------------------------------

  @doc """
  Sends a ticket whose changeset no longer merges down its merging state's `on_conflict` before
  anybody approves it (`docs/design/workflow-grammar-v1.md` § Merging): the action beside the
  notice a merge leaves on the tickets it put in conflict (`Forge.Merge.Watch`).

  The check is made again, and a conflict takes the route a conflicting approval takes, by this
  person, less the approval — a pending one is cleared, since the version it would approve is
  about to be replaced. Refused on a ticket that is not open, with a job live in its state, or in
  a state with no edge into a merging state that names an `on_conflict`; and refused with
  `:merges_cleanly` when there is nothing to integrate after all.
  """
  @spec integrate(Ticket.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def integrate(%Ticket{} = ticket, user_id) do
    workflow = Tickets.workflow(ticket)

    with {:ok, transition} <- conflict_route(ticket, workflow) do
      case check_merge(ticket, workflow, transition, :person) do
        {:conflict, edge, conflict} ->
          send_down(ticket, workflow, edge, transition.to, conflict, user_id)

        {:ok, _source} ->
          {:error, :merges_cleanly}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp send_down(ticket, workflow, edge, merging, conflict, user_id) do
    Multi.new()
    |> put_conflict(ticket, workflow, edge, merging, conflict, actor(user_id), nil)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: moved}} -> {:ok, moved}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  @doc "The state `integrate/2` would send the ticket to, or nil where it would refuse."
  @spec integrates_to(Ticket.t(), Workflow.t()) :: String.t() | nil
  def integrates_to(%Ticket{} = ticket, %Workflow{} = workflow) do
    case conflict_route(ticket, workflow) do
      {:ok, transition} -> Workflow.on_conflict(workflow, transition.to)
      {:error, _reason} -> nil
    end
  end

  # The edge out of where the ticket rests into a merging state that names an `on_conflict`. An
  # update step may name one too (`ForgeCore.Workflow.Validator`), so merging is asked as well: the
  # check this route makes is a merge's, and an update step is entered by a transition, never sent to.
  defp conflict_route(%Ticket{status: status}, _workflow) when not Ticket.open?(status),
    do: {:error, {:not_open, status}}

  defp conflict_route(%Ticket{} = ticket, workflow) do
    with :ok <- not_queued(ticket),
         :ok <- not_updating(ticket, workflow),
         :ok <- no_live_job(ticket) do
      workflow
      |> Workflow.transitions_from(ticket.state)
      |> Enum.find(
        &(Workflow.merges_on_enter?(workflow, &1.to) and
            Workflow.on_conflict(workflow, &1.to) != nil)
      )
      |> case do
        %Transition{} = transition -> {:ok, transition}
        nil -> {:error, :no_conflict_route}
      end
    end
  end

  # -- the merge queue --------------------------------------------------------------------------

  # Approving an edge declared to queue records the approval and the ticket's place in line; it
  # takes no transition and checks no conflict — that is the queue's, in its turn.
  defp queues?(workflow, %Transition{to: to} = transition),
    do: Transition.queues?(transition) and Workflow.merges_on_enter?(workflow, to)

  defp commit_enqueue(ticket, transition, outcome, user_id, said) do
    %{comment: comment, pinned: pinned} = said

    case Merge.changeset(ticket) do
      {:ok, source} ->
        ticket
        |> put_decisions(transition, user_id, :approved, comment, source, pinned)
        |> MergeQueue.put_enter(ticket, transition, outcome, source, user_id, %{
          comment: blank_to_nil(comment),
          commit_message_version: Merge.commit_message_version(ticket)
        })
        |> Tickets.put_progress(:ticket, ticket, %{
          state: ticket.state,
          status: :active,
          pending_transition: nil,
          usage: ticket.usage
        })
        |> Repo.transaction()
        |> case do
          {:ok, %{ticket: queued}} ->
            MergeQueue.kick(ticket.project_id)
            {:ok, queued}

          # A second approval racing the first meets the unique index on the ticket.
          {:error, :merge_queue_entry, _changeset, _changes} ->
            {:error, :queued}

          {:error, _step, reason, _changes} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:merge_impossible, reason}}
    end
  end

  @doc """
  Handles the front of the project's merge queue: `:idle` when nothing waits, `:busy` when a merge
  is already running there and another ticket waits behind it, and otherwise what became of the ticket at the front — `{:merged |
  :integrating | :stuck | :left, ticket_id}`. Called by `Forge.MergeQueue.Runner`, one project at a
  time; tickets of other projects do not wait for it.

  The front `waiting` row is claimed (the database refuses a second claim in the project) and its
  ticket is checked against the default branch's head. Clean: the approved version is merged under
  the commit message that was current at the approval (after an integration, the changeset it
  produced and the latest message). Conflicting: the existing conflict route is
  taken and the ticket keeps its place while it is integrated. Anything else sticks that ticket
  and leaves the line to the one behind it.
  """
  @spec advance_queue(String.t()) :: :idle | :busy | {atom(), String.t()}
  def advance_queue(project_id) do
    case MergeQueue.claim(project_id) do
      nil -> :idle
      :busy -> :busy
      %Entry{} = entry -> {run_entry(entry), entry.ticket_id}
    end
  end

  defp run_entry(%Entry{} = entry) do
    with %Ticket{status: :active, state: state} = ticket when state == entry.from_state <-
           Repo.get(Ticket, entry.ticket_id),
         workflow = Tickets.workflow(ticket),
         {:ok, transition} <- entry_edge(workflow, entry) do
      check_entry(ticket, workflow, transition, entry)
    else
      _no_longer_queued -> leave_line(entry, "moved on")
    end
  end

  # A jump's entry names no edge: the runner moves the ticket to `to_state` as a jump, and what
  # takes its place here is nil (`merge_entry/5`).
  defp entry_edge(_workflow, %Entry{jump: true}), do: {:ok, nil}

  defp entry_edge(workflow, %Entry{} = entry),
    do: Core.choose(workflow, entry.from_state, entry.to_state, entry.edge_outcome)

  defp check_entry(ticket, workflow, transition, entry) do
    source = %{sha: entry.changeset_sha, version: entry.changeset_version}

    case Merge.check(ticket, entry.changeset_sha) do
      :ok ->
        merge_entry(ticket, workflow, transition, entry, source)

      {:conflict, paths, head} ->
        conflict = %{paths: paths, head: head, source: source, by: :engine}
        conflicted_entry(ticket, workflow, entry, conflict)

      {:error, reason} ->
        stick_entry(ticket, entry, "could not merge: #{inspect(reason)}")
    end
  end

  defp merge_entry(ticket, workflow, transition, entry, source) do
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_entry(repo, entry) end)
    |> Multi.merge(fn %{open: open} ->
      put_entry_move(open, workflow, transition, entry, source)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: moved}} ->
        entered = enter(moved, workflow, entry.to_state, entry_user(entry), by: :engine)
        Events.notify(ticket.id)
        settle(entry, entered, workflow)

      {:error, :open, :held, _changes} ->
        release_claim(entry)

      {:error, :open, _gone, _changes} ->
        leave_line(entry, "moved on")

      {:error, _step, reason, _changes} ->
        stick_entry(ticket, entry, "could not merge: #{inspect(reason)}")
    end
  end

  defp put_entry_move(open, workflow, nil = _jump, %Entry{jump: true} = entry, source) do
    plan = %{from: entry.from_state, to: entry.to_state, comment: entry.comment}

    put_jump(Multi.new(), open, workflow, plan, :system,
      source: source,
      commit_message_version: entry.commit_message_version
    )
  end

  defp put_entry_move(open, workflow, %Transition{} = transition, entry, source) do
    put_transition(Multi.new(), open, workflow, transition, entry.outcome, :system,
      source: source,
      commit_message_version: entry.commit_message_version,
      comment: entry.comment
    )
  end

  defp conflicted_entry(ticket, workflow, entry, conflict) do
    rounds = engine_rounds(ticket.id)

    case Core.conflict(workflow, entry.from_state, entry.to_state, :engine, rounds) do
      {:route, edge} ->
        sent_down(ticket, workflow, entry, fn open ->
          put_conflict(Multi.new(), open, workflow, edge, entry.to_state, conflict, :system, nil)
        end)

      {:stuck, {:conflict_rounds, n}} ->
        sent_down(ticket, workflow, entry, fn open ->
          Multi.new()
          |> put_conflict_event(open, nil, entry.to_state, conflict, :system, "check")
          |> put_stuck(open, rounds_reason(n))
        end)

      :refuse ->
        stick_entry(ticket, entry, "merge conflict in #{Enum.join(conflict.paths, ", ")}")
    end
  end

  defp sent_down(ticket, workflow, entry, build) do
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_entry(repo, entry) end)
    |> Multi.merge(fn %{open: open} -> build.(open) end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: moved}} ->
        Events.notify(ticket.id)
        settle(entry, moved, workflow)

      {:error, :open, :held, _changes} ->
        release_claim(entry)

      {:error, :open, _gone, _changes} ->
        leave_line(entry, "moved on")

      {:error, _step, reason, _changes} ->
        stick_entry(ticket, entry, "could not merge: #{inspect(reason)}")
    end
  end

  # The ticket row, locked, only while it is still the one the row is for: active, where it was
  # queued, and the row not taken out meanwhile.
  #
  # The held branch needs a hold committed between `claim/1` and this lock, and no test reaches it
  # (`release_claim/1` is what it does). **The other conditions are equivalent mutants as far as a
  # test can tell:** `run_entry/1` read the status and the state a moment earlier, and the row is
  # `merging` since `claim/1`, which `take_out/2` refuses to delete. A ticket or row can only differ
  # now by another writer committing between that read and this lock, which nothing in the suite
  # can open on demand (the same window `cancel/2` documents).
  defp lock_entry(repo, %Entry{} = entry) do
    ticket = repo.one!(from(t in Ticket, where: t.id == ^entry.ticket_id, lock: "FOR UPDATE"))
    current = repo.get(Entry, entry.id)

    cond do
      # Held since `claim/1` read it: a hold commits under this same row lock, so one that came
      # first is seen here. The row goes back to `waiting` and keeps its place
      # (`release_claim/1`), where `:gone` would have taken the ticket out of the line.
      ticket.held_at != nil and current != nil ->
        {:error, :held}

      ticket.status == :active and ticket.state == entry.from_state and current != nil ->
        {:ok, ticket}

      true ->
        {:error, :gone}
    end
  end

  # A claimed row whose ticket was put on hold before the merge: back to `waiting`, at its place.
  # It must not call `leave_line/2`, which would delete the row and lose the place.
  defp release_claim(%Entry{id: id, ticket_id: ticket_id}) do
    Repo.update_all(from(e in Entry, where: e.id == ^id), set: [status: :waiting])
    Events.notify(ticket_id)
    :held
  end

  # What became of the ticket the merge was for, and so of its row.
  defp settle(%Entry{} = entry, %Ticket{} = ticket, workflow) do
    cond do
      ticket.status == :stuck ->
        leave_line(entry, "stuck")
        :stuck

      ticket.state == entry.to_state and ticket.status in [:active, :done] ->
        leave_line(entry, "merged")
        :merged

      integrating?(workflow, ticket) ->
        Multi.new()
        |> MergeQueue.put_status(ticket.id, :integrating)
        |> Repo.transaction()

        :integrating

      true ->
        leave_line(entry, "needs_person")
        :left
    end
  end

  # Sent to a job state, the ticket is being integrated and keeps its place. A conflict route
  # that ends in a human state needs a person's approval, and a person's approval is a new place.
  defp integrating?(workflow, %Ticket{status: :active, state: state}) do
    case Workflow.state(workflow, state) do
      %State{prompt: prompt} when is_binary(prompt) -> true
      _human_or_command -> false
    end
  end

  defp integrating?(_workflow, _ticket), do: false

  # Locked and checked against the row, as the merge is: a ticket a person took out since the
  # runner claimed it must not be stuck by a check that failed for it, which would clear the
  # pending approval the take-out just restored. **No test opens that window**: it needs a take-out
  # that read the row `waiting` just before `claim/1` committed and deletes it just after, and
  # dropping the lock is an equivalent mutant as far as the suite can tell.
  defp stick_entry(_ticket, entry, reason) do
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_entry(repo, entry) end)
    |> Multi.merge(fn %{open: open} -> put_stuck(Multi.new(), open, reason) end)
    |> Repo.transaction()
    |> case do
      {:ok, _changes} ->
        Events.notify(entry.ticket_id)
        leave_line(entry, "stuck")
        :stuck

      {:error, _step, :held, _changes} ->
        release_claim(entry)

      {:error, _step, _reason, _changes} ->
        leave_line(entry, "moved on")
    end
  end

  defp leave_line(%Entry{ticket_id: ticket_id}, reason) do
    Multi.new() |> MergeQueue.put_leave(ticket_id, reason) |> Repo.transaction()
    Events.notify(ticket_id)
    :left
  end

  defp entry_user(%Entry{entered_by: %{"kind" => "user", "id" => id}}), do: id
  defp entry_user(%Entry{}), do: nil

  @doc """
  Takes a ticket out of the merge queue: an unapproval (`docs/design/workflow-grammar-v1.md` § The
  merge queue). The approval is withdrawn and the ticket is again waiting for approval where it was
  approved from; queueing it again takes a new approval. A ticket being integrated keeps
  integrating — only the merge after it is stopped, which `put_engine_transition/5` sees as the job
  ends. Refused with `{:not_queued, how_it_left}` when the ticket is not queued (it merged, or
  someone took it out first) and with `:merging` while its merge is running.
  """
  @spec take_out(Ticket.t(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def take_out(%Ticket{id: id}, user_id) do
    Multi.new()
    |> Multi.run(:locked, fn repo, _changes ->
      {:ok, repo.one!(from(t in Ticket, where: t.id == ^id, lock: "FOR UPDATE"))}
    end)
    |> Multi.run(:entry, fn repo, _changes ->
      case repo.get_by(Entry, ticket_id: id) do
        nil -> {:error, {:not_queued, MergeQueue.last_left(id)}}
        %Entry{status: :merging} -> {:error, :merging}
        %Entry{} = entry -> {:ok, entry}
      end
    end)
    |> Multi.merge(fn %{locked: ticket, entry: entry} ->
      Multi.new()
      |> Multi.delete_all(:left, from(e in Entry, where: e.id == ^entry.id))
      |> Artifacts.put_withdrawal(entry.approval_ids)
      |> Events.log(:taken_out_event, "merge_queue.taken_out", actor(user_id), %{
        ticket_id: id,
        payload: %{
          "from" => entry.from_state,
          "to" => entry.to_state,
          "status" => Atom.to_string(entry.status)
        }
      })
      |> put_unapproved(ticket, entry)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        MergeQueue.kick(changes.locked.project_id)
        {:ok, Map.get(changes, :ticket, changes.locked)}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  # An integrating ticket is where integration put it and the job runs on. A waiting one is back
  # where its approval was asked for: the pending approval again if a job's outcome asked it, the
  # chooser if it rests in a human state, and otherwise stuck, which is what offers a person the
  # edges out.
  #
  # Picking the edge by `entry.outcome` instead of `edge_outcome` is an equivalent mutant here: the
  # pending approval is restored only when `outcome != nil`, and a job's outcome that asked for
  # an approval is the outcome of the edge it asked on, so the two are equal whenever it matters.
  defp put_unapproved(multi, _ticket, %Entry{status: :integrating}), do: multi

  # A jump's entry had no edge, so there is no pending approval to ask again. **Dropping this clause
  # is an equivalent mutant**: the fall-through restores one only for an entry with an `outcome`,
  # and a jump's is always nil (it is entered by a person or token, never by a job's outcome).
  defp put_unapproved(multi, ticket, %Entry{jump: true}), do: put_unapproved_rest(multi, ticket)

  defp put_unapproved(multi, ticket, %Entry{} = entry) do
    workflow = Tickets.workflow(ticket)

    case workflow
         |> Core.choose(entry.from_state, entry.to_state, entry.edge_outcome)
         |> approving_edge(workflow) do
      {:ok, %Transition{approve: [_ | _]} = transition} when entry.outcome != nil ->
        put_pending_approval(multi, ticket, transition, entry.outcome)

      _no_approval_to_ask_again ->
        put_unapproved_rest(multi, ticket)
    end
  end

  defp put_unapproved_rest(multi, ticket) do
    if human_state?(Tickets.workflow(ticket), ticket.state),
      do: multi,
      else: put_stuck(multi, ticket, @taken_out_reason)
  end

  defp approving_edge({:ok, %Transition{} = transition}, workflow),
    do: {:ok, Workflow.approving(workflow, transition)}

  defp approving_edge(other, _workflow), do: other

  # A state a person takes an edge out of: one that starts nothing *and* has an edge. A terminal
  # state has none, and a jump's entry may be taken out of one (a done or stuck ticket jumped to
  # its own merging state): there is nothing to wait for there, so it sticks, and the page offers
  # the jump again.
  defp human_state?(workflow, state_name) do
    case Workflow.state(workflow, state_name) do
      %State{} = state ->
        State.human?(state) and not Workflow.terminal?(workflow, state_name)

      nil ->
        false
    end
  end

  @doc """
  Finishes the merge queue's unfinished work: a row left `merging` is finished from where its
  ticket got to. In the merging state (the transition committed): the merge is finished
  (`enter/5` is idempotent). Sent down the conflict route (that commit made, the row not yet
  marked): the row becomes `integrating`, keeping its place. Where it was queued from: back to
  `waiting`. Anywhere else it moved on, and the row goes. With a project, only its rows.
  **Only by whoever holds the project's name in `Forge.MergeQueue.Registry`** (the runner's task
  does, before anything else): a live task's `merging` row is not stranded and must be left alone.
  Called without one it is for a caller who knows nothing is running, which is the tests.
  """
  @spec recover_queue(String.t() | nil) :: non_neg_integer()
  def recover_queue(project_id \\ nil) do
    entries = Enum.filter(MergeQueue.merging(), &(project_id in [nil, &1.project_id]))
    Enum.each(entries, &recover_entry/1)
    length(entries)
  end

  defp recover_entry(%Entry{} = entry) do
    ticket = Repo.get(Ticket, entry.ticket_id)
    workflow = ticket && Tickets.workflow(ticket)

    cond do
      ticket == nil or ticket.status not in [:active, :done] ->
        leave_line(entry, "moved on")

      ticket.state == entry.to_state ->
        settle(
          entry,
          enter(ticket, workflow, entry.to_state, entry_user(entry), by: :engine),
          workflow
        )

      sent_down?(ticket, workflow, entry) ->
        settle(entry, ticket, workflow)

      ticket.state == entry.from_state ->
        Multi.new() |> MergeQueue.put_status(entry.ticket_id, :waiting) |> Repo.transaction()

      true ->
        leave_line(entry, "moved on")
    end
  end

  # The conflict route was taken and the row not marked. When the route leads back to the state the
  # ticket was queued from (an integrating state looping on itself) the state alone cannot say, but
  # the job the route made can.
  defp sent_down?(ticket, workflow, entry) do
    ticket.state == Workflow.on_conflict(workflow, entry.to_state) and
      (ticket.state != entry.from_state or Jobs.live?(ticket.id, ticket.state))
  end

  # -- entry actions ---------------------------------------------------------------------------

  @doc """
  Runs what entering `state_name` does, after the transition into it has been recorded.

  `merge` merges the commit the transition into the state named
  (`docs/design/workflow-grammar-v1.md` § Merging). It was checked before the transition was taken,
  so a failure here is a race — something else moved the default branch in between.
  `Forge.Merge.perform/4` retries once against the moved head, and what it returns then is final:
  a conflict leaves the merging state by its `on_conflict`, when it names one, and anything else
  but success sticks the ticket with the reason rather than leaving it claiming to be merged.
  `Forge.Merge.perform/4` is idempotent, so retrying is always safe.

  `:by` is `:engine` for the merge queue's own merge (a conflict that wins the race then counts
  against the three-in-a-row bound), whichever `user_id` is the commit's author.
  """
  @spec enter(Ticket.t(), Workflow.t(), String.t(), String.t() | nil, keyword()) :: Ticket.t()
  def enter(%Ticket{} = ticket, %Workflow{} = workflow, state_name, user_id, opts \\ []) do
    cond do
      Workflow.merges_on_enter?(workflow, state_name) ->
        merge_now(ticket, workflow, user_id, Keyword.get_lazy(opts, :by, fn -> by(user_id) end))

      Workflow.updates_on_enter?(workflow, state_name) ->
        update_now(ticket, workflow, state_name)

      true ->
        # A terminal state that merges nothing still concludes a release, on the default branch's
        # head. `conclude/2` does nothing for any ticket that is not a release that is `done`.
        ReleaseRecords.conclude(ticket, :head)
        ticket
    end
  end

  # -- bringing the branch up to date ----------------------------------------------------------

  # `docs/design/workflow-grammar-v1.md` § Bringing the branch up to date. Runs after the
  # transaction that entered the step, in the caller's process as `merge_now/4` does, in two halves:
  # the git work (`Forge.Update`), which a transaction cannot roll back and so is never inside one
  # and never holds the ticket's row lock, and the record, one transaction that locks the ticket,
  # writes what the visit did and takes the edge out.
  defp update_now(%Ticket{} = ticket, %Workflow{}, state_name) do
    # **One run of the step per ticket at a time.** A hold and a release while a first run is between
    # its push and its record start a second (`replayed_update/3`), which would find the first's
    # merge already in the branch and record it as "already up to date"; boot recovery overlapping a
    # live entry is the same. The second waits here and then meets a ticket that has moved on, which
    # the gate skips. The platform runs on one node, as `Forge.MergeQueue.Registry` assumes.
    :global.trans(
      {{:forge_update, ticket.id}, self()},
      fn -> update_locked(ticket, state_name) end,
      [node()]
    )
  end

  defp update_locked(ticket, state_name) do
    case update_gate(ticket, state_name) do
      {:run, open} ->
        project = Forge.Projects.get!(open.project_id)
        result = update_git(open)
        record_update(open, project, result, update_repin(project, open, result))

      :skip ->
        Repo.get!(Ticket, ticket.id)
    end
  end

  # Whether there is anything to do: the ticket is still active in the step, not on hold and not
  # waiting in the merge queue. A held ticket is left for its release, which runs the step
  # (`replayed_update/3`); a ticket that has moved on or stuck since, or been queued by the step's
  # edge into the merge, was dealt with by another run of this entry.
  defp update_gate(%Ticket{id: id}, state_name) do
    {:ok, gate} =
      Repo.transaction(fn ->
        from(t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")
        |> Repo.one!()
        |> runnable_update(state_name)
      end)

    gate
  end

  # The queue test here keeps the git half from running for a ticket waiting in the line, which would
  # move its branch with nothing recorded. The one in `lock_updating/2` holds against an entry made
  # while the git half ran, which this gate cannot see; each has a test that fails without it.
  #
  # A step waiting for a person's approval of its edge — which only a pin read from the ticket's own
  # branch can make true (`ForgeCore.Engine.after_update/4`) — is not run again.
  defp runnable_update(
         %Ticket{status: :active, state: state, held_at: nil, pending_transition: nil} = open,
         state
       ),
       do: if(MergeQueue.queued?(open), do: :skip, else: {:run, open})

  defp runnable_update(%Ticket{}, _state_name), do: :skip

  # **The step runs under no job of its own ticket** (`docs/design/workflow-grammar-v1.md` § Bringing
  # the branch up to date). Every way in ends the job before it, so as the product runs this finds
  # nothing; it is kept against a second writer, and `UpdateFlowTest` builds the state by hand to
  # show it sticks. A conversation is not counted: a ticket chat commits to `chat/<id>`, so moving
  # `ticket/<n>` moves nothing under it (`docs/design/conversations.md` § Commits).
  defp update_git(%Ticket{id: id} = open) do
    live =
      Repo.exists?(
        from(j in Job,
          where:
            j.ticket_id == ^id and j.kind in [:workflow, :command] and
              j.status in [:pending, :running, :waiting, :parked]
        )
      )

    if live, do: {:error, :job_live}, else: Forge.Update.run(open)
  end

  # The workflow at the commit the code was brought up to, or why not: what a visit that did not
  # fail does next to its branch. A failed visit moved nothing and re-pins nothing.
  defp update_repin(_project, _open, {:error, _reason}), do: :none

  # **While the ticket's switch is on it reads the ticket's own branch**, as the step brought it up to
  # date, and never the default branch, so the step does not throw away the ticket's own changes
  # (`docs/design/own-workflow.md` § When a change is read). A change it cannot apply is skipped like
  # any other re-pin there, and the next job's end meets it and stops the ticket.
  defp update_repin(_project, %Ticket{workflow_edits: true} = open, result) do
    case OwnWorkflow.prepare(open, at: Forge.Update.head_of(result)) do
      :none -> :none
      {:apply, prepared} -> repin_if_step(prepared, open)
      {:refuse, refusal} -> {:skip, refusal.code, refusal.why}
    end
  end

  defp update_repin(project, %Ticket{} = open, result) do
    default = Forge.Update.default_of(result)

    case Tickets.prepare_repin(project, open, at: default) do
      {:ok, %{base: pinned}} when pinned == open.workflow_commit ->
        :none

      {:ok, prepared} ->
        repin_if_step(prepared, open)

      {:error, reason} ->
        {:skip, OwnWorkflow.code(reason), Forge.Update.skip_words(reason)}
    end
  end

  # The workflow there is only taken when it still has the step: otherwise there is no edge for the
  # engine to take on it, and the ticket would be left on a workflow it cannot move on.
  defp repin_if_step(%{workflow: workflow} = prepared, %Ticket{state: name}) do
    case Workflow.state(workflow, name) do
      nil -> {:skip, "no_state", "the workflow there has no state #{name}"}
      state -> if State.updates?(state), do: {:repin, prepared}, else: not_a_step(name)
    end
  end

  defp not_a_step(name), do: {:skip, "not_an_update_step", "#{name} is not an update step there"}

  # Public, and `@doc false`, so a test can record a visit for a ticket that a hold reached between
  # the git half and here: that window is not one a test can open from outside.
  @doc false
  @spec record_update(Ticket.t(), Forge.Projects.Project.t(), Forge.Update.result(), term()) ::
          Ticket.t()
  def record_update(open, project, result, repin) do
    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_updating(repo, open) end)
    |> Multi.merge(fn %{open: locked} ->
      put_update(locked, project, result, current_repin(locked, repin))
    end)
    |> Repo.transaction()
    |> case do
      {:ok, _changes} ->
        moved = Repo.get!(Ticket, open.id)
        Events.notify(moved.id)
        MergeQueue.kick(moved.project_id)
        entered(open, moved)

      # Another run of this entry recorded first, or the ticket was cancelled, held into a
      # different state, or stuck meanwhile: nothing more to record.
      {:error, :open, _moved, _changes} ->
        Repo.get!(Ticket, open.id)

      {:error, _step, reason, _changes} ->
        stick_update(open, "could not bring the branch up to date: #{inspect(reason)}")
    end
  end

  defp lock_updating(repo, %Ticket{id: id, state: state}) do
    case repo.one!(from(t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")) do
      %Ticket{status: :active, state: ^state} = locked ->
        if MergeQueue.queued?(locked), do: {:error, :moved}, else: {:ok, locked}

      %Ticket{} ->
        {:error, :moved}
    end
  end

  # What the step read was read under a switch and a pin, and a person's switch and Re-pin do not take
  # the step's lock: a re-pin is written only on the switch and the pin it was prepared under, as a
  # Re-pin's is (`repin_current?/2`). Otherwise the visit is recorded and the edge taken without it;
  # the next job's end or a person's Re-pin reads again.
  defp current_repin(%Ticket{} = locked, {:repin, prepared} = repin),
    do: if(repin_current?(locked, prepared), do: repin, else: :none)

  defp current_repin(_locked, other), do: other

  defp stick_update(ticket, reason) do
    case stick(ticket, reason) do
      {:ok, stuck} -> stuck
      {:error, _reason} -> ticket
    end
  end

  # One visit: what it did to the branch, the base and the pin, the visit itself, and the edge out.
  # **The edge is a `Multi.merge` placed after the version insert**, because `put_source/5` reads
  # the latest `changeset` when it is *called*: built before the insert, a transition into a merging
  # state would name the version the step replaced (route (b), `workflow-grammar-v1.md` § Merging).
  defp put_update(%Ticket{} = locked, project, result, repin) do
    workflow = update_workflow(locked, repin)
    decision = update_decision(locked, workflow, project, result)

    Multi.new()
    |> put_update_changeset(locked, result)
    |> put_update_base(locked, project, result)
    |> put_update_repin(locked, repin)
    |> Events.log(:update_event, "ticket.branch_updated", :system, %{
      ticket_id: locked.id,
      payload: update_payload(locked, project, result, repin, decision)
    })
    |> Multi.merge(fn changes ->
      put_update_edge(Multi.new(), moved_by_update(locked, changes, repin), workflow, decision)
    end)
  end

  # The edge is decided on the workflow the ticket then has, with the merge guard a pin from its own
  # branch carries (`Forge.Tickets.parsed_workflow/1`).
  defp update_workflow(%Ticket{}, {:repin, %{source: :branch, workflow: workflow}}),
    do: Workflow.with_merge_approval(workflow)

  defp update_workflow(%Ticket{}, {:repin, %{workflow: workflow}}), do: workflow
  defp update_workflow(%Ticket{} = locked, _no_repin), do: Tickets.workflow(locked)

  # Only a merge writes a version: a branch with nothing of its own, or already current, has no
  # change to record, and an empty one on every ticket that passes a step before it has work would
  # be noise. The ticket's diff and a job's `changeset` input are the branch against its *base*, not
  # the latest version, so what the page and the next job read does not depend on this.
  defp put_update_changeset(multi, %Ticket{id: id}, {:merged, %{to: to}}),
    do: Artifacts.put_changeset(multi, :update_changeset, id, :system, to)

  defp put_update_changeset(multi, _ticket, _result), do: multi

  # The base follows the branch in every clean result (`Forge.Jobs.put_base/5`, the rule an
  # integrating job's result moves it by), against the default branch's head the step merged or met.
  defp put_update_base(multi, %Ticket{} = locked, project, {kind, %{to: to, default: default}})
       when kind in [:current, :forwarded, :merged] do
    repo = Forge.Projects.repo_path(project)
    Jobs.put_base(multi, locked, repo, to, default)
  end

  defp put_update_base(multi, _ticket, _project, _result), do: multi

  defp put_update_repin(multi, %Ticket{} = locked, {:repin, prepared}),
    do: put_repin(multi, locked, prepared, :system)

  defp put_update_repin(multi, _ticket, _none_or_skip), do: multi

  # The struct the edge is decided and created on: the locked row with the base and the pin this
  # visit moved. `Jobs.put_create` reads the prompt at the struct's pin and diffs at its base, so a
  # stale struct would run the old prompt, or hand the next job the default branch's work as its
  # change (`Forge.Jobs.moved_base/2` is the precedent).
  defp moved_by_update(%Ticket{} = locked, changes, repin) do
    locked =
      case changes do
        %{base: %Ticket{base_commit: base}} -> %{locked | base_commit: base}
        _unmoved -> locked
      end

    case {repin, changes} do
      {{:repin, prepared}, %{repin: %Ticket{} = repinned}} ->
        %{
          locked
          | workflow: prepared.yaml_map,
            workflow_commit: prepared.base,
            workflow_from: repinned.workflow_from,
            baseline_secrets: repinned.baseline_secrets
        }

      _none_or_skip ->
        locked
    end
  end

  # What follows the visit, decided on the workflow the ticket then has, in this order: a visit that
  # failed sticks; a hold that landed during the git half keeps the entry for its release, which
  # runs the step again; the ticket's own cap; then the step's edge, or a conflict's.
  defp update_decision(%Ticket{} = locked, %Workflow{} = workflow, project, result) do
    cond do
      match?({:error, _reason}, result) ->
        {:stick, Forge.Update.failed_words(result, project.default_branch)}

      locked.held_at != nil ->
        :hold

      not Core.within_ticket_budget?(workflow, locked.usage) ->
        {:stick, "ticket usage cap reached"}

      true ->
        update_edge(workflow, locked, project, result)
    end
  end

  defp update_edge(workflow, %Ticket{state: state} = locked, project, result) do
    case result do
      {:conflict, facts, _retried} ->
        case Core.after_update(workflow, state, :conflict, %{}) do
          {:conflict, edge} ->
            {:conflict, edge}

          {:stuck, :no_conflict_state} ->
            {:stick, Forge.Update.conflict_words(facts.paths, project.default_branch)}
        end

      _clean ->
        case Core.after_update(workflow, state, :done, rounds(locked.id)) do
          {:transition, edge} ->
            {:transition, edge}

          # An edge a pin read from the ticket's own branch approves (`Workflow.with_merge_approval/1`):
          # the ticket waits for a person (`docs/design/own-workflow.md` § The merge guard).
          {:approval, edge} ->
            {:approval, edge}

          # A pin with no edge out of the step, which a validated workflow cannot have
          # (`ForgeCore.Engine.after_update/4`): stuck with a word, not a crash in the transaction.
          {:stuck, :no_edge} ->
            {:stick, "the update step has no transition out"}

          {:stuck, reason} ->
            {:stick, stuck_reason(reason, rounds(locked.id))}
        end
    end
  end

  defp put_update_edge(multi, ticket, workflow, {:transition, edge}),
    do: put_engine_transition(multi, ticket, workflow, edge, Transition.outcome(edge))

  # A conflict is not `ticket.merge_conflicted`: the three-in-a-row bound reads that event only, and
  # an update step's loop is bounded by the `max` on the edges it runs through, by a person, or by
  # the ticket's token cap, which `update_decision/4` checks before this edge too
  # (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date).
  defp put_update_edge(multi, ticket, workflow, {:conflict, edge}),
    do: put_transition(multi, ticket, workflow, edge, Workflow.merge_conflict_outcome(), :system)

  defp put_update_edge(multi, ticket, workflow, {:approval, edge}),
    do:
      put_pending_approval(
        multi,
        ticket,
        Workflow.approving(workflow, edge),
        Transition.outcome(edge)
      )

  defp put_update_edge(multi, ticket, _workflow, {:stick, reason}),
    do: put_stuck(multi, ticket, reason)

  defp put_update_edge(multi, ticket, _workflow, :hold) do
    entry = %{"state" => ticket.state, "entered" => nil, "came_back" => true}
    Multi.update(multi, :held_entry, Ticket.hold_changeset(ticket, %{held_entry: entry}))
  end

  defp update_payload(%Ticket{} = locked, project, result, repin, decision) do
    %{
      "state" => locked.state,
      "default_branch" => project.default_branch,
      "repin" => repin_payload(repin, locked)
    }
    |> Map.merge(Forge.Update.payload(result))
    |> put_went(decision)
  end

  defp repin_payload({:repin, prepared}, locked),
    do: %{"from" => locked.workflow_commit, "to" => prepared.base}

  defp repin_payload({:skip, code, reason}, _locked), do: %{"skipped" => code, "reason" => reason}
  defp repin_payload(:none, _locked), do: nil

  defp put_went(payload, {:transition, edge}), do: Map.put(payload, "went", edge.to)
  defp put_went(payload, {:conflict, edge}), do: Map.put(payload, "went", edge.to)
  defp put_went(payload, {:approval, edge}), do: Map.put(payload, "approval", edge.to)
  defp put_went(payload, {:stick, reason}), do: Map.put(payload, "stuck", reason)
  defp put_went(payload, :hold), do: Map.put(payload, "held", true)

  @doc """
  Runs the update step again for every ticket left active in one, with nothing running: a crash
  between the git half and its record. A second run finds the branch current, so this is safe to
  repeat, and a held ticket is left alone (`update_gate/2`). Returns how many tickets it entered,
  which counts a queued one the gate then skipped. Called on boot
  (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date).
  """
  @spec recover_updates() :: non_neg_integer()
  def recover_updates do
    from(t in Ticket,
      where: t.status == :active and is_nil(t.held_at) and is_nil(t.pending_transition),
      where: fragment("(?->'states'->?->'on_enter')::text like '%update%'", t.workflow, t.state)
    )
    |> Repo.all()
    |> Enum.count(fn ticket ->
      case Tickets.parsed_workflow(ticket) do
        {:ok, workflow} ->
          Workflow.updates_on_enter?(workflow, ticket.state) and
            (enter(ticket, workflow, ticket.state, nil) && true)

        _unreadable ->
          false
      end
    end)
  end

  defp run_entry_actions(ticket, workflow, %Transition{to: to}, :approved, user_id),
    do: enter(ticket, workflow, to, user_id)

  defp run_entry_actions(ticket, _workflow, _transition, _decision, _user_id), do: ticket

  defp merge_now(ticket, workflow, user_id, by) do
    user =
      Forge.Actor.user_id(user_id) && Repo.get(Forge.Accounts.User, Forge.Actor.user_id(user_id))

    case named(ticket) do
      {:ok, source} ->
        case Merge.perform(ticket, source.sha, source.commit_message_version, user) do
          {:ok, merged} ->
            merged(ticket, source, merged, user_id)

          {:conflict, paths, head} ->
            conflict = %{paths: paths, head: head, source: source, by: by}

            leave_merging(
              ticket,
              workflow,
              conflict,
              Workflow.on_conflict(workflow, ticket.state)
            )

          {:error, reason} ->
            stick_after_merge(ticket, "could not merge: #{inspect(reason)}")
        end

      {:error, reason} ->
        stick_after_merge(ticket, "could not merge: #{inspect(reason)}")
    end
  end

  defp merged(ticket, source, %{sha: sha, already: already}, user_id) do
    Events.append("ticket.merged", actor(user_id), %{
      ticket_id: ticket.id,
      payload: %{"sha" => sha, "already" => already, "changeset" => source.sha}
    })

    # What the merge did to the project's other open tickets (`Forge.Merge.Watch`). A merge that
    # found its commit already there moved nothing.
    unless already,
      do: Merge.Watch.after_merge(ticket.project_id, sha, %{"ticket" => ticket.number})

    # A release that has merged is concluded, on the commit the merge made or found
    # (`docs/design/ticket-types.md` § The record, the tag, the history).
    ReleaseRecords.conclude(ticket, sha)

    ticket
  end

  defp by(nil), do: :engine
  defp by(_user_id), do: :person

  # The commit the transition into the merging state named: on its `transition.taken`, the latest
  # into the state the ticket is in. Never the latest changeset version — that is the rule this
  # exists to keep (`docs/design/workflow-grammar-v1.md` § Merging). Asking only for the latest
  # transition of any kind is an equivalent mutant: every caller of `enter/4` calls it straight
  # after the transition into the state; the filter keeps that from being something to remember.
  defp named(%Ticket{id: id, state: state}) do
    Repo.one(
      from(e in Event,
        where:
          e.ticket_id == ^id and e.type == "transition.taken" and
            fragment("?->>'to'", e.payload) == ^state,
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
      )
    )
    |> case do
      %{"changeset" => sha, "changeset_version" => version, "commit_message_version" => message} ->
        {:ok, %{sha: sha, version: version, commit_message_version: message}}

      # A transition that named a changeset and no `commit-message`: the ticket reached its merge
      # with nothing written for the commit to say. Whether that is a ticket pinned before the
      # document existed, which merges under the message earlier releases wrote, or one that was
      # meant to have one and sticks, is `Merge.perform/4`'s to say: the decision is in one place.
      %{"changeset" => sha, "changeset_version" => version} ->
        {:ok, %{sha: sha, version: version, commit_message_version: nil}}

      _none ->
        {:error, :no_changeset}
    end
  end

  # The late race lost twice: with nowhere to go, stuck as it always was; with an `on_conflict`,
  # out of the merging state by it — locked and re-read, as `stick/3` is, so a ticket cancelled
  # meanwhile stays cancelled. A merging state with transitions out leaves the ticket `active` in
  # it, which `cancel/2` accepts. And when the move cannot be made — the target's job cannot be
  # created — stuck there saying so, rather than left reading `done` with nothing merged.
  defp leave_merging(ticket, _workflow, conflict, nil),
    do: stick_after_merge(ticket, "merge conflict in #{Enum.join(conflict.paths, ", ")}")

  defp leave_merging(ticket, workflow, conflict, target) do
    edge = Workflow.conflict_transition(workflow, ticket.state, ticket.state)

    Multi.new()
    |> Multi.run(:open, fn repo, _changes -> lock_uncancelled(repo, ticket.id) end)
    |> Multi.merge(fn %{open: open} ->
      put_conflict(Multi.new(), open, workflow, edge, ticket.state, conflict, :system, nil)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: moved}} ->
        Events.notify(moved.id)
        moved

      {:error, :open, _cancelled, _changes} ->
        ticket

      {:error, _step, reason, _changes} ->
        stick_after_merge(
          ticket,
          "merge conflict in #{Enum.join(conflict.paths, ", ")}, " <>
            "and could not move to #{target}: #{inspect(reason)}"
        )
    end
  end

  defp stick_after_merge(ticket, reason) do
    case stick(ticket, reason) do
      {:ok, stuck} -> stuck
      {:error, _reason} -> ticket
    end
  end

  defp actor(who), do: Forge.Actor.of(who)
end
