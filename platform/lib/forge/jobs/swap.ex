defmodule Forge.Jobs.Swap do
  @moduledoc """
  Moves a running job or chat to another credential in place, when its own is limited and another in
  the project's pool is free (`docs/design/credentials.md` § Swapping a credential in place). The
  worker keeps the machine, the checkout and the harness session and starts the harness again on
  the credential this returns; the platform records the move.

  **`answer/3` is the whole of it**, and it answers *no credential* (`nil`) for everything it will
  not do, recording nothing. It is asked by `ForgeWeb.WorkerChannel`, after the channel's own
  `owns/2`, and it checks everything again because a machine's word is not a fact:

    * the worker speaks protocol 19 (`@swap_protocol`);
    * the job is `running` on *this* worker with a live run there, is not a command, and its
      ticket is not on hold (a chat has no ticket gate, as `Forge.Jobs.pending/2` has none);
    * **the report the request carries blocks** by `ForgeCore.RateLimit`, the rule the worker
      triggered by and the windows read — never taken on the worker's word that it was limited;
    * and the pick (`Forge.Credentials.for_job/2`, steps 1–4 of § How a job picks) finds a free
      credential *after the blocking report is recorded*, which is what drops the one that blocked.

  **One transaction with the job's row locked.** The report is recorded as `job.rate_limited` is for
  a re-queued run, now with the `run_id` it ended; a Codex login comes back through
  `Credentials.put_renew/3` **before the run closes**, while it is live; the old run is closed with
  what it used **on the old credential**; a new run opens on the new one, on the same worker and
  with the old run's extension; `jobs.credential_id` moves; and `job.credential_changed` names both
  and the request's `ref`. The new credential is sealed for the worker inside the transaction, so
  one that will not open rolls the swap back.

  **A request is answered by its `ref`**: one already swapped for is sealed again, for as long as
  its credential is still the job's live one on this worker, and nothing is recorded twice. The
  worker asks again after a rejoin until it is answered, and a platform restart (every landing
  causes one) must not strand a swap or make a second one.

  Never touches the worker's slot (`Forge.Workers.release/1`) or the job's tokens: the job keeps its
  machine and goes on.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.{Credentials, Events, Repo}
  alias Forge.Events.Event
  alias Forge.Jobs.{Job, Run, Runs}
  alias Forge.Tickets.Ticket
  alias Forge.Workers
  alias Forge.Workers.Worker

  # The first worker protocol that asks. Fixed once true, like `Forge.Explore`'s, and not
  # `ForgeCore.WorkerProtocol.current/0`, which moves.
  @swap_protocol 19

  @doc "The first worker protocol that asks for a credential."
  @spec swap_protocol() :: pos_integer()
  def swap_protocol, do: @swap_protocol

  @typedoc "The credential as a worker receives it (`Forge.Credentials.for_wire/3`)."
  @type wire :: %{String.t() => String.t()}

  @doc """
  The credential `job_id` is to continue on, sealed for `worker_id`, or `nil` for *no credential*.
  `request` is what the worker sent: `"ref"`, `"rate_limit"` (the stopped part's last window
  report) and `"harness"` (what that part used, and a Codex login it returns).
  """
  @spec answer(String.t(), String.t(), map()) :: wire() | nil
  def answer(job_id, worker_id, request) when is_binary(job_id) and is_map(request) do
    with %Worker{protocol: protocol} = worker when is_integer(protocol) <-
           Workers.get(worker_id),
         true <- protocol >= @swap_protocol,
         ref when is_binary(ref) and byte_size(ref) in 1..128 <- request["ref"],
         {:ok, job, wire, was} <- transact(job_id, worker, ref, request) do
      Events.notify_changed(job)
      # The credential it left is drawn on `/usage` too: its run closed, and a repeated answer
      # leaves it where it was (`Events.notify_credentials/1` drops nothing but nils and repeats).
      Events.notify_credentials([was])
      wire
    else
      _no_credential -> nil
    end
  end

  def answer(_job_id, _worker_id, _request), do: nil

  defp transact(job_id, worker, ref, request) do
    result =
      Repo.transaction(fn ->
        job = lock(job_id)

        with true <- live?(job, worker),
             true <- not_held?(job),
             {:ok, run} <- live_run(job, worker) do
          {job_after, wire} = decide(job, run, worker, ref, request)
          {job_after, wire, job.credential_id}
        else
          _refused -> Repo.rollback(:refused)
        end
      end)

    case result do
      {:ok, {job, wire, was}} -> {:ok, job, wire, was}
      {:error, _refused} -> :error
    end
  end

  # A request already answered is answered again with what it was given; a new one is a swap.
  defp decide(job, run, worker, ref, request) do
    case swapped_for(job, ref) do
      nil -> swap(job, run, worker, ref, request)
      credential_id -> again(job, run, worker, credential_id)
    end
  end

  # The job's row, locked: a result, a cancel or a second request waits for this one.
  defp lock(job_id) do
    case Ecto.UUID.cast(job_id) do
      {:ok, id} -> Repo.one(from j in Job, where: j.id == ^id, lock: "FOR UPDATE")
      :error -> nil
    end
  end

  # **Running here, and a job that has a harness.** A cancelled ticket's job is finished and so is
  # not running; a command has no credential to swap.
  # The match of the job's worker to the asking one is held a second time by `live_run/2`, which
  # reads only a run of this worker: removing the match here changes no answer (an equivalent mutant,
  # said so that nobody writes a test that cannot fail). It stays because this is the place that says
  # *whose job it is*.
  defp live?(
         %Job{status: :running, kind: kind, worker_id: worker_id, credential_id: credential},
         %{
           id: worker_id
         }
       )
       when kind in [:workflow, :chat] and is_binary(credential),
       do: true

  defp live?(_job, _worker), do: false

  # A workflow job's ticket on hold is not swapped: it ends as it does today and waits for the
  # release (`workflow-grammar-v1.md` § Holding a ticket). Read `FOR SHARE`, as `Forge.Jobs` reads it
  # at a start, so a hold committed meanwhile makes one of the two wait for the other.
  defp not_held?(%Job{kind: :chat}), do: true

  defp not_held?(%Job{ticket_id: nil}), do: true

  defp not_held?(%Job{ticket_id: ticket_id}) do
    Repo.one(from t in Ticket, where: t.id == ^ticket_id, lock: "FOR SHARE", select: t.held_at) ==
      nil
  end

  defp live_run(%Job{id: job_id}, %Worker{id: worker_id}) do
    case Repo.one(
           from r in Run,
             where: r.job_id == ^job_id and r.worker_id == ^worker_id and is_nil(r.finished_at),
             order_by: [desc: r.started_at, desc: r.inserted_at],
             limit: 1
         ) do
      nil -> :none
      run -> {:ok, run}
    end
  end

  @counted ~w(usage tokens models cost_usd turns claude_usage credential_return)

  @doc """
  A run's harness summary with what a swap already counted taken out, and whether one did: a result
  or an ending that names a `credential_request` the platform swapped for (the worker did not take
  the answer, `credentials.md` § Swapping a credential in place) reports a part whose usage, turns
  and returned login were all recorded when the request was answered, so adding them again would
  count them twice. Anything else is returned as it came.
  """
  @spec netted(String.t(), map() | nil) :: {map() | nil, boolean()}
  def netted(job_id, %{"credential_request" => ref} = harness) when is_binary(ref) do
    if swapped_for(job_id, ref), do: {Map.drop(harness, @counted), true}, else: {harness, false}
  end

  def netted(_job_id, harness), do: {harness, false}

  @doc "`netted/2` of the `\"harness\"` in a result as a worker sends it (a map of strings), whole."
  @spec netted_result(String.t(), map() | nil) :: map() | nil
  def netted_result(job_id, %{"harness" => %{} = harness} = result),
    do: Map.put(result, "harness", job_id |> netted(harness) |> elem(0))

  def netted_result(_job_id, result), do: result

  # The credential a swap for this `ref` moved the job to, if one did.
  defp swapped_for(%Job{id: job_id}, ref), do: swapped_for(job_id, ref)

  defp swapped_for(job_id, ref) do
    Repo.one(
      from e in Event,
        where: e.job_id == ^job_id and e.type == "job.credential_changed",
        where: fragment("?->>'request'", e.payload) == ^ref,
        select: fragment("?->>'to'", e.payload),
        limit: 1
    )
  end

  # A request already swapped for: the same credential, sealed again, **only while it is still the
  # job's credential and its run is the live one** — a swap that was since followed by another or by
  # the end of the run is not repeated for a request that is old.
  defp again(
         %Job{credential_id: credential_id} = job,
         %Run{credential_id: credential_id},
         worker,
         credential_id
       ) do
    {job, wire!(credential_id, worker, job)}
  end

  defp again(_job, _run, _worker, _other), do: Repo.rollback(:superseded)

  defp swap(job, run, worker, ref, request) do
    now = DateTime.utc_now(:second)
    report = request["rate_limit"]
    harness = if is_map(request["harness"]), do: request["harness"], else: %{}

    # Blocks by the one rule, **read as the platform's own**: a request whose report does not block
    # is not a limit, whatever the worker believes.
    unless Credentials.blocks_until(report, now), do: Repo.rollback(:not_limited)

    figure = Runs.figure(harness)

    # 1. The blocking report, stamped with the old credential as every report is: the pick reads it.
    {:ok, _event} =
      Events.append("job.rate_limited", {:job, job.id}, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{
          "credential_id" => job.credential_id,
          "rate_limit_type" => text(report["rate_limit_type"]),
          "status" => text(report["status"]),
          "resets_at" => whole(report["resets_at"]),
          "run_id" => run.id
        }
      })

    # 2. A login the stopped part handed back, **before the run closes**: it is live while it is
    # asked, and a return that arrives after its run ended is the stale one the rule refuses.
    {:ok, _renewal} =
      Ecto.Multi.new()
      |> Credentials.put_renew(job, harness["credential_return"])
      |> Repo.transaction()

    # 3. The old run is closed with what it used, on the old credential. A chat's turns have set it.
    close_old(job, run, figure, harness, now)

    # 4. The pick, which sees the report recorded above and so drops the credential that blocked.
    new =
      case Credentials.for_job(job, now) do
        {:ok, %{id: id} = credential} when id != job.credential_id -> credential
        _nothing_free -> Repo.rollback(:nothing_free)
      end

    # 5. The new run, on the same worker, carrying the old run's extension. The index on live
    # exclusive runs can still say no — an `assign` took the login between the pick and here — and
    # that is what a pick that found nothing free is: the answer is *none*, as `Forge.Jobs.assign/2`
    # answers the same refusal *held*, and nothing of this swap is kept.
    case open_new(job, run, worker, new, after_run(run, now)) do
      {:ok, _run} -> :ok
      {:error, %Ecto.Changeset{}} -> Repo.rollback(:nothing_free)
    end

    # 6. The job moves, and says so.
    moved = move(job, new, harness, figure)

    {:ok, _event} =
      Events.append("job.credential_changed", :system, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{"from" => job.credential_id, "to" => new.id, "request" => ref}
      })

    {moved, wire!(new.id, worker, job)}
  end

  # A workflow job's request reports what the run used; a chat's turns have already set it
  # (`Forge.Jobs.Runs.record/3`), so it is closed as it stands.
  defp close_old(%Job{kind: :workflow}, run, figure, harness, now) do
    resumed = if is_boolean(Runs.resumed(harness)), do: [resumed: Runs.resumed(harness)], else: []

    {1, _} =
      Repo.update_all(from(r in Run, where: r.id == ^run.id),
        set:
          [
            finished_at: now,
            tokens: figure[:tokens],
            models: figure[:models],
            claude_cost_usd: figure[:claude_cost_usd]
          ] ++ resumed,
        inc: [usage: figure.usage]
      )
  end

  defp close_old(%Job{kind: :chat}, run, _figure, _harness, now) do
    {1, _} = Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [finished_at: now])
  end

  # **Strictly after the run it follows**: runs are ordered by their start, which is kept to the
  # second, and a swap in the very second the run began (a limit that was already in force) would
  # leave two runs the order cannot tell apart, and the next report on the old one.
  defp after_run(%Run{started_at: %DateTime{} = started}, now) do
    if DateTime.compare(now, started) == :gt, do: now, else: DateTime.add(started, 1, :second)
  end

  # An equivalent mutant: a run is inserted with its start (`Forge.Jobs.assign/2`), so a live one
  # always matches the clause above; this keeps a malformed row from crashing a swap.
  defp after_run(_run, now), do: now

  defp open_new(job, run, worker, credential, now) do
    %Run{
      job_id: job.id,
      worker_id: worker.id,
      extension_id: run.extension_id,
      credential_id: credential.id,
      exclusive: Forge.Harness.traits(credential.harness, credential.kind).exclusive,
      started_at: now
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:credential_id,
      name: :job_runs_one_live_exclusive_index,
      message: "is held by another run"
    )
    |> Repo.insert()
  end

  # What the part used is added to the job and to its ticket **at the swap, once**: the result that
  # ends the run adds only what is left (`Forge.Jobs.complete/2`).
  defp move(%Job{kind: :workflow} = job, credential, harness, figure) do
    if figure.usage > 0 do
      Repo.update_all(from(t in Ticket, where: t.id == ^job.ticket_id),
        inc: [usage: figure.usage]
      )
    end

    job
    |> Job.progress_changeset(%{
      status: :running,
      credential_id: credential.id,
      turns: job.turns + whole(harness["turns"], 0),
      usage: job.usage + figure.usage,
      harness_session_id: text(harness["session_id"]) || job.harness_session_id
    })
    |> Repo.update!()
  end

  defp move(%Job{kind: :chat} = job, credential, _harness, _figure) do
    job
    |> Job.progress_changeset(%{status: job.status, credential_id: credential.id})
    |> Repo.update!()
  end

  defp wire!(credential_id, worker, job) do
    credential = Repo.get!(Forge.Credentials.Credential, credential_id)

    case Credentials.for_wire(credential, worker, job.id) do
      {:ok, wire} -> wire
      {:error, :unreadable} -> Repo.rollback(:unreadable)
    end
  end

  defp text(value) when is_binary(value), do: String.slice(value, 0, 200)
  defp text(_other), do: nil

  defp whole(value, default \\ nil)
  defp whole(value, _default) when is_integer(value) and value >= 0, do: value
  defp whole(_value, default), do: default
end
