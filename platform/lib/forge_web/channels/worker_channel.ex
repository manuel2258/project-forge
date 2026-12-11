defmodule ForgeWeb.WorkerChannel do
  @moduledoc """
  One channel per worker, `worker:<id>`. Everything the platform says to a machine goes out
  through here, and everything a machine says arrives here. The protocol is
  `docs/design/worker-channel.md`; this module is its only implementation.

  Events are best-effort, terminal messages are acked after the transaction that records them
  commits, and a rejoin reconciles what the worker is running against what the platform
  believes. The reconciliation is the whole reason the join payload carries `running`.
  """

  use Phoenix.Channel

  alias Forge.{Conversations, Jobs, Workers}
  alias Forge.Jobs.Lines
  alias Forge.Workers.{Log, Updates}
  alias ForgeCore.Job.{Event, Result}
  alias ForgeCore.WorkerProtocol

  require Logger

  # **Whether the platform will talk to this machine is decided here, before anything else**:
  # its own topic; no channel of it already open — asked before anything is written, so a second
  # join, which is what a copy of a live machine's token makes, cannot touch the row, destroy the
  # machine or teach its template anything; a row that is not destroyed and a protocol this
  # platform accepts (`docs/design/worker-channel.md` § Versions). Only then is the channel
  # registered, so a refused machine is never reachable by `Workers.push/2` and never assigned
  # anything — an order no test can see, since a refused channel exits either way, and so a
  # window of milliseconds rather than a test.
  @impl true
  def join("worker:" <> worker_id, payload, socket) do
    with :ok <- mine(worker_id, socket),
         :ok <- alone(worker_id),
         :ok <- admit(worker_id, payload),
         :ok <- register(worker_id) do
      send(self(), {:after_join, payload})
      # **What this machine should be running** is in the reply, and in a refusal too: a raised
      # minimum protocol must not leave it stuck (`docs/design/worker-channel.md` § Versions).
      {:ok, %{"update" => Updates.target(Workers.get!(worker_id))}, socket}
    end
  end

  def join(_topic, _payload, _socket), do: {:error, %{reason: "unknown_topic"}}

  defp mine(worker_id, socket) do
    if worker_id == socket.assigns.worker_id,
      do: :ok,
      else: {:error, %{reason: "not_your_worker"}}
  end

  defp admit(worker_id, payload) do
    case Workers.admit(worker_id, if(is_map(payload), do: payload, else: %{})) do
      :ok ->
        :ok

      {:error, {:protocol, protocol}} ->
        {:error,
         %{
           reason: "protocol",
           protocol: protocol,
           minimum: WorkerProtocol.minimum(),
           current: WorkerProtocol.current(),
           update: Updates.target(Workers.get!(worker_id))
         }}

      # The operating system a machine named is not one this platform knows
      # (`Workers.admit/2`): the word it sent is on its row's log, not echoed back to it.
      {:error, {:os, _value}} ->
        {:error, %{reason: "os"}}

      {:error, reason} ->
        {:error, %{reason: to_string(reason)}}
    end
  end

  defp alone(worker_id) do
    if Workers.connected?(worker_id),
      do: {:error, %{reason: "already_connected"}},
      else: :ok
  end

  defp register(worker_id) do
    case Workers.connected(worker_id) do
      :ok -> :ok
      {:error, _reason} -> {:error, %{reason: "already_connected"}}
    end
  end

  @impl true
  def handle_info({:after_join, payload}, socket) do
    case Workers.get!(socket.assigns.worker_id) do
      # Retired between the join's check and the registration, when a `:retired` had no channel
      # to reach: the row is read again here, after the channel is reachable, and the channel
      # closes itself.
      %{status: :destroyed} ->
        {:stop, {:shutdown, :retired}, socket}

      worker ->
        {:ok, _worker} = Workers.touch(worker)
        Log.record(worker.id, "joined", :info, joined(worker))
        # **A join that does not say it is unhealthy clears the mark**, and nothing else does
        # (`docs/design/worker-channel.md` § An unhealthy machine). One that says so keeps it; its
        # `unhealthy` message follows, and that is what the platform answers.
        unless is_map(payload) and Map.has_key?(payload, "unhealthy"), do: Workers.healthy(worker)
        reconcile(worker.id, payload["running"] || [])
        {:noreply, assign(socket, :joined, true)}
    end
  end

  # The platform's side of `Workers.push/2`. Nothing else in the platform knows how to reach
  # a machine, so nothing else can forget the worker might not be there.
  #
  # **Not to a machine that has said it is unhealthy.** The scheduler read the row before the
  # mark, and the channel handles the mark and the assignment one after the other: whichever
  # comes second finds the other done. So an assignment that reaches a marked machine goes back
  # to the queue here, as the machine's running jobs did — the worker would drop it, and it would
  # sit `running` on a machine that will never report it.
  #
  # Only while the job is still this machine's to run: the mark requeues what is running here, and
  # an assignment queued behind it may be for a job that is already back in the queue — or placed
  # somewhere else since, which a second requeue would pull off a machine that is running it.
  def handle_info({:assign, assignment}, socket) do
    mine = socket.assigns.worker_id

    case Workers.get!(mine) do
      %{unhealthy_at: nil, updating_at: nil} ->
        push(socket, "assign", assignment)

      worker ->
        # Marked unhealthy, or stopping for an update (`docs/design/worker-tier.md` § Updating a
        # permanent machine): either way the worker would drop it.
        reason = if worker.unhealthy_at, do: :worker_unhealthy, else: :worker_updating

        with %{worker_id: ^mine, status: :running} <- Jobs.get(assignment["job_id"]),
             do: Jobs.requeue(assignment["job_id"], reason)
    end

    {:noreply, socket}
  end

  # The owner's switch or *Update now*, from `Forge.Workers.Updates`: what this machine should be
  # running, or nothing. The channel only carries it.
  def handle_info({:update, %{"target" => _target} = payload}, socket) do
    push(socket, "update", payload)
    {:noreply, socket}
  end

  # A person or a token looking into a ticket's command copy (`Forge.Explore`): the request is
  # pushed to the machine with a `ref`, and the answer is sent back to whoever asked, by this
  # connection and no other — `handle_in("explored", …)` only answers a ref it holds. The asker is
  # monitored so a page that closed does not leave its ref held.
  def handle_info({:explore, ref, pid, payload}, socket) when is_binary(ref) and is_pid(pid) do
    monitor = Process.monitor(pid)
    push(socket, "explore", Map.put(payload, "ref", ref))
    {:noreply, assign(socket, :explores, Map.put(held_explores(socket), ref, {pid, monitor}))}
  end

  # The asker gave up waiting: a late answer has nobody to go to.
  def handle_info({:explore_cancel, ref}, socket), do: {:noreply, forget_explore(socket, ref)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, socket) do
    explores = for {ref, {_pid, ^monitor}} <- held_explores(socket), do: ref
    {:noreply, Enum.reduce(explores, socket, &forget_explore(&2, &1))}
  end

  def handle_info({:cancel, job_id, reason}, socket) do
    push(socket, "cancel", %{"job_id" => job_id, "reason" => to_string(reason)})
    {:noreply, socket}
  end

  # A conversation is spoken to while it runs. `Forge.Conversations` sends these; the channel
  # only carries them, as it carries an assignment.
  def handle_info({message, %{"job_id" => _id} = payload}, socket)
      when message in ["message", "interrupt", "close"] do
    push(socket, message, payload)
    {:noreply, socket}
  end

  # The row was destroyed — retired from the workers page or the command line, lost, or refused —
  # and a connection outlives its row. The jobs still running there are cancelled first: a
  # retired permanent machine goes on running, and a requeued job would otherwise run on it and
  # again elsewhere. Then the channel closes, so the machine's next join meets the row as it now
  # is (`docs/design/worker-channel.md` § Authentication).
  def handle_info({:retired, jobs}, socket) do
    for job_id <- jobs, do: push(socket, "cancel", %{"job_id" => job_id, "reason" => "retired"})
    {:stop, {:shutdown, :retired}, socket}
  end

  @impl true
  def handle_in("ready", payload, socket) do
    worker = Workers.get!(socket.assigns.worker_id)
    {:ok, _worker} = Workers.ready(worker, payload)
    {:reply, :ok, socket}
  end

  def handle_in("heartbeat", _payload, socket) do
    {:ok, _worker} = socket.assigns.worker_id |> Workers.get!() |> Workers.touch()
    {:reply, :ok, socket}
  end

  # How full the machine is, for the workers page, kept as this channel's registry value and
  # written nowhere else — **not a heartbeat**, so it does not touch the row, and unacked like an
  # event because the next one is seconds away (`docs/design/worker-channel.md` § Live figures).
  def handle_in("stats", payload, socket) do
    if is_map(payload), do: Workers.put_stats(socket.assigns.worker_id, payload)
    {:noreply, socket}
  end

  # Where the machine's update has got to (`docs/design/worker-channel.md` § Messages), and what
  # fills its disk. Unacked, like `stats` and the log: the next report restates it, and a lost one
  # costs a stale line on a page — except `pausing`, whose loss leaves the platform assigning to a
  # machine that drops it until its next report or join.
  def handle_in("update", payload, socket) do
    Updates.record(socket.assigns.worker_id, payload)
    {:noreply, socket}
  end

  def handle_in("disk", payload, socket) do
    Updates.record_disk(socket.assigns.worker_id, payload)
    {:noreply, socket}
  end

  # A line the machine wrote about itself (`docs/design/worker-log.md`), unacked like `stats` and
  # bounded field by field by `Log.accept/2`. The socket, not the payload, says whose it is.
  def handle_in("log", payload, socket) do
    if is_map(payload), do: Log.accept(socket.assigns.worker_id, payload)
    {:noreply, socket}
  end

  # A running command's output, each line with its time (`Forge.Jobs.Lines`). Unacked: the worker
  # sends the lines it still has again after it joins, so a lost batch is made good, and
  # `Lines.put/3` drops what it holds. **Only the worker running the command, and only while it
  # runs**: anything else is dropped, so a machine cannot write into another's command page or
  # fill memory for a job that has ended.
  def handle_in("lines", %{"job_id" => job_id, "from" => from, "lines" => lines}, socket)
      when is_binary(job_id) do
    with :ok <- owns(socket, job_id),
         %{kind: :command, status: :running} <- Jobs.get(job_id) do
      Lines.put(job_id, from, lines)
    end

    {:noreply, socket}
  end

  # What a machine answers to an `explore`, unacked. Only to a ref this connection holds: the
  # machine that was asked is the only one that may answer (`Forge.Explore`).
  def handle_in("explored", %{"ref" => ref} = payload, socket) when is_binary(ref) do
    case Map.get(held_explores(socket), ref) do
      {pid, _monitor} ->
        send(pid, {:explored, ref, Map.take(payload, ["ok", "error", "progress"])})
        {:noreply, if(payload["progress"], do: socket, else: forget_explore(socket, ref))}

      nil ->
        {:noreply, socket}
    end
  end

  # Best-effort, and unacked: a lost event costs a line in the timeline, never a decision. Nor
  # is a lost one detectable — the worker sends no sequence, so a gap and a quiet job look the
  # same (`docs/design/worker-channel.md` § Delivery).
  def handle_in("event", %{"job_id" => job_id} = payload, socket) do
    with :ok <- owns(socket, job_id),
         {:ok, event} <- Event.from_map(payload["event"] || %{}) do
      Jobs.record_harness_event(job_id, event)
    else
      {:error, :not_your_job} -> :ok
      :error -> Logger.warning("worker sent an event with no type for job #{job_id}")
    end

    {:noreply, socket}
  end

  # A run whose credential is limited asks for another (`docs/design/worker-channel.md` § Protocol
  # 19). **The reply is the answer**: the new credential, sealed for this worker and this job, or
  # none — which is every refusal, and records nothing (`Forge.Jobs.Swap.answer/3`). Asked after
  # `owns/2` like every message about a job, and a machine that is not the job's gets *none* and not
  # an error, so a worker cannot tell which jobs exist.
  def handle_in("credential_wanted", %{"job_id" => job_id, "ref" => ref} = payload, socket)
      when is_binary(job_id) and is_binary(ref) do
    credential =
      case owns(socket, job_id) do
        :ok -> Jobs.Swap.answer(job_id, socket.assigns.worker_id, payload)
        {:error, :not_your_job} -> nil
      end

    {:reply, {:ok, %{"ref" => ref, "credential" => credential}}, socket}
  end

  def handle_in("result", %{"job_id" => job_id, "result" => result}, socket) do
    ack(
      with(
        :ok <- owns(socket, job_id),
        do:
          job_id
          |> record(Result.from_map(result))
          |> unless_refused(socket, job_id, "result", harness_of(result))
      ),
      socket
    )
  end

  # Acked after the transaction commits, like a result, because it carries the turn's cost and
  # the cost is what the daily cap is computed from. Idempotent on `(job_id, session, turn)`
  # (`Conversations.record_turn/2`): the worker re-sends until it is acked, so the platform has to
  # be able to hear the same turn twice.
  def handle_in("turn", %{"job_id" => job_id} = payload, socket) do
    ack(with(:ok <- owns(socket, job_id), do: record_turn(job_id, payload)), socket)
  end

  # Acked like a turn, because nothing but a later `job.started` places a queued message otherwise: a
  # delivery lost to a restart leaves the message drawn last for the rest of the process
  # (`docs/design/worker-channel.md` § Protocol 15). Idempotent on the message
  # (`Jobs.record_delivery/2`).
  def handle_in("delivered", %{"job_id" => job_id, "message_id" => message_id}, socket)
      when is_binary(message_id) do
    ack(with(:ok <- owns(socket, job_id), do: Jobs.record_delivery(job_id, message_id)), socket)
  end

  def handle_in("hibernated", %{"job_id" => job_id} = payload, socket) do
    ack(
      with(
        :ok <- owns(socket, job_id),
        :ok <- still_its(socket, job_id, "hibernated"),
        do:
          job_id
          |> hibernate(payload)
          |> unless_refused(socket, job_id, "hibernation", harness_of(payload["result"]))
      ),
      socket
    )
  end

  def handle_in("failed", %{"job_id" => job_id} = payload, socket) do
    ack(
      with(
        :ok <- owns(socket, job_id),
        :ok <- still_its(socket, job_id, "failed"),
        do:
          job_id
          |> Jobs.fail({:worker, payload["reason"]}, steps: payload["steps"])
          |> unless_refused(socket, job_id, "failure")
      ),
      socket
    )
  end

  # The machine can run nothing more: its systemd stopped answering. Acked like a terminal
  # message, and **the reply is the decision**, which the worker acts on — it reboots only on a
  # yes, and only if it is itself a machine a driver made (`docs/design/worker-channel.md` § An
  # unhealthy machine).
  def handle_in("unhealthy", payload, socket) do
    reason = if is_map(payload), do: payload["reason"]
    {:ok, answer} = Workers.unhealthy(socket.assigns.worker_id, reason)
    {:reply, {:ok, %{"reboot" => answer.reboot, "why" => answer.why}}, socket}
  end

  def handle_in(message, _payload, socket) do
    Logger.warning("worker #{socket.assigns.worker_id} sent unknown message #{inspect(message)}")
    {:reply, {:error, %{reason: "unknown_message"}}, socket}
  end

  @impl true
  def terminate(reason, socket) do
    # The row stays; only the connection went. What happens to its jobs is the timeout's
    # decision, not the socket's: a worker that reconnects in two seconds has lost nothing.
    Logger.info("worker #{socket.assigns.worker_id} disconnected")

    # **Only a channel that joined says it left.** A refused join ends here too, and its refusal
    # is the line; a `disconnected` after it would be a connection that never was.
    if socket.assigns[:joined] do
      {level, why} = parting(reason)
      Log.record(socket.assigns.worker_id, "disconnected", level, why)
    end
  end

  defp held_explores(socket), do: Map.get(socket.assigns, :explores, %{})

  defp forget_explore(socket, ref) do
    case Map.pop(held_explores(socket), ref) do
      {{_pid, monitor}, rest} ->
        Process.demonitor(monitor, [:flush])
        assign(socket, :explores, rest)

      {nil, _same} ->
        socket
    end
  end

  defp joined(worker) do
    "release #{worker.release || "unknown"}, build #{worker.build || "unknown"}, protocol " <>
      "#{worker.protocol}"
  end

  # **A shutdown is how a channel ends, and not news**: any `{:shutdown, _}`, which is what Phoenix
  # hands a channel when its transport goes — `:peer_closed` and `:local_closed` from the socket
  # server, `:draining` from a restart — and not only the reasons `Phoenix.ChannelTest` makes.
  # Anything else is a crash, and says only what kind: the stack trace is the platform's and this
  # page is the machine owner's, so the journal keeps it.
  defp parting(:shutdown), do: {:info, "the platform shut down"}
  defp parting({:shutdown, why}), do: {:info, shutdown(why)}
  defp parting({reason, stack}) when is_list(stack), do: {:warning, "crashed: #{kind(reason)}"}
  defp parting(reason), do: {:warning, "ended: #{kind(reason)}"}

  defp shutdown(:peer_closed), do: "the machine closed the connection"
  defp shutdown(:local_closed), do: "the platform closed the connection"
  defp shutdown(:closed), do: "the connection closed"
  defp shutdown(:left), do: "left the channel"
  defp shutdown(:retired), do: "closed by the platform: the row was retired"
  defp shutdown(:draining), do: "the platform is restarting"
  defp shutdown(why), do: "shut down: #{kind(why)}"

  defp kind(%{__exception__: true} = exception), do: inspect(exception.__struct__)
  defp kind(reason) when is_atom(reason), do: inspect(reason)

  defp kind(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: inspect(elem(reason, 0))

  defp kind(_reason), do: "an error"

  # A second `result` for a job already recorded is acked and dropped. The worker retries
  # until it is acked, so the platform has to be able to hear the same thing twice.
  defp record(job_id, result) do
    case Jobs.complete(job_id, result) do
      {:ok, _job} -> :ok
      {:error, :already_recorded} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_turn(job_id, payload) do
    case Jobs.get!(job_id) do
      %{kind: :chat} = chat -> Conversations.record_turn(chat, payload)
      %{} -> {:error, :not_a_conversation}
    end
  end

  # A conversation ending is not a job hibernating: a job resumes from its branch and its
  # manifest, a conversation waits for a person. They arrive on the same message because from
  # the worker's side both are "it stopped without a result".
  defp hibernate(job_id, payload) do
    case Jobs.get!(job_id) do
      %{kind: :chat} = chat ->
        Conversations.ended(chat, payload["commit"], payload["reason"], result: payload["result"])

      %{} ->
        Jobs.hibernate(
          job_id,
          payload["commit"],
          payload["reason"],
          payload["result"],
          payload["kept"]
        )
    end
  end

  # The socket says which worker this is; nothing said the job was that worker's. Every write
  # above addresses a job by an id off the wire, so each one asks. Without this a single worker
  # token finishes, fails, hibernates or writes artifacts into *any* job on the node, and forges
  # events into any project's timeline — which is exactly the blast radius
  # `docs/design/worker-channel.md` § Topic promises a leaked token does not have.
  defp owns(socket, job_id) do
    mine = socket.assigns.worker_id

    case Jobs.get(job_id) do
      %{worker_id: ^mine} ->
        :ok

      _not_ours ->
        Logger.warning("worker #{mine} addressed job #{inspect(job_id)}, which is not its own")
        {:error, :not_your_job}
    end
  end

  # **A run the platform has given up on does not get to end the job**
  # (`docs/design/worker-channel.md` § Delivery). A job that is back in the queue, waiting on a
  # person or parked is not running anywhere this report could be about: the platform re-queued it
  # — the machine was lost, unhealthy or retired, or a rejoin did not list it — or a person
  # reopened the conversation, and a run of it will be scheduled again. Recorded, a `failed`
  # finished a workflow job as an error, a `hibernated` left it where nothing resumes it, and a
  # reopened chat's old ending put it back to sleep; so the report is acked, which ends its
  # retries, and dropped. A `result` is not asked this (`Jobs.complete/2` records a late answer on
  # purpose), and a dormant chat's ending still lands: dormant is `hibernated`.
  #
  # **Named by the statuses that are heard, not the ones that are not**, so a status added later is
  # dropped until somebody decides otherwise. Running is the report's own; hibernated and finished
  # are answered by the operations themselves — a re-sent report, a chat ending while dormant, a
  # cancelled ticket's run settling what it spent. **It narrows the race and does not close it:** a
  # job re-queued and placed on the same machine again in the milliseconds before a stale report is
  # read is `running`, and the report lands on the new run. Only a run identity in the protocol
  # would tell them apart.
  defp still_its(socket, job_id, message) do
    case Jobs.get(job_id) do
      %{status: status} when status in [:running, :hibernated, :finished] ->
        :ok

      %{status: status} ->
        Logger.info(
          "worker #{socket.assigns.worker_id} reported #{message} for job #{job_id}, which is " <>
            "#{status} and not running there; a run the platform gave up on, dropped"
        )

        {:ok, :dropped}
    end
  end

  # **A terminal message the platform cannot store does not leave the job running** (ticket 88). The
  # worker forgets a message once it is answered, whatever the answer, so a refusal here is the last
  # the platform hears of the run: `Jobs.abandon/5` ends the job in `error`, lets the machine go and
  # sticks the ticket with the reason, and the message is then answered as recorded. It runs only
  # after `owns/2` (every caller has asked) and, inside, only for a job still `running` on this
  # worker, so a finished job, a re-queued one or another worker's is left alone and the refusal
  # stands. The changeset itself is logged here and nowhere a person reads.
  #
  # **`:already_recorded` is excluded only to save a second log line**: `Jobs.abandon/5` would
  # ignore that finished job all the same, so removing the exclusion changes nothing a test can see
  # (an equivalent mutant, and no test pretends otherwise).
  defp unless_refused(outcome, socket, job_id, message, harness \\ nil)

  defp unless_refused({:error, reason} = refused, socket, job_id, message, harness)
       when reason not in [:not_your_job, :already_recorded] do
    Logger.error(
      "worker #{socket.assigns.worker_id} #{message} for job #{job_id} not recorded: " <>
        inspect(reason)
    )

    case Jobs.abandon(job_id, socket.assigns.worker_id, message, reason, harness) do
      :ok -> :ok
      :ignored -> refused
    end
  end

  defp unless_refused(recorded, _socket, _job_id, _message, _harness), do: recorded

  # What a refused message said the run spent and the login it refreshed: the harness part of a
  # result, or of the `result` a hibernation carries.
  defp harness_of(%{"harness" => %{} = harness}), do: harness
  defp harness_of(_payload), do: nil

  defp ack(:ok, socket), do: {:reply, :ok, socket}
  defp ack({:ok, _anything}, socket), do: {:reply, :ok, socket}

  defp ack({:error, reason}, socket) do
    Logger.error("worker #{socket.assigns.worker_id} message failed: #{inspect(reason)}")
    {:reply, {:error, %{reason: "not_recorded"}}, socket}
  end

  # Platform says running, worker does not have it: the run is gone — the machine rebooted,
  # the release restarted, the slice was killed — so the job is re-queued and scheduled
  # afresh. The other direction is a job the platform does not have running there — finished,
  # back in the queue, waiting, parked, or running elsewhere — which the worker is told to stop
  # (`docs/design/worker-channel.md` § Reconnection).
  defp reconcile(worker_id, running) do
    theirs = MapSet.new(running, fn job -> job["job_id"] end)
    ours = MapSet.new(Jobs.running_on(worker_id), & &1.id)

    Enum.each(MapSet.difference(ours, theirs), fn job_id ->
      Logger.warning("worker #{worker_id} rejoined without job #{job_id}; re-queueing it")
      Jobs.requeue(job_id, :worker_lost_job)

      Log.record(
        worker_id,
        "job.lost",
        :warning,
        "rejoined without a job the platform had running here; requeued it",
        job_id: job_id
      )
    end)

    Enum.each(MapSet.difference(theirs, ours), fn job_id ->
      Workers.push(worker_id, {:cancel, job_id, why_stop(job_id)})
    end)
  end

  # **A job its ticket's cancel finished is told so again**, if that `cancel` never reached the
  # machine — it was away when the ticket was cancelled, and `Workers.push/2` had no channel to
  # send it on. As `ticket_cancelled` the worker reports the run, which is how the platform settles
  # what it spent (`Jobs.hibernate/4`); as `not_ours` it would report nothing. Everything else is
  # a run the platform has given up on.
  defp why_stop(job_id) do
    case Jobs.get(job_id) do
      %{status: :finished, outcome: :cancelled} -> :ticket_cancelled
      _gone_or_not_its -> :not_ours
    end
  end
end
