defmodule Forge.Jobs.Scheduler do
  @moduledoc """
  Assigns pending jobs to workers that have room for them. Jobs are rows, so anything may enqueue
  one; only this process hands them out. What a previous node left running is the application's
  boot task's (`Forge.Jobs.recover/0`), not this process's.

  The gate is what the job asked for, not a count: a job is assigned only when its memory and
  cores fit what a worker has left and the worker takes its kind, because the tier rests on an
  out-of-memory build killing one job rather than the machine (`docs/design/provisioning.md`
  § The gate). A job that fits nowhere now stays pending and is offered again on the next pass;
  that is a queue, not an error, and it says why — once each time the reason changes, not once
  per pass. One that no assigned template could ever hold sticks its ticket.
  """

  use GenServer

  alias Forge.{Credentials, Engine, Jobs, Projects, Secrets, Tickets, WarmBuilds, Workers}
  alias Forge.Jobs.Job

  require Logger

  def start_link(opts), do: Forge.Server.start_link(__MODULE__, opts)

  @doc "Runs one scheduling pass now. Returns how many jobs were assigned."
  @spec tick() :: non_neg_integer()
  def tick, do: GenServer.call(Forge.Server.resolve(__MODULE__), :tick)

  @impl true
  def init(opts) do
    Forge.Server.adopt(opts)

    # **Recovery is a boot, not a restart.** This used to run here, which meant any crash in a
    # scheduling pass took every *running* conversation with it: the supervisor restarts this
    # process, `recover/0` runs again, and a chat that was mid-reply on a healthy worker goes
    # dormant. A workflow job survived that — it went back to pending and was scheduled again —
    # so the cost was invisible until conversations existed. It is `Forge.Application`'s now, and
    # happens once per node.

    # This is the process that owns the repositories on this node's filesystem, so it is where
    # the generated hooks are brought up to date — a rule that only ever reached repositories
    # created after it was written would not be enforcement at all.
    Projects.ensure_hooks()

    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:tick, _from, state), do: {:reply, assign_pending(), state}

  @impl true
  def handle_info(:tick, state) do
    assign_pending()
    schedule()
    {:noreply, state}
  end

  defp assign_pending do
    # One instant for the pass: the order the jobs are fetched in and which of them reserve are
    # the same question (`Jobs.pending/2`, `reserving?/2`), and must get the same answer.
    waited_since =
      DateTime.add(
        DateTime.utc_now(),
        -Jobs.config(:reservation_after_ms, :timer.minutes(10)),
        :millisecond
      )

    pending = Jobs.pending(Jobs.config(:max_pending_per_pass, 10), waited_since)

    # First, before anything asks for capacity: a worker the platform cannot reach still counts
    # against its template's `max_workers`, so one machine it has lost track of is one machine's
    # worth of capacity that never comes back — and with a template's `max_workers` at 1, that
    # is a queue that never moves again.
    Workers.sweep_unreachable()

    # The claims are what the jobs so far in this pass were pointed at on machines still booting,
    # so the next job does not count on the same room (`Workers.provide/3`). They start empty
    # every pass: the jobs keep their order, so each pass divides the machines the same way.
    #
    # The reservations are the machines held for a job that has waited too long, which the jobs
    # after it in the pass may not use (`docs/design/provisioning.md` § The gate). They start empty
    # too: the old job is offered first in every pass, before it holds anything against itself.
    #
    # The yields are the idle machines named to give a full template's slot up to a job they
    # cannot hold (`Workers.provide/4`). They are destroyed by the sweep below and not where they
    # were named, so a younger job in this pass that fits one still gets it.
    {assigned, _claims, _reserved, yields} =
      Enum.reduce(pending, {0, %{}, MapSet.new(), MapSet.new()}, &offer(&1, &2, waited_since))

    # **After the pass, not before it, and whatever is still pending.** Before it, the sweep
    # destroyed the very machine the pass was about to use — a machine that has just finished one
    # job and has another waiting is idle for the moment between them. So it was gated on nothing
    # being pending at all, and that gate let one job nobody can place keep every idle machine on
    # the node alive: a conversation in a project with no template waits for ever, and so does a
    # job waiting for its credentials' limits to reset, which could be a week
    # (`docs/design/credentials.md` § A limit reached mid-run). After the pass, a machine that was
    # given work is busy and out of the sweep's reach, and one that was not is idle by any measure.
    Workers.sweep_idle(yields)

    assigned
  end

  defp offer(job, {assigned, claims, reserved, yields}, waited_since) do
    # **The credential before the machine.** A job nothing can fund does not ask for capacity,
    # so an empty pool never makes a machine that could run nothing — the loop a disabled
    # template exists to stop, arriving by another door (`docs/design/credentials.md` § How a
    # job picks). `Jobs.assign/2` resolves it again, which is the answer that counts; this one
    # only decides whether to go looking for a machine at all.
    demand = demand(job)

    with :ok <- its_turn(job),
         {:ok, _credential} <- credential(job),
         :ok <- secrets(job),
         {:ok, worker} <- place(job, demand, claims, reserved) do
      {assigned + assign(job, worker), claims, reserved, yields}
    else
      # A machine is being made that will hold it: this one, or one an earlier pass asked for.
      {:creating, worker} ->
        wait(job, :creating)
        {assigned, claim(claims, worker.id, demand), reserved, yields}

      # Nothing in the project's pool can pay for this job: a person has to assign one, which
      # brings the ticket back by itself (`Engine.resume_placement/2`).
      {:error, {:no_credential, why}} ->
        stick(job, {:no_credential, why})
        {assigned, claims, reserved, yields}

      # The job names a secret its project has not set: a project admin has to set it, which
      # brings the ticket back by itself (`Forge.Secrets.set/4`, `docs/design/secrets.md`
      # § Delivery). Before a machine, like the credential, so nothing is made for it meanwhile.
      {:error, {:no_secret, _who, _names} = why} ->
        stick(job, why)
        {assigned, claims, reserved, yields}

      # No room, and no machine to be made. A job that has waited long enough holds the machines
      # that could take it once they empty, for the rest of the pass; one that would have fitted
      # on a held machine is told it is behind an older job rather than that nothing has room.
      {:error, :at_capacity} ->
        {assigned, claims, at_capacity(job, demand, reserved, waited_since), yields}

      # No room yet, but a machine past its period that cannot hold this job is giving its slot
      # up at the end of the pass: the job waits as one at capacity does, and has it next pass.
      {:yield, worker} ->
        reserved = at_capacity(job, demand, reserved, waited_since)
        {assigned, claims, reserved, MapSet.put(yields, worker.id)}

      # **No template can make this job a machine**, which is a different answer from "not
      # right now" and must not be queued as one: the ticket sticks with the reason, through
      # the mechanism an exhausted allowance already uses
      # (`docs/design/provisioning.md` § The gate). A job queued for ever against capacity
      # that will never exist is the failure this distinction prevents.
      #
      # Three of them, because what the operator does about each is different and a single
      # sentence would send them at the wrong thing. Only `:at_capacity` above is a queue.
      {:error, {:no_template, why}} ->
        stick(job, {:no_template, why})
        {assigned, claims, reserved, yields}

      # **The same wall for a job that needs Windows**, with its own words: no template ever makes
      # a Windows machine, so what the owner does is assign one, not a template
      # (`docs/design/worker-windows.md` § What it is).
      {:error, {:no_windows, why}} ->
        stick(job, {:no_windows, why})
        {assigned, claims, reserved, yields}

      # Refused by the driver, or held by `concurrent`: the job waits and is offered again next
      # pass, and the pass continues to the jobs behind it. What it does is say why, which it
      # used to drop on the floor.
      #
      # So does a job whose every credential is rate-limited, `{:limited, until}`, or switched off by
      # its owner's rules, `:off`, or both, `{:limited_or_off, until}`: time resolves that, not a
      # person, so the ticket stays active and nothing is created for it
      # (`docs/design/credentials.md` § How a job picks).
      {:error, reason} ->
        wait(job, reason)
        {assigned, claims, reserved, yields}
    end
  end

  # **A command prefers the machine holding its ticket's warm build** (`WarmBuilds.preferred_worker/1`,
  # `docs/design/provisioning.md` § Affinity on resume). That machine is taken when it has room.
  # When it has none but would take the command once it had — every other gate passes — the command
  # waits for it for `:warm_wait_ms` (two minutes) from when it became pending, and asks for no
  # machine meanwhile, so waiting never makes one. After that, or when the machine is gone, not
  # connected, not taking commands, no longer serving the project or the ticket has no usable copy,
  # it is placed as any job is. A preference never widens the gate: every machine here comes from
  # `Workers.assignable/3` and `Workers.would_take?/3`, which ask what a placement asks.
  defp place(job, demand, claims, reserved) do
    case WarmBuilds.preferred_worker(job) do
      nil -> Workers.provide(demand, job.worker_id, claims, reserved)
      preferred -> place_preferring(job, preferred, demand, claims, reserved)
    end
  end

  defp place_preferring(job, preferred, demand, claims, reserved) do
    case Workers.assignable(demand, preferred, reserved) do
      %{id: ^preferred} = worker ->
        {:ok, worker}

      _another_or_none ->
        if Workers.would_take?(demand, preferred, reserved) and warm_waiting?(job),
          do: {:error, :warm},
          else: Workers.provide(demand, preferred, claims, reserved)
    end
  end

  defp warm_waiting?(job) do
    DateTime.diff(DateTime.utc_now(), job.updated_at, :millisecond) <
      Jobs.config(:warm_wait_ms, :timer.minutes(2))
  end

  defp at_capacity(job, demand, reserved, waited_since) do
    cond do
      # A job that has waited this long still holds the machines that could take it, but **what it
      # says is true of a Windows job too**: its reason is the Windows one (not connected, busy, its
      # tools), never "first in line" for machines that may be switched off all night.
      reserving?(job, waited_since) ->
        if demand.os == :windows, do: wait_windows(job, demand), else: wait(job, :reserving)
        MapSet.union(reserved, Workers.holders(demand))

      Workers.assignable(demand, job.worker_id) != nil ->
        wait(job, :behind)
        reserved

      demand.os == :windows ->
        wait_windows(job, demand)
        reserved

      true ->
        wait(job, :at_capacity)
        reserved
    end
  end

  defp wait_windows(job, demand) do
    {count, state} = Workers.windows_wait(demand)
    wait(job, {:windows, count, state})
  end

  # How long it has been pending, not how old it is: a resumed job that has just come back to the
  # queue has not waited, whatever its first run was. `updated_at` is when its status last
  # changed, and nothing writes the row while it is pending.
  #
  # `<=` against `<` is an equivalent mutant: the two differ only in the microsecond the row was
  # written at exactly the pass's instant, and the clock has moved between the two.
  defp reserving?(job, waited_since), do: DateTime.compare(job.updated_at, waited_since) != :gt

  # A command runs on no credential (`docs/design/commands.md` § An invocation is a job).
  defp credential(%{kind: :command}), do: {:ok, nil}
  defp credential(job), do: Credentials.for_job(job)

  # A conversation holds what is still set and says what is not (`docs/design/secrets.md`
  # § Conversations), so only a workflow job, a command or a chat step waits on a secret: a step's
  # secrets are the workflow's, listed on its state, and not the person's pick.
  defp secrets(job) do
    if job.kind == :chat and not Job.step?(job) do
      :ok
    else
      case Secrets.missing(job.project_id, job.secret_names) do
        [] -> :ok
        names -> {:error, {:no_secret, names_it(job), names}}
      end
    end
  end

  defp names_it(%{kind: :command, spec: %{"command" => %{"name" => name}}}),
    do: "the command `#{name}`"

  defp names_it(%{state: state}), do: "the state `#{state}`"

  # `may_invoke`'s `concurrent` is the scheduler's to hold: a command whose invoking job already
  # has that many of the same command running waits for one of them (`commands.md` § Limits).
  defp its_turn(%{kind: :command, parent_job_id: parent, spec: %{"command" => command}})
       when is_binary(parent) and is_integer(:erlang.map_get("concurrent", command)) do
    if Jobs.running_commands(parent, command["name"]) >= command["concurrent"],
      do: {:error, {:concurrent, command["concurrent"]}},
      else: :ok
  end

  defp its_turn(_job), do: :ok

  defp claim(claims, worker_id, %{memory: memory, cores: cores}),
    do: Map.update(claims, worker_id, {memory, cores}, fn {m, c} -> {m + memory, c + cores} end)

  # A chat is not the ticket's work, and a chat step's conversation is no exception (its ticket
  # waits for a person whatever happens to the machine), so a chat that cannot be placed sticks
  # nothing — not even a
  # ticket chat's ticket, whose own jobs may place perfectly well (a template can take workflow
  # jobs and refuse chats). It stays pending and says why on its own page, in the sentence the
  # ticket would have been stuck with; nothing puts it in the queue, which is the gap
  # `docs/design/provisioning.md` § The gate records.
  defp stick(%{kind: :chat} = job, why), do: wait(job, why)

  defp stick(job, why) do
    ticket = Tickets.get!(job.ticket_id)

    if ticket.status == :active do
      Logger.warning("#{inspect(why)} for job #{job.id}; sticking ticket #{ticket.number}")

      # A placement stick, which an arrival brings back: an assignment, a template enabled or
      # edited, a machine offering more (`Engine.resume_placement/2`).
      Engine.stick(ticket, reason(why), :placement)
    end

    :ok
  end

  # The sentence for a refusal, for the tests that hold what an owner is told.
  @doc false
  @spec reason_text(term()) :: String.t()
  def reason_text(why), do: reason(why)

  # What the operator has to do about it, in the sentence they will read on the ticket.
  defp reason({:no_template, :none_assigned}),
    do:
      "no worker template is assigned to this project, so there is nothing to make a machine from"

  defp reason({:no_template, :all_disabled}),
    do:
      "every worker template assigned to this project is disabled after failing to make a machine"

  # Big enough and taking this kind, from `Provisioning.could_ever_hold?/2`, so a template that
  # refuses chats is this answer for a chat however large it is. **And new enough, which that no
  # longer answers for every template**: a template naming a snapshot is still filtered on its
  # protocol there, so one speaking 4 is this answer for a job holding secrets
  # (`Jobs.protocol/1`) — but one on the mark stores its last resolution's protocol, which the
  # gate deliberately does not refuse on, and *new enough* is then `Workers.serves/2`'s to answer
  # after it has resolved. That one waits rather than sticking, with `image_too_old`'s sentence
  # below (`docs/design/provisioning.md` § Where a machine comes from).
  defp reason({:no_template, :none_fit}),
    do:
      "no worker template assigned to this project takes this kind of job, is big enough for " <>
        "it and runs a worker new enough for it"

  # A job that needs Windows, and what `Workers.provide/4` found of the project's Windows machines
  # (`Workers.windows_refusal/1`). Each ends where the owner can act; no template is mentioned,
  # since none makes a Windows machine.
  defp reason({:no_windows, :none}),
    do:
      "needs a Windows machine, and none serves this project: " <>
        "a machine's owner can assign one on Machines"

  defp reason({:no_windows, :codex}),
    do:
      "needs Codex on Windows, and Windows machines run only Claude Code: " <>
        "choose Claude Code for this state"

  defp reason({:no_windows, :kind}),
    do:
      "needs a Windows machine that takes this kind of job, and the ones serving this project " <>
        "take other kinds: their owner can change what they accept on Machines"

  defp reason({:no_windows, :protocol}),
    do:
      "needs a Windows machine with a newer worker, and the ones serving this project run an " <>
        "older one: update it by hand with this platform's Windows build"

  defp reason({:no_windows, :too_small}),
    do:
      "needs a Windows machine big enough for it, and the one serving this project offers " <>
        "less: its owner can change what it offers on Machines"

  defp reason({:no_secret, who, names}), do: Secrets.unset(who, names)

  defp reason({:no_credential, :none_assigned}),
    do:
      "no credential is assigned to this project, so nothing can pay for its jobs; " <>
        "a credential's owner assigns one to it from their account settings"

  # Why a job the pass could not place is still pending: the code `Jobs.record_wait/3` compares,
  # and the sentence drawn under the job (`docs/design/ui.md` § A job waiting for a machine).
  defp wait(job, reason) do
    {code, text} = waiting(reason)
    Jobs.record_wait(job, code, text)
  end

  defp waiting(:creating), do: {"creating", "Waiting for a machine: one is being made for it."}

  # A template at its `max_workers` — whose machines may be busy, still booting, or holding a
  # slot after a failed create until the sweep retires them — or a machine that could take it
  # once it is free.
  defp waiting(:at_capacity),
    do:
      {"at_capacity",
       "Waiting for room: the machines that could take it are busy or still starting, and no " <>
         "more may be made."}

  # The platform refused before any driver was asked: the template's provider credential is not
  # one its owner may spend. No worker row was written, so the workers page has nothing to say;
  # the words are the template's `last_error`, which the templates page draws
  # (`docs/design/provisioning.md` § The gate). Before the clause below, which would otherwise
  # send the operator to the wrong page.
  defp waiting({:create_failed, {:credential, _message}}),
    do:
      {"credential_refused",
       "Waiting for a machine: the template it would be made from names a provider credential " <>
         "it may not spend, and the templates page of whoever owns the template says why."}

  # The platform refused again before any driver was asked: the template's image speaks a worker
  # protocol this platform does not accept, from its labels or learnt from a machine refused at
  # join (`docs/design/provisioning.md` § A snapshot that speaks the wrong protocol). No worker row
  # either, so the words are the template's `last_error`, which the templates page draws.
  defp waiting({:create_failed, {:image, _message}}),
    do:
      {"image_refused",
       "Waiting for a machine: the template it would be made from names an image this platform " <>
         "cannot talk to, and the templates page of whoever owns the template says why."}

  # The driver's own words are on the worker row it refused (`Workers.create_machine/1`), which
  # the workers page draws.
  defp waiting({:create_failed, _reason}),
    do:
      {"create_failed",
       "Waiting for a machine: the provider refused to make one, and the workers page of " <>
         "whoever owns the template says why."}

  # **The snapshot the mark points at is older than this job needs**, which is not *could never
  # fit* and so does not stick the ticket: the remedy is a build, which the platform cannot see
  # coming and which no arrival inside it corresponds to. Stuck, the job would leave the pending
  # set and nothing would ever re-resolve — the operator would build the image this sentence asks
  # for and the ticket would stay stuck. Waiting, the next pass after the build makes the machine
  # (`docs/design/provisioning.md` § Where a machine comes from).
  #
  # `has` is an integer and never nil: an unlabelled snapshot is unknown rather than too old, and
  # `Provisioning.speaks?/2` lets it through to be probed, so `Workers.serves/2` cannot refuse one.
  defp waiting({:image_too_old, need, has}),
    do:
      {"image_too_old",
       "Waiting for a newer worker image: this job needs worker protocol #{need} and the " <>
         "snapshot its template follows speaks #{has}. Build one and mark it, and the next " <>
         "pass will use it; nothing needs editing."}

  # **A worker image being built in the account the template spends.** Not the template's failure
  # and not a decision for anyone, so it is quiet like every wait (`docs/design/ui.md` § A job
  # waiting for a machine). It names the templates page of whoever owns the template, where the
  # build is drawn, and the reader may not be that person. The provider's name is the template's
  # data and is the only thing here that says which kind of account it is.
  defp waiting({:image_building, provider}),
    do:
      {"image_building",
       "Waiting for a worker image: one is being built in the #{provider} account of whoever " <>
         "owns the template it would be made from, and the templates page of that person shows " <>
         "the build."}

  # The release's image is not where the platform expects it, or is not public. Nothing on this
  # node fixes that, so no page is named.
  defp waiting(:image_unpublished),
    do:
      {"image_unpublished",
       "Waiting for a worker image: this release's worker image is not published, or not " <>
         "downloadable without a login, so none can be built yet."}

  # Only a chat reaches these three: anything else sticks its ticket instead (`stick/2`).
  defp waiting({:no_template, why} = refusal),
    do: {Atom.to_string(why), "Waiting for a template: " <> reason(refusal) <> "."}

  # A chat step is never stuck for a missing Windows machine: it waits with the sentence its
  # ticket would have been stuck with (`stick/2`), and says it is waiting.
  defp waiting({:no_windows, why} = refusal),
    do: {"no_windows_" <> Atom.to_string(why), "Waiting: " <> reason(refusal) <> "."}

  # A Windows job whose machines exist and cannot take it now (`Workers.windows_wait/1`). The code
  # carries the plural because the sentence does: a second machine changes what it says.
  defp waiting({:windows, count, state}) do
    {code, words} = windows_words(state, count)
    many = if count > 1, do: "_many", else: ""
    {"windows_" <> code <> many, "Waiting for a Windows machine: " <> words <> "."}
  end

  defp waiting({:no_credential, _why} = refusal),
    do: {"no_credential", "Waiting for a credential: " <> reason(refusal) <> "."}

  defp waiting({:no_secret, _who, _names} = refusal),
    do: {"no_secret", "Waiting for a secret: " <> reason(refusal) <> "."}

  # Every credential in the pool is rate-limited, and time resolves it
  # (`docs/design/credentials.md` § How a job picks). **No reset time in it**: a reason is
  # recorded once, when it changes, and the soonest reset moves while the reason stays `limited`
  # — another window blocking once the first resets — so a time here would go stale on the page.
  defp waiting({:limited, _until}),
    do:
      {"limited",
       "Waiting for a limit to reset: every credential this project may use is rate-limited."}

  # Nothing in the pool is free and something is switched off by its owner's rules, with nothing
  # limited (a login held beside it is not named), or, with something limited as well, `limited_off`
  # (`docs/design/credentials.md` § Rules and rulesets). A rule stops matching by the clock, which
  # the pass notices within seconds, so the ticket stays active and the job is offered again.
  # **Neither sentence names a credential, a rule or a person**: what an owner does with their own
  # accounts is theirs alone to see (criterion 34). Two codes, so that `record_wait/3` records the
  # change when a limit ends and only the rules are left.
  defp waiting(:off),
    do:
      {"off",
       "Waiting for a credential: every one this project may use is switched off by its owner's " <>
         "rules for now."}

  defp waiting({:limited_or_off, _until}),
    do:
      {"limited_off",
       "Waiting for a credential: every one this project may use is rate-limited or switched off " <>
         "by its owner's rules for now."}

  # Every login in the pool is held by a run that is live, and a run ending resolves it
  # (`docs/design/credentials.md` § Holding a login). **It names nothing that holds them**: whose
  # job, whose chat, is the owner's to see on their own page and nobody else's (criterion 44).
  defp waiting({:held, :codex}),
    do: {"held", "Waiting for a Codex login: all in this project's pool are in use."}

  # The command's ticket has a warm build on a machine that would take it but has no room yet
  # (`place/4`). Quiet like every wait; the sentence is core's because the queue row and the
  # command's page say it too.
  defp waiting(:warm), do: {"warm", ForgeCore.WarmBuild.wait_sentence()}

  defp waiting(:reserving),
    do:
      {"reserving",
       "Waiting for room, and first in line: the machines that could take it are taking no " <>
         "younger work until it fits."}

  defp waiting(:behind),
    do:
      {"behind",
       "Waiting behind an older job: the machine it would fit on is being kept free for a job " <>
         "that has waited longer."}

  defp waiting({:concurrent, n}),
    do:
      {"concurrent",
       "Waiting its turn: the job that invoked it may run #{n} of this command at once."}

  defp waiting({:spend_paused, :day}),
    do: {"spend_paused", "Waiting for midnight UTC: the node has used its daily cap."}

  # **An equivalent mutant, for what reaches it today.** `wait/2` has two callers. `offer/2` passes
  # what `Workers.provide/2` refused, which is only the refusals above and, in principle, a
  # changeset from `Workers.create/1` — which a template's own values cannot fail, since its
  # changeset already requires the provider and positive memory and cores. `do_assign/2` passes
  # only `{:spend_paused, :day}`. `Jobs.assign/2`'s other refusals — `{:spend_exhausted, :ticket}`,
  # a token or a row that could not be written — are deliberately not waits and never come here;
  # routed here, the allowance would read "unexplained" under a ticket that is stuck for it, which
  # is what "a ticket over its allowance is stuck, and its job records no wait" in
  # `Forge.FlowTest` refuses. This clause is so that a refusal nobody named is recorded rather
  # than crashing the pass, and a test for it would have to invent the refusal.
  defp waiting(other),
    do:
      {"unexplained",
       "Waiting, for a reason with no sentence yet: " <> String.slice(inspect(other), 0, 200)}

  defp windows_words(:busy, 1), do: {"busy", "the one serving this project is busy"}
  defp windows_words(:busy, _count), do: {"busy", "the ones serving this project are busy"}

  defp windows_words(:not_connected, 1),
    do: {"not_connected", "the one serving this project is not connected"}

  defp windows_words(:not_connected, _count),
    do: {"not_connected", "the ones serving this project are not connected"}

  defp windows_words(:tools, 1),
    do: {"tools", "the one serving this project takes no job until its tools are fixed"}

  defp windows_words(:tools, _count),
    do: {"tools", "the ones serving this project take no job until their tools are fixed"}

  # What this job was admitted with, resolved at creation and written on the row
  # (`docs/design/provisioning.md` § What a job asks for). The fallbacks are for rows that
  # predate the columns: they were admitted under the single slice and are placed under it.
  #
  # `project_id` rides along because creating a machine is a decision about *whose* templates
  # may be used, which is a property of the project and not of the job's size.
  defp demand(job) do
    %{
      kind: job.kind,
      memory: job.memory_max || Workers.slice_bytes(),
      cores: job.cores || Workers.default_cores(),
      project_id: job.project_id,
      harness: Jobs.harness(job),
      protocol: Jobs.protocol(job),
      os: job.os
    }
  end

  # A job that raises on its way to a worker is one job's problem. Left to crash the scheduler it
  # is every job's and every conversation's, because the restart recovers the node — see `init/1`.
  defp assign(job, worker) do
    do_assign(job, worker)
  rescue
    error ->
      Logger.error("assigning job #{job.id} raised: #{Exception.message(error)}")
      Jobs.fail(job.id, {:assign_raised, Exception.message(error)})
      0
  end

  defp do_assign(job, worker) do
    case Jobs.assign(job, worker) do
      {:ok, _job} ->
        1

      # Not an error the operator needs: a worker that went away between being chosen and
      # being spoken to leaves the job pending, and the next pass finds another. Not recorded
      # as a wait either — it is a race the next pass routes around, not a reason anyone can act
      # on, and one that flapped pass to pass would be noise with the look of a signal.
      #
      # **An equivalent mutant as far as a test can reach.** Without this clause the one below
      # answers the same `0` and only logs louder; with a wait recorded here instead, nothing
      # observes it unless the channel drops between `Workers.provide/2` finding the worker
      # connected and `Jobs.assign/2` pushing to it, which is two calls apart in this process and
      # has no seam a test can hold open.
      {:error, :not_connected} ->
        0

      # Moved by somebody else since the pass read it — a conversation closed meanwhile. There is
      # nothing left to place. An equivalent mutant: without it the clause below answers the same
      # `0` and only logs an error for a race that is not one.
      {:error, {:changed, _now}} ->
        0

      # The daily cap, asked only once a worker was found: the job waits for midnight, and says
      # so once rather than on every pass (`docs/design/provisioning.md` § The gate). The ticket
      # allowance is the other cap and sticks the ticket, which is its own record.
      {:error, {:spend_paused, :day} = reason} ->
        wait(job, reason)
        0

      # A carried start whose session is gone: `Jobs.assign/2` has ended the job in `error`, so
      # there is nothing left to place and nothing to log as a fault of the scheduler's.
      {:error, {:start_failed, _step, _why}} ->
        0

      {:error, reason} ->
        Logger.error("could not assign job #{job.id}: #{inspect(reason)}")
        0
    end
  end

  defp schedule, do: Process.send_after(self(), :tick, Jobs.config(:poll_ms, 2_000))
end
