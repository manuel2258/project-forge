# Provisioning: what a job asks for and where a machine comes from

Scope: how a job says what it needs, how a worker says what it will take, how the two are matched,
and whose account the machine is billed to. It replaces three single numbers — `slice_bytes`,
`machine_size` and `max_workers` — and one global config value, `Forge.Provider.impl/0`.

`docs/design/worker-tier.md` stays the standard for what a worker *is*: its lifecycle, its image,
its slices, its volumes. This note is about the tier becoming plural — more than one shape of
machine, more than one provider, and more than one person paying.

**It is built**, `resources` on a *command* included, which arrived with commands
(`docs/design/commands.md` § An invocation is a job). The schema is migrations `20260919140000`
to `20260920190000`, templates and provider credentials are `Forge.Provisioning`, the gate is
`Forge.Workers.fits?/2`, and the Hetzner driver has created and destroyed real machines but none
has yet connected to a platform and run a job.
`docs/design/commands.md` § Resources drafted the job half of it and `worker-tier.md` § Open
carried the rest, as one slice size for every job, from the day the tier was written; this is
where both landed.

## There are no classes

The obvious design is a class: name a bucket, put jobs in it, put machines in it, refuse to mix.
It was drafted and dropped, because the bucket turns out to carry no information the two ends do
not already have.

**A job knows what it needs and what it is.** What it needs is memory and cores. What it is, is
already a column: `jobs.kind`, `:workflow | :chat | :command` (`commands.md` § An invocation is
a job).

**A worker knows what it has and what it will take.** What it has is memory and cores. What it
will take is a list of kinds.

The gate is then `job.kind in worker.accepts` and the resources fit. That is the whole matching
rule, and it does everything a class would:

- A machine that declares `accepts: [:command]` will never run inference. That is the property
  the class was wanted for, and it is one column.
- Two mid-sized commands share a node when both fit, with no bucket to invent for them.
- A class name can be misspelt into a job that schedules nowhere and errors never. `kind` is an
  `Ecto.Enum` and a list of them is checked against the same set.

**The operating system is the one more dimension, and it does not make a class.** It is a fact a
machine reports and a requirement a job states, the shape this section accepts: nobody can misspell
it (`Ecto.Enum`, and the validator refuses any other value), it works in both directions, and it
carries information the two ends already have. A general tag — strings an owner sets on machines
that jobs require — is a different design that would reverse this section, and is proposed
separately; ticket 101 chose the field (`worker-windows.md`).

**This is the shape `worker-channel.md` § Open already reached for.** It proposes matching the
model a job wants against `harness["models"]` on the worker row, and calls it *"a requirement
beside the slice"*. Requirement on the job, capability on the worker, matched at placement. The
same sentence describes kinds, memory and cores. What is here is that idea with three more
dimensions, not a new mechanism — and the model dimension should join it rather than being built
separately. That note also records the two traps waiting for whoever adds it, and they are the
shape of trap this gate has everywhere: a worker that reported **no** harness must stay
assignable, or a network blip during the probe idles the fleet; and the aliases are not in
`models`, so a requirement matched against ids alone refuses every workflow naming `opus`.

## Two tables, and the second is only a recipe

**A worker template** says how to make a machine. **A worker** is a machine. They are not the same
row and the second does not defer to the first.

```
worker_templates                     workers
  name                                 (existing: provider, provider_id, status, token_hash,
  provider_credential_id               memory_budget, harness, managed, ...)
  size            opaque               accepts         [:workflow, :chat] | [:command] | ...
  memory                               cores
  cores                                template_id     nullable
  accepts                              provider_credential_id
  max_workers                          user_id                  (identity.md § Workers)
  idle_ms
  user_id
```

**Values are copied at creation, not referenced.** A worker created from a template gets that
template's `accepts`, `memory`, `cores` and credentials written onto its own row. Editing the
template afterwards changes nothing about machines that already exist, and deleting it leaves
them running — `template_id` is provenance, not authority.

That is the whole reason for two tables rather than one with a nullable everything. The
alternative — workers reading through to a template — means an operator editing a row cannot
change a machine, a template edit silently re-sizes a running fleet, and a permanent machine
needs a template invented for it that the platform must never create from.

**A permanent worker is the same row with `template_id` null.** Its owner mints it — from
`/workers`, or on the host with `mix forge.worker.new` (`identity.md` § Minting a permanent
machine) — sets its `accepts`, memory and cores in the UI, and `managed: false` keeps
the platform from destroying it (`worker-tier.md` § Managed and unmanaged). There is no second
concept for a machine the platform did not make, which is the same choice `managed` already
represents: one row shape, one column saying who may end its life.

## What a job asks for

`resources: {memory, cpu}`, valid on a job state and under the workflow's `defaults`, and on a
command once commands exist. It resolves nearest-first: the command's, then the state's, then
`defaults.resources`, then the platform's `slice_bytes` and `Workers.default_cores/0` —
`ForgeCore.Workflow.resources/2` walks the workflow's links and `Forge.Jobs.resources/2` adds
the platform's. **That is not the chain `model` uses**, though this note first said it was: a
model resolves the state's, then the project's `model` column, which is a setting on the project
rather than a key in its workflow file. There is no per-project `resources` column; a project's
default is its workflow's `defaults`. `commands.md` § Resources holds the grammar and the
reasoning; two things from it matter here.

**`cpu` is a reservation, not a quota.** The gate counts it when placing the job; the slice still
gets `CPUWeight`, so a command that finds the machine to itself uses all of it. `decisions.md`
chose proportional shares precisely so an agent idle on inference donates to whoever is compiling,
and a `CPUQuota` would trade that away.

**Two mid-sized commands on one node are why `cpu` is a gate dimension at all.** With one job per
machine it would be pure sizing and the gate would not need it; the moment two jobs share a node,
memory alone cannot tell you that two four-core commands do not fit on four cores.

**`os` is the second thing a job asks for, and it is a requirement and not a size.** A state, a
command and `defaults` may each say `os: linux` or `os: windows`, resolved nearest-first like
`resources` (`ForgeCore.Workflow.os/2`, `command_os/3`; `workflow-grammar-v1.md` § Resources), and
**fixed when the job is created**: `jobs.os` is written once from the ticket's pinned workflow and
never rewritten, as `memory_max` is. Nothing naming it is `linux`, so every workflow and every pin
that exists reads as it did. A chat a person opens is always `linux`
(`worker-windows.md`).

**The numbers are denormalised onto the job row.** `spec` is the immutable record of what a job
was asked to do and `resources` belongs in it, but the scheduler has to *sum* them across a
worker's jobs, and summing `(spec->>'memory')::bigint` is a query nobody should have to read.
`jobs` gains `memory_max` and `cores`, written once at creation from the resolved chain and never
rewritten, exactly as `spec` is.

**A chat is the one kind with nothing to declare, and it gets its own number rather than a
build's.** `resources` is a workflow state's grammar and a plain conversation has no state, so it fell
off the end of the chain onto `slice_bytes` — which is M3's *cold build* peak, 2210 MiB. Nobody
decided that talking to an agent should reserve a machine's worth of memory; it was the last link
of a chain written for jobs that compile. So `chat_slice_bytes` sits beside `slice_bytes` as the
platform's other end of that chain, and `Forge.Jobs.default_resources/0` is where a chat reads it.

- **It is an estimate and says so.** A gibibyte is the harness process plus what it shells out
  to, rounded up: nothing has measured an agent, and `measurements.md` § M3 measured builds.
  Replacing it wants an M5, not a better guess. It is a config key so that a node whose chats do
  more than talk can raise it without touching what a workflow job gets.
- **The cost is that a chat cannot do a cold build.** `MemoryMax` is hard and swap is off, and
  M3 put a cold build of this repository at 1612 MiB debug and 1879 MiB release. A conversation
  asked to run the full gate has its build killed rather than slowed — and, with
  `OOMPolicy=continue` (`worker-tier.md` § The job slice), goes on: the agent sees the build exit
  137 and can run it again with less parallelism, or say it cannot. Conversations are the common case and
  building is a workflow's job, which still resolves to `slice_bytes`.
- **Cores stay whole.** `cpu` is `pos_integer` through the grammar, the job row, the worker row
  and the gate's arithmetic, so there is no fraction to give a chat — and there is nothing to
  gain from one while `CPUWeight` is a share rather than a quota: a chat alone on a machine uses
  all of it whatever the gate reserved. Reserving less than a core would buy a slot in the gate's
  sums, which is a different feature and a migration.

## What a worker offers, and who says so

`workers.accepts`, `workers.memory_budget` and `workers.cores` are what the gate reads. They come
from the template at creation, or from the operator for a permanent machine.

**`ready` records what the machine says; the row decides what it gets.** The worker still reports
its own budget and core count (`worker-channel.md` § What a worker offers), and that report is
stored — but it is stored *beside* the scheduling values, not over them. A hand-edit on a
permanent worker survives every reconnect: `Workers.ready/2` fills only the fields the row has
empty and keeps what the machine said in `workers.reported`. Before this it wrote
`memory_budget` from every message, which would have made the page's field a lie the moment the
machine came back.

**Silence is *unknown*, and unknown is not zero — except for memory.** A worker that has never
said how many cores it has is not gated on cores, and one that has never said which kinds it
takes takes anything. Both are the same rule and it is not laxity: nothing reported cores before
this existed, so reading a nil as zero would have idled the entire fleet the moment it shipped.
It is the trap `worker-channel.md` § Open already records for matching the model — a worker
reporting no harness must stay assignable, or a failed probe empties the fleet.

**Memory is deliberately not like that**, and the asymmetry should survive anyone tidying it: a
worker with no `memory_budget` has not reported `ready` *at all*, so handing it work is the
overcommit the tier exists to prevent. Missing cores means the machine spoke before the field
existed; a missing budget means it never spoke.

**A disagreement is shown, not resolved.** A machine reporting materially less than its row is
overcommitted, and the per-job ceiling cannot catch it: `MemoryMax` bounds one job, and what
overcommitment breaks is the *sum*, which the global kernel OOM killer finds instead — picking by
heuristic, and the largest thing outside the slices is the worker release itself. So the
difference is surfaced on the workers page — `ForgeWeb.WorkersLive.mismatch/1`, for memory and
cores — rather than being quietly split. **It is not logged**, though this note said it would
be: `Workers.ready/2` stores the report without a word, so the page is the only place a
disagreement shows.

**This is a real risk accepted deliberately, and it is the one place this note trades safety for
predictability.** Trusting the row means capacity is knowable before a machine exists, which is
what makes "could never fit" answerable and what lets an operator correct a machine that
under-reports. The alternative — the machine always wins — means a template can create machines
that cannot take the job they were created for, in a loop. Neither is free. What makes this one
survivable is that the mismatch is visible; if it turns out operators do not look, the honest
next step is to refuse the join, not to change which number wins.

## The gate

`Forge.Jobs.Scheduler` stops reading one number and starts reading three.

```
assignable(kind, memory, cores, harness, project, preferred) =
  preferred if it qualifies, else the first connected worker, oldest first, where
    (worker is assigned to project, or its template is)
    and worker.os == job.os
    and kind in worker.accepts
    and worker runs harness, taking the job's credential from the assignment
    and worker.memory_budget - promised_memory(worker) >= memory
    and worker.cores        - promised_cores(worker)  >= cores
    and the worker is not marked unhealthy
```

**`os` is matched exactly and in both directions** (`Workers.takes?/2`, so `fits?/2`,
`holds_when_empty?`, the reservation's `holders` and the wait's `could_wait?` all read it from the one
conjunction; the finder of a booting machine reads `os?/2` and `accepts?/2` itself, beside the
machine's size, because a machine still being created has no protocol or harness to be asked): a `windows` job never reaches a Linux machine and a `linux` job
never reaches a Windows one, whatever the job's kind. A worker's `os` is what it said at its join
(`workers.os`, written at every join like `release`), and a worker that says none is `linux`: only a
worker new enough to speak protocol 20 can be anything else, and one that is not is refused by the
range (`worker-channel.md` § Protocol 20). **A machine whose prerequisites fail takes nothing, and is
a queue and not a wall**: the check is `fits?/2` and not `takes?/2`, so a job that needs Windows waits
for the machine to be fixed rather than sticking its ticket (`worker-windows.md` § Prerequisites and
their minimums).

**Templates are Linux only.** A worker template makes Linux machines, so a Windows demand never asks
`for_demand`: `Provisioning.holds?/2`, `might_hold?/2` and `could_ever_hold?/2` hold only Linux
demand, and `make_machine/1` answers `:at_capacity` when a Windows machine that serves the project
could take the job once it is free and otherwise `{:no_windows, :none | :codex | :kind | :protocol | :too_small}` — no
Windows machine serves the project; the one that does offers only Claude Code and the job needs
Codex; none takes this kind of job; none runs a worker new enough for it; or none offers as much as
the job asks. Each is a person being waited on and sticks the
ticket (`Scheduler`'s five reasons, `ui.md` § A job waiting for a machine), and **forge never
creates a machine for a Windows job**.

Whose machines a project may use is `Workers.serving/1`: a permanent machine through the
`project_workers` its owner made, one the platform made through its template's `project_templates`
(`identity.md` § Workers). A permanent machine nobody assigned serves nothing. The harness clause
is `Workers.runs?/2` (`credentials.md` § What a worker offers now). The last is `unhealthy_at`,
set by a machine whose systemd stopped answering (`worker-tier.md` § A machine whose systemd stops
answering).

`promised` stops being `count * slice_bytes()` and becomes two sums over the worker's `:running`
and `:waiting` jobs, which is what the denormalised columns above are for.

**An unplaceable job is skipped and the pass continues** — within the pass. A job that fits nothing
is offered again next pass, which is a queue. Per template `max_workers` already removes the
starvation that mattered — one kind of work cannot eat the fleet — and what remained was that a
large job could be jumped by small ones indefinitely: every pass it is offered first and fits
nowhere, and the room freed since the last pass goes to the small jobs behind it.

**So a job that has waited long enough is reserved for.** A job at capacity that has been pending
for longer than `reservation_after_ms` — ten minutes unless configured, counted from when it last
became pending — reserves the machines that could hold it when empty: those that serve its
project, take its kind, run its harness, speak its protocol, and have the memory and cores it asks
for in total. For the rest of the pass a younger job is not placed on a reserved machine, so what
frees up there accumulates until the old job fits, and the younger job waits with a sentence that
says it is behind an older one. The old job itself is offered first in every pass, before it has
reserved anything, so the reservation never stands in its own way: the pass is fetched with the
jobs old enough to reserve ahead of the rest, longest-waiting first (`Jobs.pending/2`). By
insertion alone, a job made earlier and pending again only just now — an agent back from its
commands — came first and took the room, and a window of ten could hold no room for the old job at
all.

Only room reserves. A job waiting for a credential's limit to reset, for midnight, or for its
invoker's `concurrent` is not waiting for a machine, and holding machines for it would idle them
for nothing. A reservation makes nothing, either: a younger job may still have a machine made for
it from a template with room, which is room the old job never had. What it does not reach is the
number of jobs in a pass — ten are offered, below — and a job so large that no machine
could ever hold it reserves nothing, since it sticks its ticket instead (`{:no_template,
:none_fit}`). **A pass is ten pending jobs** — those old enough to reserve, then the oldest by
insertion (`Jobs.pending/2`, `max_pending_per_pass`) — so the skip does not reach past them: ten
jobs that can never be placed — conversations in a project with no template or no credential, jobs
waiting out a week's limit, one agent's eleven invocations of a command it may run one at a time —
are the whole of every pass, and nothing younger on the node is offered at all. § Open records it.

**A machine being made is capacity already asked for.** A `creating` worker is not assignable,
so a job that asked for one is still pending on the next pass two seconds later — and when that
pass only asked `assignable/…`, it made another machine, and another, until the template's
`max_workers` stopped it: one queued chat, four machines. So between *assignable* and *create*,
`Workers.provide/3` asks whether a `creating` machine this project may use would hold the job,
and the job waits for it (`creating`) rather than making another. What each booting machine will
hold is its template's figures less what the jobs ahead of this one in the same pass have already
been pointed at it, which the scheduler carries through the pass; it starts empty every pass, and
the jobs keep their queue order, so each pass arrives at the same division. Two jobs that fit one
machine make one machine, and a third that does not fit makes a second. The harness is not asked
of a booting machine, because it has not reported one — the same reason template selection does
not ask it. A row the driver refused carries `last_error` and is not waited for: it is holding a
slot against `max_workers`, not booting. **Nor is a permanent row**, which is `creating` from the
moment it is minted until a machine first joins with it: nothing says that machine is coming, and
waiting for it let any member stop their project's templates making anything by minting a
machine, giving it figures and never booting it — a row no sweep ends (`identity.md` § Minting a
permanent machine).

**The skip is recorded, once per reason.** The alternative is a job that never runs and no surface
saying why, which is what there was: `Scheduler` dropped the reason on the floor, with no event, log
line or count. A pending job the pass cannot place now gets a `job.waiting` event carrying the
reason — `creating`, `at_capacity`, `create_failed`, `credential_refused`, `image_refused`,
`limited` when something is rate-limited and nothing is off (a login held beside it is not named), `off` when none is free and something is switched
off by its owner's rules, none limited (a login held beside them is not named), and `limited_off`
when something is limited and something is off
(`docs/design/credentials.md` § How a job picks), `reserving` and `behind` for a job holding machines and one waiting behind it
(below), `concurrent` for a command its invoker's grant holds back (`commands.md` § Limits), and
for a chat the three template answers below and `no_credential` — beside
the sentence the operator reads. The refusals are separate because their reasons are in two
places: `create_failed` is the driver saying no, and its words are on the worker row it made, so
the sentence sends the operator to the workers page; `credential_refused` is the platform refusing
a template whose provider credential it may not spend — another user's, or another provider's
(§ Whose account) — and `image_refused` one whose snapshot speaks a worker protocol it does not
accept (§ A snapshot that speaks the wrong protocol). Neither makes a worker row at all, so the
words are on the template and the sentence sends them to the templates page — in every case the
template owner's, since each page shows only the viewer's own rows. One sentence for all of them
sent the platform's refusals to a page with nothing on it. **Only when the
reason changes**: the scheduler asks every two seconds and `events` is append-only, so an event per
pass would be some forty thousand copies of one sentence per job per day. What a new reason is
compared with is the job's latest `job.waiting` since its latest `job.started`
(`Jobs.current_wait/1`), so a job that ran and came back — requeued, recovered, reopened — says the
same thing again, once. The dedup reads the same query the pages draw from, so what is recorded and
what is shown cannot disagree about what "the current reason" means.

It is drawn where the job is looked at: under the pending job's row on the ticket's timeline, on
a pending conversation's page where the reply will appear, and as a line in the job's own event
stream (`docs/design/ui.md` § A job waiting for a machine). `job.waiting` is not the job status
`:waiting`, which is a job stopped on a question.

**`Jobs.assign/2` can refuse after placement, and one of its refusals is a wait too.** The
spend caps are asked there, once a worker has been found (`docs/design/worker-tier.md`
§ Scheduling). A paused node leaves the job pending until midnight, which is recorded the same
way, as `spend_paused` — and it had been writing a `spend.paused` event on every pass for every
pending job a worker was found for, the flood the rule above exists to prevent, which it no
longer does. The allowance
sticks the ticket, which is its own record. The rest are deliberately not recorded as waits:
`:not_connected` is a worker that left between being chosen and being told, which the next pass
routes around, and a token or a row that cannot be written is an error and is logged as one. A
reason the operator cannot act on, flapping pass to pass, would be noise with the look of a
signal.

**Could-never-fit is distinguished from does-not-fit-now.** A job declaring more than the largest
template assigned to its project can ever provide is stuck with that as the reason, through the
mechanism an exhausted allowance already uses. `forge_core` cannot make this call — it has no
database and cannot know what machines exist (`commands.md` § Resources) — so the validator
accepts `memory: 512GiB` and the scheduler is what says no. The other end is `forge_core`'s to
refuse, because it needs no machine to know: a ceiling below 512 MiB describes no job that runs,
and the grammar, the forms and the job row all refuse it (`workflow-grammar-v1.md` § Resources) —
as do the templates page, for a machine smaller than one job, and the workers page's offer form,
for a machine offering less than one. A job queued for ever against capacity
that will never exist is the failure this exists to prevent.

**And four answers, not two, because the operator's next move differs in each.** With no node
fallback (§ Whose account) every one of these is reachable, and a single `:no_template` covering
three of them would send somebody looking at the wrong thing:

| state | answer | what the operator does |
|---|---|---|
| nothing assigned to the project | `{:no_template, :none_assigned}` | assign one |
| everything assigned is disabled | `{:no_template, :all_disabled}` | fix the recipe, then enable |
| assigned, enabled, none that takes its kind is big enough | `{:no_template, :none_fit}` | make one that fits, or ask for less |
| one fits and is at `max_workers` | `:at_capacity` | nothing — it is a queue |

Only the last is a queue. The other three are a person being waited on, which is what the stick
mechanism is for — and it is why `Scheduler.stick/2` sticking nothing for a chat is a real gap
rather than a detail: a conversation blocked by any of the first three sits pending. It is no
longer silent — it records the answer as a `job.waiting`, with the sentence a ticket would have
been stuck with, and its page draws it — but nothing puts it in the queue, so the person being
waited on is told only if they open the conversation. A ticket chat included — its ticket is not
the chat's to stick, because the ticket's own work may place perfectly well (a template can take
workflow jobs and refuse chats). `conversations.md` § Lifetime is where the rest belongs.

## Where a machine comes from

**`Forge.Provider.impl/0` was a single global module**, and it was the thing standing between
this design and a second provider. It is now a registry keyed by the provider name, which
`Forge.Provider.driver/1` reads — and an unknown name is an error, never the default:

```elixir
config :forge, Forge.Provider,
  drivers: %{"local" => Forge.Provider.LocalVm, "hetzner" => Forge.Provider.Hetzner}
```

The driver for a create is resolved from the template's credential, not from node configuration.
Adding a provider is a config line and a module implementing the behaviour; no platform code
learns its name.

**`shapes/1` was the fourth callback, and six more followed it.** The behaviour now has ten:
`create`, `destroy` and `status` from before, then `shapes/1`, `images/1` (below),
`credential_fields/0` (§ Whose account), `required_template_fields/0` (below), `list/1` —
every machine forge made in a credential's account, for reconciling against `workers` — `find/2`,
the machine made for one worker row, by the name its driver gave it (§ Whose account), and
`billed_increment_ms/0`, the provider's billing unit, which decides when an idle machine goes
(`worker-tier.md` § The hour already paid for). Nothing reconciles the whole account yet:
`Forge.Provider.list/2` has no caller, so a machine with no row at all is still found in the
provider's console. A row that lost its machine's id is no longer such a case (`find/2`).
The template UI has to offer machine sizes, and the sizes are the provider's. The driver answers
— from the provider's API or from a table it embeds, which is the driver's business and
changeable without touching the platform:

```
@callback shapes(credential) :: {:ok, [shape]} | {:error, term}

shape :: %{size: String.t(), memory: pos_integer(), cores: pos_integer(),
           price_hourly: Decimal.t() | nil, currency: String.t() | nil}
```

`size` is opaque above the driver. The platform reads `memory`, `cores` and the price; it never
parses `"cpx32"`. **This is what keeps `decisions.md` intact** — *"Provider-specific surface is
confined to a driver... nothing in the design may assume it"* — while giving the operator a real
list of Hetzner machines to choose from. Putting a Hetzner table in the platform would have been
simpler to write and would have broken that rule outright.

**A catalogue is a question about an account, and is not asked before there is one.** `shapes/1`
and `images/1` take a credential because what is on offer differs per account, so a provider that
declares credential fields is not called at all until the form names one of the operator's
credentials — and the template form shows nothing past the provider and the credential until
then, because there is nothing to fill in yet. The rule is what the page's shape follows from: the
credential select offers only that provider's credentials and no *none*, since a template naming
no account could only fall back to the node's own token, which is the thing per-user credentials
replaced. Without the rule the page mounted on Hetzner, asked with no account, and rendered the
driver's *no Hetzner credential* twice in red before the operator had touched anything — a real
answer to a question nobody asked. A catalogue error is still shown when there *is* an account: a
revoked token or an API that is down leaves the fields typeable, which is what § Where a machine
comes from's driver boundary already allows for.

**`opts.size` finally has a consumer.** It has been declared on `Forge.Provider.opts` and read by
nobody since the driver was written. A template carries it, `create` passes it, the driver maps
it.

**Hetzner is the second driver, and two things about it are the design's rather than its own.**

- **It is asked to make one, from an image the release publishes.** Hetzner Cloud can neither
  share a snapshot between projects nor accept image data (the Cloud API offers list, get, update,
  delete, protect and create-from-server for images and nothing else), so every account needs a
  snapshot built in that account. This note used to say the driver *"is given an image, not asked
  to make one"*, and left the building to `bin/hetzner-image` run by hand with the operator's own
  token; that stops scaling at the second account, which belongs to somebody else. The driver now
  has optional build callbacks (§ Putting the release's image into an account), and
  `bin/hetzner-image` stays as the by-hand tool for an unreleased build. A driver that cannot
  build simply never does (`Provider.builds?/1`), and nothing above the driver learns that the
  builder is a server, a stock image or a first-boot script.

  **A template names the image, and there is no node fallback.** It was one image per node,
  which is wrong the same way one `machine_size` was: two templates may want different images,
  and an operator rolling a new one wants both to exist while they move over. `images/1` lists
  the snapshots a credential can see so the form offers real ones; the id is opaque above the
  driver exactly like `size`.

  **The fallback there was is gone, because it was never Hetzner's.** A template naming no image
  used to fall back to `Provider.config(:image)` — which this note once called
  `FORGE_HETZNER_IMAGE`, a variable nothing ever read. The key is the one `LocalVm` reads as the
  path of its disk image, filled from `FORGE_WORKER_IMAGE` in `runtime.exs`, so on a node
  configured for local machines a Hetzner template naming no image sent a qcow2 path to Hetzner
  as an image id. Now the driver refuses such a create before sending anything, with *the
  template names no image* — which is what a template saved before the rule below gets, and
  what its failure counter records (§ A template that cannot make a working machine is taken
  out of service).

  **And a template that must name one cannot be saved without it.** `required_template_fields/0`
  is the driver saying which of a template's opaque fields it cannot make a machine without —
  `[:size, :image]` for Hetzner, nothing for the local driver, which boots the node's image at
  the node's size whatever a template says — and `Template.changeset/2` requires those, on
  create and on edit. It is a declaration and not a name check for the reason `credential_fields/0`
  is: no code above the driver learns that Hetzner is the one that needs an image. The size came
  with it because it is the same failure: the driver already refused a template naming no server
  type at create, after the template had been saved and assigned. The form offers *choose one*
  rather than *the node's default* or *custom* for a field its provider requires. The token
  keeps a node fallback, `Provider.config(:token)`; nothing in `runtime.exs` sets it, and no
  other driver reads the key.

  **`latest` is the second thing that field may hold.** A snapshot id names one build for ever,
  so every image built meant opening every template and repointing it by hand. A template may
  instead name the literal `latest`, and then the snapshot a machine is made from is whichever
  one the account's catalogue marks *current* at the moment of creation. `bin/hetzner-image`
  moves that mark onto each snapshot it builds — one more label, `forge-worker-current`, set in
  the same call as the build and the protocol — and `images/1` reports it as a third field on
  each entry, so there is no new callback and no driver that has to learn what the word means:
  one that marks nothing simply never has a current snapshot, and a template naming `latest` on
  it fails with *no snapshot carries the latest mark* the way one naming no image at all fails.
  **It is a choice and never a default.** A template naming a concrete id goes on naming it
  until a person changes it, and nothing migrates one.

  **The mark moves onto the new snapshot before it comes off the old one**, which is the order
  `bin/hetzner-image` does it in and not an accident: a build interrupted between the two leaves
  two snapshots marked for a few seconds, and `Provisioning.current_image/1` reads the newest of
  them. The other order risks a window with *none* marked, where every create from a template
  naming `latest` fails until somebody reruns the build.

  **The concrete snapshot is resolved per create and written down**, on
  `worker_templates.resolved_image`: for a template naming an id it is that same id, put there by
  `Template.changeset/2` whenever `image` is, so the two cannot drift; for one naming `latest` it
  is whatever the last resolution found, refreshed from the driver's listing on every create
  attempt. **`workers.image` is the resolved id and never the word `latest`**, so a machine's own
  row says which snapshot it actually booted — which is what the provider's console shows, and
  what the two mechanisms below compare a machine against (§ A template that cannot make a
  working machine is taken out of service, § A snapshot that speaks the wrong protocol).

  **Resolving onto the snapshot already resolved keeps what was learnt about it**, by the same
  rule a save keeps it — one function, `Template.learnt/4`, asked by both, because two copies of
  it were two places to disagree and did (§ A snapshot that speaks the wrong protocol). A listing
  says nothing about an unlabelled snapshot, and forgetting the protocol a refused machine taught
  would earn that snapshot another machine on every pass. Resolving onto a *different* snapshot
  takes that one's labels, nothing included.

  **Whether a template on the mark is new enough for a job is a question the gate cannot answer**,
  and this is the one thing about `latest` that could not be left to staleness. `for_demand/2` and
  `could_ever_hold?/2` are a cheap in-process check run on every scheduling pass and may not call
  the driver, so the only protocol they could read is the one the *last* resolution stored — a
  fact about a snapshot the template may no longer be on. Guessing either way was wrong:

  - **Read as *no*, the mark was never followed past a protocol bump**, which is the case the mark
    exists for. A template whose old snapshot spoke 5 was filtered out of every demand for 6, so
    the create attempt that would have resolved it onto the newly marked protocol-6 snapshot never
    ran, and the row stayed on the old snapshot for ever.
  - **Read as *yes*, machines were made that could serve nothing.** Nothing refused them:
    `image_refusal/1` compares the snapshot against this platform's accepted range, not against
    the job's demand, and a snapshot speaking 5 is perfectly acceptable to a platform that
    accepts 4–6. So a protocol-6 job made a machine speaking 5, then another, up to `max_workers`,
    then waited for ever on `at_capacity`'s *busy or still starting* — when neither machine could
    ever take it. A template on the mark could also be picked ahead of a concrete one in the same
    project that *would* have served the job, because order is by size and the protocol filter was
    what used to remove it.

  So it is neither guess. **`for_demand/2` prefers a template that fits on what is known, and
  falls back to one on the mark that might fit once re-resolved** — so a template that certainly
  works is never passed over — and **the create attempt asks the job's own protocol of the
  snapshot it has just resolved**, which is where the demand is in hand. Nothing is billed, and
  **the template is not failed for it**: the recipe is not broken, the account simply has no new
  enough snapshot marked yet, and counting it would disable the template three passes before the
  operator built the image that fixes it.

  **The job waits; its ticket does not stick**, and that is the difference between following the
  mark and not. A placement stick comes back only on an arrival inside the platform — a template
  assigned, enabled or edited, a machine putting a disabled one back in service — and **a new
  snapshot taking the mark is none of those.** Stuck, the job leaves `Jobs.pending/2`, so no
  create attempt is made, so nothing re-resolves: the operator does exactly what the sentence
  asks, builds an image, and the ticket stays stuck until somebody edits the template — the edit
  this whole feature exists to remove. Waiting, the job is offered again every pass and the first
  pass after the build makes the machine, with nobody touching anything.

  It is also the category the platform already puts an image problem in: a snapshot this platform
  cannot talk to is `image_refused`, a wait with a sentence, not a stick (`Forge.Jobs.Scheduler`'s
  `waiting/1`). *Could never fit* is what sticks a ticket (§ The gate), and this is not that — it
  is *cannot yet*, resolved by a build the platform cannot see coming.

  **And a waiting job is offered every pass, so the resolution behind it is rate-limited.** Asking
  the catalogue on each attempt sent one listing per pass per waiting job — 1800 an hour at the
  default two seconds, against an account whose published limit is 3600, and a 429 comes back as
  this template's own failure and disables it. So a resolution that can only repeat a refusal is
  asked at most once per `resolve_after_ms`, from `worker_templates.resolved_at`. **A resolution
  that is going to make a machine is never rate-limited**, because what a machine is made from has
  to be current: the rate limit applies only where what is already stored cannot serve the demand,
  which is exactly the case where the answer is a refusal either way.

  **And so a resolution brings nothing back.** `image_protocol` is in `@holds` for a template
  naming an id, which an edit is the only way to move; for one on the mark the gate reads it only
  to *prefer* another template, never to refuse this one. Nothing sticks for it, so there is no
  stuck ticket for a resolution to resume (§ Editing a template).

  **What is stale is the probe and the labels the page draws**, and both cost at most one pass:
  a template on the mark shows the build and protocol of the snapshot it was last resolved onto
  until the next create attempt, and the pre-resolution probe can hold one create back while a
  machine from that older snapshot is still booting. Delays, not wrong machines.
- **The catalogue offers only what the node's location will sell.** `shapes/1` keeps a server
  type only when its own `locations` list has an entry for the node's location that is neither
  deprecated nor unavailable, because a size that cannot be ordered where the platform creates
  fails at `create` with `422: unsupported location for server type` and nothing before that
  says so. **Support is not the question**: `fsn1` supports `cpx11` and will not sell one, so
  what decides is that entry's `available`, not its presence. It used to be read from each
  datacenter's `server_types.available`; Hetzner deprecated those fields for the per-location
  ones and on 1 Oct. 2026 removed `GET /datacenters` outright, which answers `410 Gone` — and
  with it went every catalogue, so no template could be made or edited. The deprecation is the
  location's too: the type-wide `deprecation` is itself deprecated, and a type can be withdrawn
  in one location while still sold in another.
  This was found on a node left on the driver's `fsn1` default, which was offering all
  twenty-five types while that datacenter had *none* orderable — every template made there
  failed, and the operator's only clue was the 422. It is the deprecated-type filter's argument
  one step further, and a location with nothing orderable is an error rather than an empty
  catalogue: empty leaves the form a free-text box, which invites typing a name and finding out
  at create.

  The price follows the same rule — this location's or none, never another's — because
  `max_workers` sits beside that figure and it is the only ceiling on the bill.
- **The catalogue's memory figure is gross, and the gate believes the template.** `server_types`
  reports the RAM Hetzner sells; a booted machine offers that less its own reserve for the system
  and the Nix daemon. So a template built straight from a shape promises more than its machines
  deliver, the first machine from it shows a disagreement on the workers page, and the number to
  correct is the template's. That is § What a worker offers' loop running as designed — one
  correction, not a running cost — and it is the argument for the reserve being measured rather
  than guessed, because the size of that correction is the size of the guess.

**`local` is a provider like any other, with no credential.** Its templates have
`provider_credential_id` null and `size` null, and `Forge.Provider.LocalVm` ignores both. One
creation path, and the driver boundary is exercised by two real implementations rather than one
plus a special case. `worker-tier.md` § The provider driver calls the Hetzner implementation *"the
test of whether it worked"*; keeping `local` inside the same path means the test starts before
Hetzner does.

## Putting the release's image into an account

A release **publishes** the worker image once, at an address a server in any Hetzner account can
download from without credentials, and builds no snapshot. The platform puts it into each account
that needs it, on that account's own credential, and the account's owner pays for the build as they
pay for their machines. Provider credentials and templates are already per user (§ Whose account),
and `identity.md` already lets any approved user put a machine they wholly control in front of
their projects, so a build makes nothing newly reachable: it makes a snapshot in its owner's own
account.

**What the platform knows of its release.** `Forge.WorkerImage.release/0`: the worker build,
the version, the protocol, the repository and the image's **sha256 and size, fixed when the platform
is built** and read from the release's own `release.env` (`FORGE_WORKER_IMAGE_RELEASE`; the
separate `FORGE_WORKER_BUILD`, which the workers and templates pages read, names the same build) — never fetched
from where the image is published, so a swapped image is refused. A node that does not
know them (a development node) has no release: it never builds and offers no *build now*.

**A build is needed** when a template naming `latest` is about to make a machine, its credential
has `build_images` on, the platform has a release, the driver can build, the account's snapshot
listing does not **hold** this build, and holds no newer release. A build already running counts as
needed, for a template naming `latest`. A template naming a fixed snapshot never causes one.

**Held** is `WorkerImage.holds?/3`: the platform's snapshot of this build is in the account **and**
`latest` points at it or at something a person chose — a marked snapshot that is not an older
release (unlabelled, as `bin/hetzner-image` labels a build and a protocol and no version, or of this
version or a later one). So `latest` keeps meaning *the marked snapshot* and **a snapshot marked by
hand stays what `latest` uses until the account next lacks the platform's build** — the next
release. What the mark is for in the rule: a build that ends after its snapshot was begun and before
the mark was set (the time limit, a mark that kept failing) leaves an unmarked snapshot of the
release, and with nothing else marked — a new account — counting it as present would leave `latest`
with nothing to resolve to; so it is held only beside a mark that is somebody's choice, and
otherwise the next need builds again. The same holds when the mark is an older release's: that is
the platform's to move. The stray snapshot stays in the account, deleting old snapshots being out of
this note's scope, and a mark that keeps failing makes a new snapshot at every time limit while jobs
wait, which the template's failure count bounds.

**One build per account per platform build at a time.** `worker_image_builds` holds a row per
build, with a partial unique index on `(provider_credential_id, build) WHERE status = 'running'`;
two jobs, or two templates on one credential, share the one row. Two credentials into one Hetzner
project do not build again once the snapshot exists, because both see it; two that start at the
same instant may make two identical snapshots, which is accepted.

**The mark moves when the snapshot is available, not when it is begun.** A snapshot still being made
is not one a machine can be created from, and `latest` would resolve to it for the minutes that
takes. The driver sets the mark then, first on the new snapshot and then off the others, and **skips
both if another snapshot already holds the mark with a newer release's version** — another node on
the same project may have marked one since this build began. A build is not reported built until the
mark is set and the builder deleted; either failing is tried again on the next poll.

**A build labels its snapshot with what it began with.** The row keeps the build, version and
protocol of the release it was started for, so a platform upgraded mid-build does not put the new
protocol on the old worker; and a row that never began is not started by a platform whose build
has since changed, and ends failed.

**Only its own build, and never an older release.** An account that missed releases gets the
platform's current build and none between. Snapshots carry `forge-worker-version` beside the build
and the protocol; the platform builds into no account that already holds a **newer** version
(compared as versions, so 0.10.0 is newer than 0.9.0), and does not move the mark there. A
snapshot with no version label — made before this, or by hand — is never taken for newer.

**The builder is driven by the provider's API alone.** A server named `forge-builder-<build_id>`,
labelled `forge=image-builder`, from a stock image, with a first-boot script
(`platform/priv/hetzner/image-builder.sh`) that fetches the published image, checks it against the
checksum, writes it to the disk, reads it back and powers off. The platform waits for *off*,
snapshots with the labels, and deletes the server. Nothing connects to it and it is never a worker:
`list/1` and `find/2` ask for `forge=worker`, so no builder is listed, found, reconciled or
destroyed as one, and it never appears on `/workers`. **The script holds the download address, the
checksum and the size, and nothing else** — the provider shows a server's first-boot script in its
console, so no token of the provider's or of forge's and no platform address reaches it.

**The disk is written with nothing mounted from it**, at power-off. The first script wrote it under
the running system with the root remounted read-only by sysrq, and on every real builder the
read-back failed: the old filesystem stayed mounted and in use, journald kept reading a directory
that was no longer there, and something kept writing 4 KiB blocks into the first gigabytes after
`dd` had finished — the console showed `jbd2/sda1` among the writers, and the checksum differed.
So the script stages the image and the tools in `/run/initramfs` and asks for an ordinary power-off,
and systemd's own hook for unmounting the root (`bootup(7)`) does the rest: systemd stops every
service, unmounts what it can, pivots into `/run/initramfs` with the old root at `/oldroot` and
executes the staged `shutdown` as PID 1, which unmounts `/oldroot` — not lazily, since a detached
filesystem something still held would go on writing — and only then writes, reads back and powers
off by sysrq.

**Debian mounts `/run` noexec, and systemd then skips the hook without a word.** systemd-shutdown
checks the staged program with `access(X_OK)`, which fails for root on a noexec mount; it then powers
off normally with nothing written, and the platform would snapshot the stock image as the worker.
The script remounts `/run` exec, and before the power-off asks `[ -x ]` — the same call, of the same
path, `/run/initramfs/shutdown`, which is the only one systemd looks at — staying on if the answer is
no. **That closes one of the three ways systemd falls back to a plain power-off**, the one that was
seen. The other two are a pivot into `/run/initramfs` that fails and an `execve` of the writer that
fails; neither has been seen, and against the second `stage` refuses to finish without every tool's
libraries and loader beside it, but nothing on the builder can catch either before systemd acts on it.
The writer itself refuses a device that is not a block device: given a path in an empty `/dev`, `dd`
makes a file in memory, which reads back as the checksum.

**Being off is the success signal.** The script masks `halt`, `reboot` and the rest, unmasks
`poweroff` only once the writer is staged, waits for ever on any error, and the writer powers the
machine off by sysrq only after the written disk has been read back and matched; after staging,
every shutdown verb goes through systemd-shutdown and so to the writer. A builder that failed a step
of its own therefore stays on — the exceptions are the two systemd fallbacks above, which end in
*off* with nothing written. **The platform counts *off* only after it has seen
the builder *running*** (`seen_running` in the handle), because a server is also off before its
first start and after a failed one, and snapshots only a builder that was seen running and is now
off; one still on is never snapshotted. What it cannot tell is an owner who powers the builder off
by hand from the console while it runs: that reads as success, and the snapshot is of a half-written
disk. The remedy is the account's own — the builder is named `forge-builder-…` and labelled — and
the cost is a template that fails on its first machine. The cost of a signal
a failure cannot imitate is that a failure cannot carry its words to the platform: a refused
checksum, a bad download or a write error all read as the build being **abandoned at the time
limit**, and the entry says so with the likely causes. The builder prints which one it was to its
console, which the account's owner can open from the provider's own console page until the builder
is deleted. The platform's own check that the blob is downloadable under
that digest, made before anything is paid for, catches the commonest.

**A build has a time limit** (30 minutes). Past it the build is abandoned, its builder deleted, and
it is a failure of the template that asked for it, counted as a failed create is (§ A template that
cannot make a working machine is taken out of service). **Every end of a build asks for its builder
to be deleted** — success, failure and the limit. A build whose builder could not be deleted is not
over, **except at the limit**: a `failed` end stays running and is ended again each tick, which asks for the deletion again (for a build that never began, `begin` runs again too and finds its builder by name), until it takes or the limit ends the build. At the limit the build has to end, so the row says **the builder is not known to be gone** instead
(`builder_left_at`, set where the refused deletion is tolerated; ticket 93). **The migration that added it marked every build that had already ended `abandoned` or `failed`**, which is how builders left before the fix are found once after the deploy (a server that is gone answers 404, which clears the mark). The row's `status` says
the build is over and counted against its template; that column says whether anything is still
billing, and it is cleared **only by that row's own `discard_build/2` answering `:ok`**, never by a
sweep, which cannot tell a refused delete from a server that is gone.

**A pass that needs no running build** (`ImageBuilds.tidy/0`, run by the runner at start and about every ten
minutes after, for as long as a row is marked or recent) asks again for the builder of every marked row, and sweeps with `sweep_builders/2` each
account that has a marked row or a build that ended with no handle and was started less than the limit plus an hour ago: such a build's
builder may have been made after the lookup by name found nothing, and only a sweep of the account,
once the builder is past the limit, can find it. So a builder left by any end of a build is asked for
again about every ten minutes, whether or not another build ever starts, until a deletion takes (a
refusal that persists is retried for as long as it does; one the lookup by name missed is swept
within the hour after the limit). While a build runs the
sweep still runs on each tick for its account. A runner with no build running, no marked row and
no recent one asks the provider for nothing. A builder that is **not** this build's own is still
only deleted when past the limit, whoever made it. A build that never got a handle — the platform stopped
between the request that made the builder and its answer — is discarded by its id, and the driver
finds the builder by name. **Removing a credential** asks for the builders of its running *and* its marked builds first, and
still removes the credential whatever the provider answers (a revoked token would make it
impossible otherwise): the builders it could not delete are returned, named by the driver
(`describe_builder/1`), and the page says which were left, under the credential's name, so the owner
can delete them by hand in that account. Not closed, on purpose: a `Runner` tick inside `begin/3` for a row with no handle
yet when the credential is removed can make a builder after the removal looked for it by name;
the window is one `POST`, and the builder is labelled and named in the console.
A platform restarted mid-build carries on the
builds still running (`Runner.init/1`); a build abandoned at the limit is started again the next
time one is needed. **A builder is never deleted merely because this node does not know it**: two
nodes on one project, or two users' credentials into one, see each other's builders, and only one
past the limit is nobody's.

**While a build runs, machines are made from the marked snapshot** if this platform accepts its
protocol (`image_refusal/1`). Only when there is none, or it speaks a refused protocol, do jobs
wait, with a reason (`image_building`), which is a wait and not the template's failure. **The image
not being published, or not downloadable, is also a wait** (`image_unpublished`), with its own
reason that names no page, since nothing on the node fixes it.

**Who may.** `build_images` is a switch on the provider credential, on by default and for every
credential that exists when this landed; off, `latest` behaves as it did, following the mark and
failing with *no snapshot carries the latest mark* when there is none. A credential's owner can
also ask it to build now, whatever the switch says. A build already running — one started by hand,
say — is waited for even with the switch off, because the snapshot it makes is the one the template
will use. Both are read as the caller's own credential
whatever id arrives (`Provisioning.credential/2`), so a node admin or a project member is refused
and anyone else's id is not found. Who caused each build is recorded — the template that
needed it, by name, or the user who pressed *build now* — and the entry shows the template's name or
*Build now*; only the credential's owner can press it, and only on their own page, so the person is
never someone else.

**What has run.** The script as it stands, unchanged, on a real Hetzner builder (`cpx22`,
`debian-12`, nbg1): it downloaded the 0.20.0 image from GHCR, wrote and verified it at power-off and
powered off by itself about 105 seconds after creation, and powered back on it booted the forge
worker's NixOS. The same, with the image served locally, on Debian 12's cloud image under QEMU, where
the serial console showed the old root unmounting before the write. What has not run is the platform
driving one end to end: the snapshot, the mark and the delete after a builder that succeeded.
`write_and_verify` and the program `stage` writes are tested against files and stub tools, the
Hetzner requests through the request seam.

## Whose account

**A provider credential is a thing a user owns**, which is `identity.md` § Credentials applied to
infrastructure rather than inference: *"Capacity and funding stop being node configuration and
become things a user owns."*

```
provider_credentials
  user_id
  name
  provider     "hetzner" | "local" | ...
  secret       encrypted map, shape owned by the driver
  build_images boolean, default true: build the release's worker image into this account
               when a template naming `latest` needs it (§ Putting the release's image
               into an account)
```

**A separate table from `identity.md`'s `credential`, and the reason is the spend query.** That
note defines a credential's spend as *"a query over the jobs that used it"*, and `job_runs` records
the credential each run of a job spent to make it one (`credentials.md` § Spend). Machine spend is
not a query over jobs — it is hours times rate, and it accrues with nothing running. Folding both
into one table makes every existing spend query carry a filter to stay correct, and makes
`daily_limit` mean two different things.

**The secret is a map, not a string.** Hetzner needs one token; another provider needs a key pair;
a third needs a service-account document. The driver owns the shape and validates it on save, so a
new provider is a module rather than a migration.

**A provider that takes no credential cannot have one**, and that is a rule rather than a hidden
form. `credential_fields/0` returning an empty list means this driver reaches its machines
without an account — the local one does — so a credential for it would be a row holding an empty
secret that nothing could ever spend. The form does not offer such a provider *and* the changeset
refuses one, because only the second is a rule. Its *templates* are unaffected: a local template
carries a null credential, which is the case § Where a machine comes from already describes.
Without the rule the failure is `secret is required` against a form with no fields in it, which
reads as a broken form rather than as a category that does not exist — which is how it was found.

**Ending a machine is an account operation too, and for a while only making one was.** `create`
took the template's credential from the day credentials existed; `destroy` and `status` kept the
signatures they had when the token was node configuration, so they reached for a node-wide token
that per-user credentials had replaced. On a node with none, the Hetzner driver refused before
sending a request — and `Forge.Workers.destroy/1` discarded the driver's answer and marked the
row `destroyed` regardless. The result was a leak with no visible symptom: the machine kept
running and billing, `live_count/0` stopped counting it, its `max_workers` slot came free, and
the scheduler made a replacement. One machine every sweep, three of them on the dev node before
anybody opened the provider's console. Both callbacks take a credential, and a worker's own
`provider_credential_id` is what its destroy is asked with.

**The row is the platform's claim that a machine is not billing, so it is written only when the
machine went.** A refusal keeps the row exactly where it is, with the driver's words in
`last_error`: the machine is still there, so it goes on holding its slot, which is what stops a
replacement being made for a machine that never left, and the next sweep tries again. The cost is
that a permanent refusal wedges the fleet at `max_workers` rather than leaking — which is the
right way round, because a stuck fleet is visible and a leaking one is not.

**A machine made but never recorded is found by its name before its row is destroyed.** The
provider's id reaches the row only when the create's answer does, and a create is a request the
platform waits on — Hetzner's `POST /servers`, inside a scheduling pass. A platform stopped
mid-call left a machine billing under a row with no `provider_id`; that row reaches the
unreachable sweep, timed from its creation, and destroying it used to ask the provider for
nothing — *no machine had been made for it*. So a row is marked as asked just before its create
is sent and unmarked by the driver's answer, whichever way it went (`workers.unanswered_create`),
and a managed row still marked, with no `provider_id`, is asked about first
(`Forge.Provider.find/3`): the driver looks for the machine it would have made for that worker —
Hetzner by the server name `forge-<worker id>` it creates with, under forge's label; the local
driver by the worker id its machine directory is named after — and what it finds is written onto
the row and destroyed with it. A lookup the provider refuses keeps the row, exactly as a refused
destroy does.

**Only a create that never answered.** The first version asked about every managed row with no
`provider_id`, and the commonest such row is a create the driver refused — often for want of a
credential it could use, deleted or unreadable. Asking with that same credential failed the same
way, so the row was kept for ever, holding its template's slot, where before it was retired at
once. A refused create made nothing, so it is not asked about. **A create that timed out is not
covered**: the driver answered — with a transport error — and the row is unmarked like any
refusal, though the provider may have acted; such a machine is still found in the provider's
console. A driver that told an unanswered create from a refused one would close it.

Two ways out, and they are different on purpose:

- **No driver at all is retired immediately.** A row naming a provider this node no longer has
  can never be destroyed from here, so retrying is the deadlock rather than an escape from it —
  the one `worker-tier.md` § What the operator's machine settled records finding the hard way.
  The reason goes on the row, because the machine may well still be running somewhere.
- **A driver that refused is retired only by a person**, with `mix forge.worker.retire --force`.
  What that writes down is a claim about the world the platform could not check, so it is not the
  platform's to make.

**A person can end a machine from the workers page, and cannot force one there.** The owner's row
carries *Destroy machine* on a managed machine and *Retire* on a permanent one (`ui.md` § The
workers page). Both are `Workers.retire_by_owner/2`, which reads the row scoped to the caller
whatever id arrived and then does what `mix forge.worker.retire` does, through the same
`Workers.retire/2`: ask the driver, **without** `force`, and requeue the machine's running jobs.

- **The jobs are requeued once the row is `destroyed`, and not before.** A refused destroy leaves
  the machine running them, still connected and still assignable, and requeuing them beside it
  would put a second copy of each on the queue — for the scheduler to hand straight back to the
  machine that already has it. The command line used to requeue first; it goes through the same
  function now and so no longer does. **A lost machine is the other way round, and stays so**:
  `sweep_unreachable/0` requeues first because nothing can observe an unreachable machine running
  anything, and its jobs come back whether or not the driver lets it go.
- **And they are cancelled where they were.** A retired permanent machine keeps running, so the
  channel is handed the jobs still running there and pushes `cancel` for each before it closes —
  or a requeued job would run on it and again elsewhere, on the job's credential, with nobody left
  to record what it spent.
- **A refusal keeps the row**, with the driver's words in `last_error` as the sweeps leave it,
  and the page's flash names `mix forge.worker.retire --force` as the host-side way out. Force
  stays on the command line for the reason above: it records a claim about the provider's
  console that the platform could not check, and a button beside the error message is not
  somebody having looked.
- **The row's channel is closed** as it becomes `destroyed`, whoever destroyed it, and a destroyed
  row can neither connect nor join (`worker-channel.md` § Authentication), so a retired permanent
  machine that is still running cannot take work again.

**A template is owned, and assigned to projects.** `project_templates` — `project_id`,
`template_id` — created by the template's owner and only for a project they are a member of. This
is `identity.md` § Workers' `project_worker` with the noun changed, and it inherits that note's
argument unaltered: *"A project admin cannot reach for someone else's machine, because assigning
it spends its owner's credential and the money stays with whoever spends it."* It was true of a
machine's inference spend; it is true of its hourly bill for the same reason.

The scheduler, needing capacity for a job, looks at the templates assigned to that job's project
and creates from **the smallest** whose `accepts` includes the job's kind and whose resources fit.
Smallest rather than first: creating a thirty-two core machine for a job that declared one core is
how a fleet gets expensive without anybody deciding that it should. The machine inherits the
template's provider credential and its owner. It inherits **no inference credential**: a machine
holds none, and a job brings its own in the assignment (`docs/design/credentials.md`).

**And a machine made from a template serves the projects that template is assigned to, and no
others.** Placing a job was at first blind to it: `Workers.assignable/2` took any connected worker
that fit, so a machine made on one owner's account for their project ran every other project's work
too, and the rule above held for creating a machine and not for using one. The filter reads the
assignment as it stands, so unassigning a template stops its machines taking that project's work; a
machine whose template was deleted serves nobody and idles out. A permanent machine has no template
and serves the projects its owner assigned it to (`project_workers`, `identity.md` § Workers), and
nothing until then. A template may only hold a provider credential its owner owns — the id comes
from a form, and `Template.changeset/2` reads the credential's row and refuses anyone else's.

**And that is asked again when a machine is made**, because a changeset only guards the rows
written after it: a template saved before the check existed kept whatever credential it named,
and every machine made from it was billed there. `Forge.Workers` reads the credential's row
before it calls the driver, and one that is not the template owner's — or is for another
provider, the changeset's other half — is refused without a call and without a worker row, as a
failure of the template (§ A template that cannot make a working machine is taken out of
service). The two sites ask one function, `Template.credential_mismatch/3`, so they cannot
disagree about what a mismatch is.

**A machine comes from a template or it does not come.** There is no node fallback: a project
with nothing assigned creates nothing, and the scheduler says so.

**This reverses what this note first said**, and the reversal is worth recording because the
original argument sounded right. It ran: templates are opt-in, a project with none assigned falls
back to the node's configured provider and `max_workers` — how every machine was made before
templates existed — and *"without that fallback, shipping this would stop every existing
deployment creating a machine at all."*

What happened instead is that the fallback stopped a deployment working while looking like it was
trying. On the node this was found on, a Hetzner template existed, was never assigned to a
project, and so was never used — and every scheduling pass took the fallback, made a `local`
machine, failed `:no_image`, swept it three minutes later and did it again. Five machines, none
of which could ever have run anything, and no surface said *nothing is assigned here* because
from the scheduler's point of view nothing was wrong. A default that silently substitutes a
different machine for the one you configured is not backwards compatibility; it is a wrong
answer given confidently, and the operator's own Hetzner account was the only place it was
visible.

The other half of the old argument — that the fallback is what gives *could never fit* its
meaning — is answered better by carrying the reason, which § The gate now does.

`machine_size` goes with it, having had one reader. Node-wide `max_workers` stops governing
creation entirely: every ceiling is a template's, which is where the money already is
(`ui.md` § The affordance rule puts `max_workers` beside the price for the same reason), so a
surface that renders the node's number as a ceiling is rendering one nothing enforces.

**The ceiling is per template and shared by the projects it is assigned to.** `live_count/1`
counts every machine carrying that `template_id`, whatever project asked for it, so a template
assigned to three projects gives those three a pool between them rather than one each. A project
that needs its own ceiling needs its own template. A failed create holds a slot until the sweep
retires it, which is deliberate: it rate-limits a broken template to one attempt per sweep
instead of one per scheduling pass.

**Spend is bounded by `max_workers` per template, and by nothing else.** A money ceiling was
considered and dropped: the machine count is already a bound, and with `price_hourly` on the shape
the UI can render it as euros per hour without anything having to enforce a second number. The
cost is that the bound is in machines, so raising a template's `max_workers` quietly raises the
bill — which is why that field belongs beside the price in the UI and not on another page.
`identity.md`'s node-wide daily cap still pauses the node, and the ticket allowance still sticks a
ticket; neither is touched.

## A template that cannot make a working machine is taken out of service

A recipe that does not work is a loop: the scheduler wants capacity, the template makes a machine
or fails to, the sweep retires it three minutes later, and the next pass starts again. Nothing in
the platform tires of this. On the node this was found on it ran for hours — first as `local`
machines refusing `:no_image`, then as real Hetzner machines that booted, could not reach a
platform on `localhost`, and were destroyed at the timeout. The second kind costs money every
turn.

**A failed or abandoned image build counts against the template that asked for it**, the way a
failed create does (§ Putting the release's image into an account); the image not being published
does not, nor does a build merely running, and a build started by hand has no template to count
against.

**`worker_templates` gains `failures` and `last_error`, and disabled is derived from them.**
`disabled?` is `failures >= limit`, limit 3 and configurable; there is no third column saying so,
because a stored flag and a counter are two facts about one thing that can disagree. Enabling is
setting the counter back to zero.

**Two things count, and they are not the same failure.**

- **The driver refused.** No machine was made — a withdrawn size, an image the account cannot
  see, a location that will not sell.
- **A machine was made and never called home.** It is swept at `worker_timeout_ms` having never
  reached `ready`, which is `last_seen_at` still null. **This is the one that matters**, because
  every create succeeded in the case that cost money; a counter watching only refusals would have
  watched that loop run forever.

**A third counts with them: the platform refusing before it asks the driver**, because the
template's credential is not one it may spend — another user's, or another provider's (§ Whose
account). No machine is made and no worker row
is written, so nothing holds a slot and the refusal is not rate-limited to one attempt per sweep
the way a driver's is — which is the point: a template spending somebody else's account is out
of service after three scheduling passes rather than three sweeps, with *its provider credential
belongs to another user* as the last error.

**A `latest` that resolves to nothing is a member of that third kind and not a new one.** No
snapshot carries the mark, or the account's listing cannot be read at all: no machine is made,
the template's failure records *no snapshot carries the latest mark* or the driver's words, and
three passes take it out of service like any other recipe that cannot work
(§ Where a machine comes from).

A machine reaching `ready` sets the counter to zero: the recipe demonstrably works, and a template
that has made a hundred good machines should not be disabled by three bad ones spread across a
year. Consecutive, not cumulative.

**Only a machine's first `ready`, and only from the image the template still resolves to.** It used to be
every `ready`, and a reconnect says nothing about the recipe: every machine reconnects when the
platform restarts, so a machine made from last month's image, still busy with a long job, put a
template disabled by this month's image back in service at every deploy — and the loop this
section exists to stop ran again, three billed machines at a time. The same two conditions as
learning a protocol (§ A snapshot that speaks the wrong protocol): first is a row that has never
been seen, and the image is the concrete one copied onto the row at creation, compared against
the template's `resolved_image`, null matching null.

**A worker that connected and later went away is not a template's failure.** The machine worked;
something else happened to it. `last_seen_at` being null is what separates the two, and it is the
only thing that can.

**A disabled template stays assigned and stays listed.** It is skipped by `for_demand/2` and by
`could_ever_hold?/2` — not by `for_project/1`, which is what the page reads and what the operator
needs in order to enable it again.

**Only a person puts it back.** Editing a template does not re-enable it: a rename is not a fix,
and a template that quietly earns three more tries every time somebody touches it is the loop
again with extra steps. The page shows the count and the last error beside a `DISABLED` flag, and
`Enable` is its own action.

**Putting it back is an arrival, like assigning it.** A ticket whose job no template could make a
machine for is stuck with cause `placement`, and comes back by itself when the missing piece
arrives (`credentials.md` § How a job picks). Assignment was the only arrival that knew to do that,
so a ticket stuck on *every worker template assigned to this project is disabled* stayed stuck
after its owner fixed the recipe and pressed `Enable`: its job pending, nothing offered to the
scheduler, and nothing on the page to press — `Engine.retryable/2` refuses while the state's job is
pending. It was found on a node whose only template named a snapshot speaking protocol 3, refused
on three passes and disabled six seconds after the ticket's job was made; the owner pointed it at a
protocol-4 snapshot and enabled it twenty seconds later, and no machine was ever made. So
`enable/2` resumes placement in every project the template is assigned to, when it was disabled.
So does the counter going back to zero by itself, when a machine from the template reports for
the first time — but only when the counter was at the limit: from two to zero changes nothing the
gate reads.

**A wrong guess costs more than an event.** A resumed ticket the next pass cannot place is stuck
again two seconds later, and a ticket that goes stuck is pushed to every member of its project
(`Forge.Push.Watch` pushes each time an item starts waiting). So the arrivals are kept to things
that can change the pass's answer, and not widened to "anything happened to a template": enabling
one that was not disabled resumes nothing, and neither does a reconnect.

## A snapshot that speaks the wrong protocol

A template names an image, and an image carries a worker release, and a release speaks one
version of the channel protocol (`worker-channel.md` § Versions). A template whose snapshot the
platform refuses at join is a template that makes machines which are destroyed on arrival — the
loop of the section above, one billed machine per turn.

**`worker_templates` gains `image_build` and `image_protocol`**, read from the driver's listing
when the template is saved — `Provider.images/2` returns each snapshot's `build` and `protocol`,
which `Hetzner.images/1` reads from the labels `bin/hetzner-image` sets. They are never typed and
never taken from the form's params: the page looks the chosen image up in the listing it already
holds. `/templates` draws both beside the image, with `current` or `other build` against the
build this platform ships with, and *unlabelled* for a snapshot made before the labels existed,
which cannot be identified after the fact and is not guessed at from its date.

**A known protocol outside the range is refused before anything is asked of the driver.**
`Workers.create_from/1` compares `image_protocol` with `ForgeCore.WorkerProtocol.compatible?/1`
at every create, and a mismatch goes the way a credential the template may not spend goes: no
worker row, no request, `Provisioning.failed/2` with *its image speaks worker protocol N, and this
platform accepts A–B*, the job waiting with a sentence that sends its reader to the templates
page, and the template out of service after three passes. It is asked of the range at every
create rather than stored as a flag, so a platform upgraded to accept the protocol creates from
the template again without anybody touching it — unless it was disabled meanwhile, when `Enable`
is its own action as ever, and brings back the tickets that stuck while it was out (§ A template
that cannot make a working machine is taken out of service).

**Unlabelled is unknown, not compatible.** A template whose snapshot carries no label makes a
machine, logs a warning saying it is unlabelled, and lets the join decide — and the template
**learns** from that join, whatever it says: its `image_protocol` becomes the protocol the machine
sent, and its `image_build` the build, when it sent one. Refused, the machine is destroyed and the
check above stops the next create; accepted, the snapshot is known and made from as any labelled
one is.

**And until that join, the first machine is a probe.** While one machine from an image the
template knows nothing about is booting and has not joined, no second is made from it; a job that
does not fit the probe waits, with `at_capacity`'s sentence. Without this, the learning came too
late to mean anything: a queue of jobs that did not fit one machine made one each, up to
`max_workers`, all made before any had joined and all refused on arrival. With it, a bad unlabelled
snapshot costs one machine — not one per sweep, and not one per job waiting. A template naming no
image is not probed, and not warned about either: it boots the driver's default, which is the
host's own, and every Hetzner template names one.

- **It learns only if it still resolves to the image the machine was made from.** `workers.image`
  is the concrete snapshot copied onto the row at creation, beside the size and the figures, and
  the learning is a conditional update on the template's `resolved_image`: a template edited onto
  a new snapshot while the old one's machine was booting is not the one that was refused. It is
  `resolved_image` and not `image` because a template naming `latest` never holds a concrete id
  in `image`, so the comparison could never hold for one again — and this and the failure counter
  above would both have gone silently dead rather than wrong: a counter that never resets, and a
  protocol never learnt (§ Where a machine comes from).
- **Only a machine's first join teaches anything.** A later one may be running a release
  `bin/worker-update` put there, which says nothing about the snapshot, or be somebody holding a
  copy of the machine's token — who could otherwise teach the template a protocol that stops it
  making anything. First is a row that has recorded no protocol and has never been seen.
- **A permanent machine teaches nothing.** It came from no template.
- **Editing does not forget what was learnt, and does not carry it onto another snapshot.**
  Saving re-reads the labels, but staying on the same snapshot whose listing has no label keeps
  the protocol it has, or a rename would earn a known-bad snapshot another machine. Moving to a
  different one takes that one's labels, and what was learnt about the old one goes with it.
  **Same snapshot, not same `image`**: a template on the mark holds the word there and it never
  changes, so deciding by `image` meant a rename after the mark had moved wrote the old
  snapshot's build and protocol onto the new one — a machine made from an unprobed snapshot on a
  protocol nobody had verified, or a brand-new snapshot refused and the template disabled without
  one machine tried. `Template.learnt/4` is the rule and the one place it lives; a resolution asks
  it too (§ Where a machine comes from).

## Editing a template

`update_template/3` takes the acting user and the template's id, reads the row scoped to them,
and pins `user_id` to them as `create_template/2` does; a template somebody else owns is
`:not_found`, as it is for `enable/2` and `delete_template/2`. It used to take the row and no
actor, with the page's scoped read as the only thing deciding whose row it was (`identity.md`
§ Where the guard lives). Every field is editable, including the provider and the credential —
`Template.changeset/2` already refuses a credential belonging to a different provider — because
a template only describes how *future* machines are made. Values are copied at creation (§ Two
tables, and the second is only a recipe), so editing one never reaches a machine that exists,
which is what makes editing safe rather than alarming.

**An edit that changes what the template could hold is an arrival.** Of the answers that stick a
ticket (§ The gate), the one an edit can change is `{:no_template, :none_fit}`, and it is decided
by what `Provisioning.for_demand/2` and `could_ever_hold?/2` ask of a template: `memory`, `cores`,
`accepts`, and the protocol known of its image. An edit changing any of those, or the image itself
— which is how what is known of it changes (§ A snapshot that speaks the wrong protocol) — resumes
placement in every project the template is assigned to, as `Enable` does. The rest do not:

- `name` and `image_build` cannot turn a stick into a machine. `image_build` is read by nothing
  that places a job; `name` only orders templates of equal size, which picks between two that both
  fit and never finds one where none did. A rename is not a fix, here any more than for the failure
  counter.
- `resolved_image` is not in the list either, and does not need to be. Nothing that places a job
  reads it: of a template's columns, placement reads `memory`, `cores`, `accepts`,
  `image_protocol` and — only to tell a template on the mark from one naming a snapshot — `image`.
  An edit moves `resolved_image` only by moving `image`, which *is* in the list; a resolution
  moves it during the create attempt that asked for it, where the pass that wrote it is the pass
  acting on it (§ Where a machine comes from).
- `max_workers`, `idle_ms`, `provider`, `provider_credential_id` and `size` decide whether a
  create succeeds and when there is room for one — `idle_ms` through a full template's idle
  machine giving its slot up — not whether the template could hold the job. A template wrong in
  one of them makes the job *wait* — `at_capacity`, `credential_refused`, `create_failed` — with
  its ticket active, and the first pass after the edit acts on it with nobody's help. Where those
  failures end is a disabled template, which an edit does not re-enable, so a resume there could
  only stick the ticket again; `Enable` is what brings it back.

An edit to a disabled template that changes one of the fields it could hold still resumes, and
the next pass sticks the ticket again with the same reason — two events and a push to the
project's members, the price of a wrong guess (§ A template that cannot make a working machine is
taken out of service). Whether a job can be placed is the pass's to decide, and a second copy of
its rule here would be a second place for the two to disagree.

## Lifecycle is per template

`max_workers` and the idle-destroy period both move from node configuration onto the template, and
the second is the one that matters.

`worker-tier.md` § Idle destroy sets five minutes from M4's 35-second cold start. That number was
derived on one machine kind and it cannot serve two: an agent worker is cheap by the hour and its
warm Nix store is worth keeping, while a build machine is expensive by the hour and its warm store
is worth *more*, because a cold one re-fetches a whole toolchain over the provider's network
rather than over loopback. One number cannot be right for both, and which way it should be wrong
is different per template.

**The idle period is how a command worker stays warm, and that is load-bearing.**
`commands.md` § How a command gets the code is blunt about it — *"A command worker is warm or it
is not worth having"* — and argues it from measurements: M1 variant (c) puts a transplanted warm
build directory at 1.34× a warm local build, against M4's cold start, which is a seed fetch and a
Nix store population that M4 itself warns get worse on a real provider. A machine created per
invocation pays the second to avoid the first, for a build M1 times at about a second when warm.

That argument is a constraint on this design, not an observation beside it: **a per-template idle
period long enough to span the gap between a ticket's invocations is what makes commands
affordable at all.** Setting it short on a build template because the machine is expensive by the
hour is the mistake it warns against, and the number that decides it — how long between a ticket's
successive commands — is a dogfooding question nobody has answered.

**On a provider that bills by the hour the period is a floor, and the hour decides the rest.** A
machine is billed for every hour it starts, so it is decided on at each hour's leeway point, five
minutes before the hour ends: destroyed if it has been idle past its period by then and nothing
has a claim on it, kept for the whole next hour otherwise (`worker-tier.md` § The hour already
paid for). Warmth up to the hour's end is free, which makes a
short period on an expensive build template cheaper to get wrong than this section feared: what
the period now buys is only the hours *after* the one the machine is in.

**There is still no minimum warm count.** A floor — keep *n* machines of this template alive
whatever happens — bills with nothing running, and the idle period buys warmth for work that
actually arrives rather than work that might. It is deliberately not here, and if the idle period
turns out to be the wrong instrument it is one column on a table that already exists.

## Affinity on resume

`commands.md` § Always park frees a parked job's slice, which is the point of it. A consequence
that note did not follow through: a worker whose only job is parked has nothing running, is
therefore idle, and was destroyed on its template's period while the command it was waiting for
was still going — until a parked job became a claim on its machine (below).

**Nothing about correctness depends on this.** `worker-tier.md` § Hibernation and resume
reconstructs from the branch and the manifest, *never* from the conversation, and
`claude-code-events.md` § Resume is explicit: *"Resume is never required for correctness, and no
outcome depends on it."* A hibernated job resumes on any worker.

What was lost was the harness session, and that costs tokens. It no longer is: the worker
uploads the session's file after every run and puts it back wherever the job resumes
(`claude-code-events.md` § Resume), so what the machine that ran it still saves is the download
and a warm worktree. `commands.md` § Always park said the
first thing to measure was whether the session survives a park. **It is no longer a
measurement.** Two facts settled it: a parked job holds no slice, so its worker is
idle-destroyable; and `Workers.assignable/1` was first-fit by `inserted_at`, so even a surviving
worker was not preferred. Session reuse was unavailable by construction, most of the time.

**So the worker that still holds the worktree is preferred, and the rest fall through — which is
built.** `Workers.assignable/2` takes the demand and a preferred worker id, and
`Forge.Jobs.Scheduler` passes the job's `worker_id`, the machine it last ran on. When that one is
gone, full or will not take the kind, any other that fits is taken, so it costs nothing when the
machine is gone. The first fact no longer holds: **a parked job now keeps its machine**
until the last of its open commands would time out, so the machine is still there when the job
resumes unless a command outran its own timeout or a full template needed the slot
(`worker-tier.md` § The hour already paid for). The gap after that — the job back in the queue,
no longer parked, not yet placed — is covered by a second claim: a job that last ran on a machine
and has come back to the queue holds it for one idle period from its return. `may_invoke`'s
`max` should still be set as a cap on park cycles rather than a generous safety number, because
every resume reads its context again and context is this system's expensive resource.

**A command has a preference of its own: the machine holding its ticket's warm build.** A command
that would start from its ticket's command copy (`worker-tier.md` § The command copy) prefers the
machine of the ticket's latest usable copy — kept, not cleared, not past its two days, on a machine
that is not destroyed, and with that ticket's last command there inside the same two days. It is
the same shape as above with one difference, a wait: when that machine would take the command if
it had room, but has none now, the command stays pending for up to two minutes
(`Jobs.config(:warm_wait_ms)`) with the wait code `warm` and the sentence (which says "two minutes" whatever `:warm_wait_ms` is set to) *"Waiting for the machine
that holds this ticket's warm build: up to two minutes, then any machine with room."*, and no
machine is created for it meanwhile. After the two minutes it goes to any machine with room, or a
provider's create, as it would have. **It does not wait** when the machine is gone, disconnected,
or set not to take commands (ticket 74), when it no longer serves the project, when the ticket has
no usable copy, or when the command says `warm_start: false` — and a project that declares no
`keep_build` never has a copy, so none of its commands waits. **A preference never widens the
gate:** "would take it once it had room" is `Workers.assignable/3`'s own filters (serving the
project, status, health, updating, connected, `takes?`, `holds_when_empty?`) with the room test
left out, so the two cannot disagree about which machines are allowed. Every other wait still
reads "waiting for a machine".

## What this gives up

- **The single number was legible, and a surface said so in words.** `/workers` rendered *"A job
  is scheduled against memory, not against a count: one slice is 2.2 GiB, and a machine takes as
  many as its budget holds"*, with a `slices/1` dividing the budget by one constant. Every clause
  of that sentence stopped being true here: jobs differ, cores count, and machines differ from
  each other. `ForgeWeb.WorkersLive` now says *"A job is scheduled against what it asked for, in
  memory and in cores, and against the kinds a machine says it takes"*, with the slice a job that
  declares nothing gets, and shows each machine's memory and cores free rather than a count of
  slices — true, and not a figure anyone can do arithmetic with. `docs/design/ui.md` § The
  workers page is where it is designed, and there is no equally short true sentence — which is
  a real loss, not a formatting problem.
- **A template is a thing to get wrong.** Node configuration is reviewed when it is deployed; a
  row is edited by whoever has the page. Machine shapes that do not match reality now have a place
  to live, which is why the mismatch above is surfaced rather than silent.
- **Nothing here is measured.** The gate's cpu dimension is argued from the shape of the workload,
  not from a run: `docs/measurements.md` measured memory (M3) and contention on twelve cores (M2),
  and has never measured a machine whose cores are the binding constraint. § Open says what to
  measure first.
- **`max_workers` at 1 has never been exceeded.** `worker-tier.md` § Open has said so since the
  tier was written, and every per-template ceiling here is a generalisation of a number that has
  only ever held one value.
- **The headline property cannot be fully demonstrated yet.** *Keeping inference off the machine
  bought for builds* wants a worker declaring `accepts: [:command]`, and `:command` is not a job
  kind until `commands.md` lands. What is testable today is the same rule with the kinds that
  exist — a machine with sixty-four gigabytes going spare refusing a `:workflow` job because it
  takes only `:chat` — and that is what the suite asserts. The mechanism is proven; the case it
  was built for is one migration away.

## Open

- **A core reserve, if there is one.** Memory reserves 2 GiB for the system and the Nix daemon
  (`ForgeWorker.Config`). Cores reserve nothing, which is a guess in the other direction: on a
  two-core machine reserving one halves it. Start at zero and let a measurement move it. The
  memory reserve is no better founded — `worker-tier.md` § Open now records that it is traced to
  nothing and says what to measure — and both numbers decide how many slices a machine yields, so
  they are one piece of work rather than two.
- **Fractional cores.** Shared vCPU makes `cpu: 0.5` meaningful and the gate would work in
  millicores. Not in the first pass.
- **Whether ten minutes is the right age.** The reservation (§ The gate) waits
  `reservation_after_ms` before it holds anything, which trades a large job's wait against the
  small jobs' throughput. Nothing has measured either side; the figure to watch is how long a
  reserving job's `reserving` wait stands before it starts, against how many younger jobs waited
  `behind` it meanwhile.
- **A pass that only ever sees the oldest ten.** § The gate: ten pending jobs that can never be
  placed fill every pass, and every younger job on the node waits behind them — which any member
  can bring about by opening ten conversations in a project with no template. The fixes are a
  cursor that moves each pass past what it offered, or leaving out of the pass a job whose
  latest wait is one only a person resolves; either changes which job a freed machine goes to,
  which is the decision this waits on.
- **Caching `shapes/1`.** An API call per page render is wrong. Per credential, with a manual
  refresh, is the obvious shape and is not designed here.
- **Currency.** `capacity.md` § Spend caps is in dollars and Hetzner bills euros. A fleet spanning
  two providers has two currencies and nothing converts them.
- **`identity.md`'s residual, widened.** That note records that a subscription credential
  assigned to a project other people work in spends its owner's subscription on work they
  authored. A *template* assigned to two projects does the same for the hourly bill, and the
  answer is the same one: not decided here.
