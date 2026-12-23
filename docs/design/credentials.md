# Inference credentials: who funds a job, and how a job picks

Scope: the secret an agent authenticates with, who owns it, how a job comes to hold one, and what
the platform can say about what each one has spent. It carries out `identity.md` § Credentials
and replaces that section's mechanism, which put the credential on the machine: this note puts it
on the job.

`identity.md` stays the standard for who a user is and which projects they reach, and
`provisioning.md` for where a machine comes from and whose account pays for it by the hour. This
note is the third kind of money: the tokens a job spends while it runs.

§ Sequencing says what is built and what lands in which order.

## The credential belongs to the job, not to the machine

The first design — `identity.md` as written, and `worker-tier.md` § The worker image — gave a
machine one credential at creation, injected into the environment it boots with, and every job
that machine ran spent it. A worker template was to carry the credential its machines were made
with. It is simple, and three things about it are wrong once more than one credential exists:

- **Pooling is impossible.** A job cannot spread across several tokens if the token is a property
  of whatever machine it happened to land on. Two jobs on one machine spend one account however
  many the project has, and a rate-limited token idles every machine carrying it.
- **A second harness has nowhere to go.** A machine that boots with an Anthropic token has
  decided which harness every job on it runs, before any job exists.
- **Revocation cannot reach a running machine.** The token is in a file on its disk and in the
  environment of its release. `deploy.md` § Known limits recorded this: *rotating the agent
  credential reaches no existing machine.* The platform can refuse to create another, and
  nothing more.

So **a job chooses its credential when it starts, and the credential travels with the
assignment.** A machine holds none. What a machine offers is a harness it can run, which is a
binary on its image and not an account (§ What a worker offers now).

This reverses `worker-tier.md`'s reasoning that a credential "neither scoped to one job nor short
lived" does not belong in an assignment. That reasoning was about blast radius: a per-assignment
credential is in the job's slice, where the agent can read it. That is exactly where it already
was — the harness is the agent, and the agent's environment has always held the token. What
changes is that the machine no longer holds it *between* jobs, which is a smaller radius, not a
larger one.

## What a credential is

```
credentials
  user_id          the owner; nobody else reads, assigns or revokes it
  name             unique per owner
  harness          "claude_code" | ...        which driver it authenticates
  kind             "api_key" | "oauth" | ...  what the harness calls it
  secret           sealed, never loaded by an ordinary query
  daily_limit      nullable, in weighted tokens; recorded, never enforced
  weight_plan      nullable: "pro" | "max" | "ultra" | "team_standard" | "team_premium" | "custom";
                   null is *not set* (§ A credential's plan)
  weight_five_hour, weight_weekly   nullable numeric(5,2), set exactly when the plan is custom
  models           what the provider said it may use, at the last check
  checked_at       when that was
  revoked_at       set once, never cleared
```

**`harness` and `kind` are two columns because they are two questions.** Which driver the
secret is for decides which jobs may use it; what kind of secret it is decides how the driver
hands it over. Claude Code takes an API key as `ANTHROPIC_API_KEY` and a subscription token as
`CLAUDE_CODE_OAUTH_TOKEN`, and documented precedence puts the first above the second, so exactly
one is set and the other explicitly absent (`claude-code-events.md` § Environment and
credentials). A second harness is a module declaring its own kinds, not a migration. Both are
validated against the harness registry on save, the way a provider credential's provider is
validated against the driver registry (`provisioning.md` § Whose account).

**The secret is sealed with `Forge.Provisioning.Vault`**, under an associated-data label of its
own: a provider secret's ciphertext pasted into this column does not open, and the reverse does
not either. It is a map, like a provider credential's, so a harness that needs two fields is not a
migration; Claude Code needs one.

**It is never loaded by accident.** The field is `load_in_query: false` and `redact: true`: a
struct from an ordinary query does not carry even the ciphertext, and `inspect` would leave the
field out if it did. The readers are the check run again from the settings page and the function
that seals it for a worker, and both select it by name. A LiveView listing credentials therefore holds nothing secret in its assigns — not a
design intention but a consequence of the query, which is the only kind of guarantee worth having.

**Revoked, not deleted, and revoking destroys the secret.** Jobs reference the row, so it stays;
the secret is overwritten with nothing in the same update that sets `revoked_at`, because a
revoked credential is one the owner wants to stop existing and nothing will ever need it back. A
database check says a row has a secret unless it is revoked.

### A credential's plan (ticket 116)

**A pool can mix accounts of very different sizes** — two Claude Pro subscriptions and a Max — and a
mean of their utilizations that counts a full Pro as much as an empty Max says the pool is nearly spent
when most of its room is still there. So each credential has a **plan**, set by its owner, which gives
it a **weight per window**, as a multiple of Pro. The UI says *Plan*; the columns are `weight_plan`,
`weight_five_hour` and `weight_weekly`, because **`credentials.plan` already exists and is a different
thing**: what a ChatGPT login's own `auth.json` claims of itself, display only (`codex.md`), which is
never read for a weight.

| plan | five-hour · weekly |
|---|---|
| *not set* (the default; every credential before ticket 116) | 1 · 1 |
| Pro | 1 · 1 |
| Max | 5 · 5 |
| Ultra | 10 · 10 |
| Team Standard | 1.25 · 1.25 |
| Team Premium | 6.25 · 6.25 |
| Custom | the owner's two numbers |

- **One table, in code** (`Forge.Credentials.Plans`), read whenever a weight is needed. The credential
  stores *which plan* it is on and not the plan's numbers, so changing the table changes every credential
  on that plan. The numbers are from Anthropic's pricing page and help centre as of 2026-12-14, **may
  change, and are updated by hand when someone notices**: nothing is added to the release routine. Team's
  weekly multiple is not published and is assumed equal to its five-hour one.
- **Ultra's missing five-hour limit is not modelled.** A verified Ultra has no five-hour limit, but forge
  weights it 10 on both windows. If it reports no five-hour window it is simply not in that line, as an
  API key is not: counting a credential that reported nothing would break `capacity.md`'s rule that a
  line is drawn only from a reported figure. It is an approximation, and what an Ultra account reports is
  unverified.
- **Not set counts as Pro** (1 · 1), so a pool where no plan is set draws and picks exactly as it did.
- **Custom** is a number above 0 and at most 100 for each window, with at most two decimals. A plan that
  is not one of the six (or *not set*), and a Custom number outside that, is refused by the server whatever the form
  offered, and nothing is saved.
- **A Codex credential is offered *not set* and Custom only.** No published figure relates a ChatGPT plan
  to a Claude one, and the server refuses a named plan on it.
- **The owner alone sets it and sees it** — on the settings row, on `/usage` and in the usage panel
  (`Forge.Credentials.set_plan/3` answers `:not_found` for anyone else's, a node admin's included, and for
  a revoked one). Other members see only the pool's weighted figure; that a watchful one could infer
  something about a colleague's account from how the weighted line moves is accepted, as § Showing the
  windows already accepts it for the pool's line.
- **A change is recorded** as `credential.plan_changed`, as `credential.ruleset_changed` is: by the owner,
  with no project and no ticket, naming the credential and its old and new plan, Custom's weights
  included.
- **What reads it:** the weighted figure of a set (§ Showing the windows) and the pick's step 4 (§ How a
  job picks), which decide something; and the screens that say a credential's plan and weights, which
  only display them (the card, the panel's row, You). No rule condition, job, conversation or token
  reads it, and neither does the JSON API or MCP. A rule's *window used* and *used today* and the settings row's own windows and spend read the
  credential's own figures, unweighted.

### Checked on save

**A credential is tried before it is kept.** Saving one asks the provider for the models it may
use — `GET /v1/models`, the request the worker's probe used to make with the machine's token — and
three answers are possible:

- **Accepted.** The row is saved with the model list and `checked_at`.
- **Refused** (401 or 403). Nothing is saved, and the form says the provider refused it. A token
  pasted with a character missing is found here rather than at the first job, which would fail
  *Not logged in* on a machine somewhere and stick a ticket.
- **Unreachable.** The row is saved *unchecked*, with the reason. Refusing would make a node
  whose platform cannot reach the provider — the workers can, the platform might not — unable to
  hold a credential at all. An unchecked credential is usable, says so, and can be checked again.

The check is harness-specific and lives behind `Forge.Harness`, the platform's registry of
harness modules, beside `ForgeWorker.Harness` on the other side of the wire. The HTTP client is
injectable, so the tests answer it themselves.

**No error from the check carries the request.** Its headers are the secret. Every failure is
reduced to a fixed phrase — *timed out*, *HTTP 503* — before anything logs, stores or renders it,
because `inspect/1` on a library's error is how a client secret reached this repository's
production log once already: `Forge.Accounts.Oidc.describe_error/1` says how, and it is the same
class — an HTTP client's error carrying the request's headers.

**The model list moves with it.** `worker-channel.md` § What a worker offers had the machine ask
with its own token, because the list is the account's and the platform held none. The platform
now holds the accounts, so it asks, once per credential rather than once per machine join, and a
picker offers the models of the credentials in the project's pool — which is the set a job in
that project will actually run under.

## The pool

**project_credential** — `project_id`, `credential_id`. **The credential's owner creates this
row, and only for a project they are a member of** — `identity.md` § Workers' rule, applied to the
thing that now does the spending. A project admin cannot reach for somebody else's credential;
the owner decides which projects their money funds.

A project's **pool** is its assigned, unrevoked credentials. Several of them is pooling; one is
the common case and needs nothing else. **A credential ranks the same in every project it funds**:
its ranking comes from the ruleset its owner gave it (§ Rules and rulesets), and an assignment
carries no number of its own. A credential that should rank differently in one project says so with
a rule about the project.

When the owner leaves the project, their assignments to it go in the same transaction as the
membership: a credential, a template or a machine does not keep funding a project its owner can no
longer see. The same holds for `project_template` and `project_worker`, which had the gap before
this note found it.

## Rules and rulesets

**Which of a pool's credentials is tried first is its owner's to say, and when.** Three tables, all
a person's own, as a worker template is (`identity.md` § Credentials):

- **credential_rule** — `user_id`, `name` (unique per user, 1–100 characters), `condition` (a JSON
  object with a `kind`), and an effect: `priority` (0–99, lower is tried first) or `off`. A database
  check keeps the two apart: `off` has no priority and anything else has one.
- **credential_ruleset** — `user_id`, `name` (unique per user).
- **credential_ruleset_rule** — which rules a ruleset holds, in order, each at most once. A rule may
  be in any number of rulesets. The keys are composite with `user_id`, so that the database itself
  refuses a ruleset of somebody else's, or a rule of somebody else's in your ruleset, behind the
  context's own guard.
- **`credentials.ruleset_id`**, nullable: the one ruleset a credential follows. Revoking a credential
  clears it, so a revoked row never blocks the deletion of a ruleset.

**A credential's priority now is the effect of the first rule of its ruleset, in the ruleset's order,
whose condition holds.** *Always* holds every time, so placed last it is the ruleset's "otherwise".
With no ruleset, or no rule holding, the priority is **0**: a credential nobody has written a rule for,
which is every existing one, behaves exactly as before.

**One condition to a rule; combining is the ruleset's order.** "Both A and B" is the rules that hold
when either is false, first, with the credential's usual effect, then the combined effect under
*always*. That is why every condition can say its other side. The kinds, all of them UTC where they
read a clock:

| Kind | Holds when |
|---|---|
| always | every time |
| days | the day is one of the chosen ISO days, Monday 1 to Sunday 7; at least one |
| hours | the time is from `HH:MM` (included) to `HH:MM` (not); an end before the start crosses midnight; equal ends are refused |
| dates | the date is from one to another, both included; an end before the start is refused |
| resets within | the five-hour or weekly window resets within `Nm`, `Nh` or `Nd` (1 minute to 7 days) and the reset is still ahead |
| window used | the window's utilization is above, or below, a whole percentage, strictly |
| used today | what `used_today/2` says is above, or below, a figure in the token notation, strictly; no usage is 0, a known figure |
| project | the job's project is one of, or none of, a list that is not empty |
| chat or job | the work is a conversation (a workflow's chat step included: a person is in it), or any other job |
| model | the work's model (`Jobs.model_for/1`: the job's, else its project's) is one of, or none of, a list of up to 100-character values; with no model at all, *one of* does not hold and *none of* does |

**A condition whose figure is unknown does not hold**: a reset or utilization the credential never
reported, or of a window that has rolled over since. Conditions about the work are read from the
job doing the picking, so one credential may have two priorities at the same moment for two jobs.

**Off** is a third reason a credential is not free, beside limited and held. A rule *always → off* is
how an owner parks a credential by hand.

**Editing a rule changes every ruleset that holds it, and editing a ruleset every credential that
follows it, from the next pick on.** Nothing running moves. **Deleting what is in use is refused**,
naming the rulesets or the credentials, and nothing is deleted or detached; the foreign keys are the
backstop for a race, and are `no action` rather than `restrict` because deleting a user cascades to
credentials and rulesets in one statement.

**Only the owner sees or changes any of it.** Every function takes the acting user and an id that is
not theirs is `:not_found`; a project condition names only projects the owner is a member of when it
is saved (a rule that names a project they later leave keeps it and matches nothing, since their
credentials leave that pool with them). No other member, project admin or node admin reads a rule, a
ruleset, which one a credential follows or its priority now, and **nothing reaches a job, a
conversation, a token, the JSON API or MCP**.

**Recorded.** `credential_rule.created`, `.changed` and `.deleted`, the same three for
`credential_ruleset`, and `credential.ruleset_changed`, each by the owner, with no project and no
ticket (so in no project's Activity), naming what changed with its old and new content. A job's move
between credentials stays `job.credential_changed`, with no reason.

Where it is drawn: `ui.md` § Account settings (Follows and the *now* line) and § Credential rules.

## How a job picks

At a job's **first** start, from its project's pool, for the job's harness:

1. Drop revoked credentials and credentials for another harness.
2. Drop credentials that are **rate-limited** (their latest `rate_limit` event reports a status not
   beginning `allowed`, with `resets_at` still in the future, § Rate limits are per credential),
   **held** by another run (§ Holding a login) and **off** by their owner's rules now.
3. Keep only the credentials with the **lowest priority now** (§ Rules and rulesets).
4. Of those take the one that has **spent least today for its size**: what `used_today/2` says it spent
   (weighted tokens, UTC) divided by its plan's **five-hour** weight (§ A credential's plan), the
   oldest winning a tie. A credential with no plan set divides by 1, so a pool where no plan is set
   picks exactly as it did. The five-hour weight, not the weekly one, because it is the window that
   runs out first in practice.

A pool whose owners wrote no rule is at one priority throughout, so step 3 keeps all of it and the
pick is the one step 4 makes. **A plan never lifts a credential over a better priority**: it decides
only among credentials of the same priority now. **Lower priorities are reached only by falling through**: a credential
is picked only when every credential with a better priority now is limited, held or off.

`jobs.credential_id` records the choice, written in the transaction that marks the job running.

**At every later start** — a job resuming after a question, re-queued after its worker was lost
or after its credential's limit stopped it, extended by a person after it ran out of budget, a
conversation reopened — **the job keeps its credential while it is usable**: not revoked, still in
the project's pool, same harness, not rate-limited, not held by another run and not off — **unless a
free credential with a better priority now exists**, in which case it picks again by steps 1–4.
It moves up a tier or off a credential it cannot use, **never sideways**: a free credential of the
same priority that has used less is no reason to move, since that only evens out the day's spend and
may cost a prompt cache. Spreading inside a tier is for first picks. **Never mid-run**: a rule that
starts or stops matching moves no running job and stops none, and a conversation keeps its
credential until it is next opened. A job that starts again on a fallback credential moves back to a
free better one, whatever the length of the pause (nothing measures it), which is the point of
ranking; the cost is the prompt cache the session built, which lasts under an hour.

- **Rate-limited, off or held, it moves if it can.** It picks again from the rest of the pool by the
  same steps, and starts on that. Only when nothing is free does it wait, pending (§ A limit reached
  mid-run). Moving costs the prompt cache the session built on its first account; waiting hours for a
  reset with a free credential beside it costs more.
- **Unusable, it picks again** — its credential revoked, or taken out of the project.

Either move is an event, `job.credential_changed`, naming both and no reason, so a move up reads the
same as a move off a limited credential. **Spend does not move with the job**: each run is a row of
its own carrying the credential it ran on (§ Spend), so a job that ran on two credentials is on both
of their figures, each for what it spent there.

What a pick cannot do is refuse loudly or wait silently for the wrong reason, so the outcomes are
kept apart:

| state | what happens | who resolves it |
|---|---|---|
| nothing in the pool for this harness | the ticket sticks: *no credential is assigned to this project* | a person assigns one |
| everything in the pool is rate-limited | the job waits pending; the ticket stays active; the pass after the earliest reset starts it (**a job of a ticket on hold is not placed at all**, so it does not resume until a person releases the ticket — `workflow-grammar-v1.md` § Holding a ticket) | time |
| everything in the pool is off | the job waits pending and the ticket stays active: *Waiting for a credential: every one this project may use is switched off by its owner's rules for now.* Off is a rule's, and the pass (every few seconds) notices when none matches | time, or the owner |
| everything is limited or off, at least one of each | the same, with *…is rate-limited or switched off by its owner's rules for now.* | time, or the owner |
| everything is off or held, none limited | the same as everything off: the hold is not named, as a limit's sentence does not name holds | time, or the owner |
| everything is held | the job waits on the holds, as before | a run ending |
| its own credential is limited or off, another is free | the job moves to the free one and starts at once | — |
| a credential is found | the job goes on to be placed on a machine | — |

Neither new sentence names a credential, a rule or a person, as a limit's and a hold's do not.

**The credential is resolved before a machine is.** A job with no credential does not ask for
capacity, so an empty pool never creates a machine that could run nothing — the loop
`provisioning.md` § A template that cannot make a working machine is taken out of service exists
to stop, arriving by a different door.

**A stuck ticket comes back by itself when the thing it waited on arrives.** Sticking for a reason
about *placement* — no template, no credential — records that cause on the `ticket.stuck` event,
and assigning a template, a machine or a credential to the project re-activates the tickets stuck
for it. Without that, a stuck ticket holding a pending job was a dead end: `Engine.choose/4`
refuses a transition while a job for the current state is live, so there was nothing a person
could do from the product once the missing piece arrived. That was already true of the
`{:no_template, _}` reasons; this closes it for them as well. If the assignment did not in fact
fix it, the next pass sticks the ticket again, which is one stick — and one push to the project's
members — rather than a loop.

**An arrival is anything that can turn the pass's answer from a stick into a machine**, and an
assignment is only the first. The tickets of every project concerned come back when:

- a template, a permanent machine or a credential is assigned to the project;
- a template assigned to it goes back into service — its owner's `Enable`, or the first `ready` of
  a machine made from its current image while its counter was at the limit (`provisioning.md`
  § A template that cannot make a working machine is taken out of service);
- a template assigned to it is edited in what it could hold (`provisioning.md` § Editing a
  template);
- the owner of a permanent machine assigned to it changes what the machine offers
  (`Workers.set_offer/3`: all three figures are ones the pass reads);
- a permanent machine assigned to it reports `ready` offering the gate something its row did not:
  memory where it had none, or a harness that takes other jobs — another driver, or per-job
  credentials where it had none. Those are the two things `ready` can widen. A machine assigned before it ever booted has neither, so the pass after its
  assignment sticks the ticket again, and its first report is when it actually arrives; a machine
  updated to a release that takes each job's credential arrives at the reconnect that says so.
  Cores and kinds are left out because `ready` only ever fills them from nothing, and nothing is
  ungated: it can narrow what a machine holds, never widen it. A machine the platform made is
  left out too — its figures are its template's, which arrives on its own — and counting it put
  every stuck ticket in the template's projects through an unstick and a re-stick, and a push,
  each time a machine booted. A reconnect reporting what it reported before is not an arrival:
  every worker reconnects when the platform restarts.

A wrong guess is not free: the next pass sticks the ticket again, and a ticket that goes stuck is
pushed to its project's members (`provisioning.md` § A template that cannot make a working
machine is taken out of service).

What is left out never decided a stick. A credential re-checked: the pool is its assigned,
unrevoked credentials, whatever the provider last said, and nothing un-revokes one. A machine
leaving `unhealthy`: one that could hold the job when empty makes it a queue, `at_capacity`,
whether healthy or not, and a queue sticks nothing. A machine given an owner (`Workers.adopt/2`):
which machines serve a project is read from assignments, not owners. **One gap is known.** A
machine's protocol is written at its join, before its `ready`, so a reconnect running a release
that speaks a newer protocol but reports the same harness is not seen as arriving; a ticket stuck
because its job needs a protocol no machine spoke waits for the next arrival of another kind.

A conversation has no ticket to stick. One whose project has an empty pool stays pending, which
is `provisioning.md` § The gate's standing gap for chats, not a new one.

**A swap in place is not a move mid-run** (§ Swapping a credential in place): it happens after the
harness has already stopped on its own credential's limit, and it picks by steps 1–4 at the moment the
platform answers, rules, priorities and sizes included.

## Rate limits are per credential

`capacity.md` reads *the* window from the most recent `rate_limit` event, which is right with one
token and wrong with two: a limit is an account's, and the latest event on the node might be
another account's. So the platform stamps the job's `credential_id` onto every `rate_limit` event
it records, and a credential's window is the latest event carrying its id. The rule for reading it
is `capacity.md`'s unchanged — anything beginning `allowed` permits, anything else blocks until
`resets_at`, and a `resets_at` in the past means the window rolled over and nothing is known. A
report with no `resets_at` does not block either: it says nothing about when it would end, and a
job waiting on it would wait on nothing (`Forge.Credentials.limited/2`).

**A credential has one window per kind of limit.** Every report names its `rateLimitType` —
`five_hour` on all 87 recorded in `capacity.md`, `seven_day` by third-party reports — and a report
about one window says nothing about another. So whether a window blocks is the latest report *of
its type*, and a credential is limited while any of them blocks. Step 5 read only the latest
report, whatever its type, and a weekly block followed by a five-hour `allowed` would have looked
free.

**`unifiedWindows`.** Newer Claude Code adds the utilization and reset of each window —
`five_hour` and `seven_day` together. It has been seen here (2026-10-29; the version of Claude Code that sent it was not
recorded), and a report does not always name every window: one naming both was followed on the same
credential by a newer one whose `unifiedWindows` held only `five_hour`. The driver maps it when present and a window takes its utilization and reset from
whichever report naming it is newest — as its own type or in `unifiedWindows` — until its reset
passes, so a report that leaves a window out leaves it as it was. When the newest report naming a
window gives no utilization, the newest figure given for the same reset stands; a different reset
is a new window and starts with none. Whether it *blocks* still comes only from a report's own
status, because `unifiedWindows` carries none. So it is drawn from (§ Showing the windows), and
nothing decides on it. A window that blocks keeps its blocking report's reset, **but only while that
reset is ahead**: once it has passed, or when the report had none, the report blocks nothing and the
newest naming gives the window's figure and reset again (ticket 90: a `seven_day` report that was
rejected stays the week's own report until another of that type replaces it, which never comes now
that every report is typed `five_hour`, and kept the week off the page for good).

**The stamp is the platform's, from the job's row, when the event arrives**
(`Forge.Jobs.record_harness_event/2`). Not looked up later through the job, because a job whose
credential was replaced would then carry its old account's window onto the new one; and written
over whatever the payload carried, `nil` included, because the payload is the worker's and one
naming a credential of its choosing would steer every pick away from somebody else's. What the
worker reports about the job's *own* credential is trusted: it is running the job with that
credential in its environment, so a false report costs no more than the job itself could. That
includes a reset years away, which nothing but a later report or the date clears; the owner sees
it on `/users/settings`. A reset past the end of the calendar is read as no reset at all, because
reading it would raise in every scheduler pass that did.

`claude-code-events.md` listed the mapping from `rate_limit_event` to `harness.rate_limit` as done
while the driver still let the message fall through to `harness.unknown`. It is mapped now,
because the pick reads it. **No rejecting status has been observed** (`capacity.md` § Open), so
the path that passes over a limited credential is written from the naming convention, and the
first window genuinely exhausted is what verifies it.

## A limit reached mid-run

Claude Code in `-p` mode does not wait out a limit — by third-party accounts, since none has been
recorded here: the process ends, with an error. Before this section that was a job ending
`error`, and the workflow went on as though the agent had failed at the work. It had not, and a
job stopped by its account's limit is not failed.

**How the platform knows: from the result, not the timeline.** The runner keeps the last
normalised `rate_limit` event of its run and reports it in the result's harness summary as
`rate_limit`. A run was **stopped by its limit** when it finished `error`, was not killed, and
that report blocks by § Rate limits' rule — a status not beginning `allowed`, a reset still ahead.
The timeline's events are unacked and best-effort (`worker-channel.md` § Delivery), so a lost one
would turn a limit back into a failure; a result is re-sent until the platform acks it. A
third-party report names the blocking status `rejected`; this repository has not seen one
(`capacity.md` § Open), so the rule is the naming convention's, and the first real exhaustion is
what checks it.

**This is the fallback.** A swap in place (§ Swapping a credential in place) is tried first, from
protocol 19; what follows is what happens with nothing free, no answer or an older worker, unchanged,
its budget included.

**What happens to the job.** The run is recorded like any other — cost, turns, session,
transcript, and the work, which the worker pushed to the branch before it reported
(`decisions.md`). Its documents are not: the job is not done, and its next run writes them. Then
the job goes back to `pending` instead of `finished`, keeping its harness session, and
`job.rate_limited` names the credential, the window and the reset — **in the same fields and under
the same stamp as a harness report**, so the windows read it as one. The timeline's own copy of
the report is unacked, and lost, it would leave the pick believing the credential free and
sending the job straight back to it. Its machine is released. On the next pass the pick decides exactly as at any later start: another credential
free, and the job moves and starts again at once; none, and it waits until the earliest reset,
after which the next pass starts it. Nobody is asked to do anything either way; the ticket stays
active and out of the queue, as `capacity.md` § Four exhaustions requires of a pause that time
resolves.

**A resume the limit refused keeps its session.** Refused before the harness started, it looks
like a resume that never got going — no model, nothing done — which the platform re-queues fresh,
throwing the session away. The limit is asked first.

**Where it resumes.** The scheduler already offers a job to the machine that last ran it first
(`provisioning.md` § Affinity on resume). There the harness session is still on disk and the run continues
with `--resume`, on whichever credential the pick gave it. Anywhere else — the old machine
reclaimed while the job waited — the worker puts back the session file the last run uploaded
(`claude-code-events.md` § Resume). One that cannot be put back, or that the harness refuses, is
a resume that never started, which the platform re-queues as a fresh run
(`Forge.Jobs.complete/2`).
A fresh run starts from the branch, which holds everything the stopped run did: `decisions.md`'s
rule that resuming reconstructs from the branch and the manifest, never from the conversation.

**A job waiting for a reset holds no machine, and does not keep other machines up.** The idle
sweep ran only on a pass with nothing pending, and a job waiting for a reset *is* pending: one
limited job would have kept every idle machine on the node alive for as long as it waited, a
week for a weekly limit. The sweep now runs at the end of every pass whatever is pending
(`docs/design/worker-tier.md` § Idle destroy), so a limited job, which is given no machine, holds
none up. It records `limited` as its wait reason (`docs/design/provisioning.md` § The gate),
without a reset time: the reason is recorded once, and the soonest reset can move while it stays
`limited`, so a time in the sentence would go stale.

**What it leaves alone.** A resumed run gets its state's budget again, as a job resuming after a
question already does; the ticket allowance and the daily cap, which include the stopped run's
cost, bound the total. A conversation is not re-queued by itself: a person is in it, it loses
its machine as it does on any ending that was not the person's, and the pick applies when it is
opened again.

## Swapping a credential in place (ticket 105)

**What it is.** When the credential a running workflow job or chat is on blocks, and another
credential in the project's pool is free, the worker keeps the machine, the job directory, the
checkout and the harness session, asks the platform for the next credential, and starts the harness
again with `--resume` on it. Before this a limited job went back to `pending` and lost its machine
(§ A limit reached mid-run), and a chat stayed on the limited credential until it was reopened. It
is one run continuing: what is left of its budget, its clock and its correction rounds.

**When.** Only when the run's **own credential blocks** — its latest window report has a status not
beginning `allowed` and a reset still ahead (`ForgeCore.RateLimit`, the one rule `blocks_until/2`,
the worker's trigger and the platform's check all read) — **and the harness stopped because of it**:
in prompt mode the process ended in `error`, not killed (the worker's `swap_wanted/2`), in a
conversation a turn ended in error with such a report. Nothing else starts one: a credential
switched off, revoked or out-ranked mid-run, a report that does not block, a run whose branch moved
under it (`outside-work.md` § A job's push), a job of a ticket on hold, a credential the provider
refuses (a dead key is not a limit). **A swap is not a mid-run move**
(§ How a job picks, *never mid-run*): it happens after the harness has already stopped on its own
credential's limit.

**What it swaps to.** The platform picks by § How a job picks, steps 1–4, **at the moment it
answers**: the same harness, not revoked, not rate-limited, not held by another run, not off now;
the best priority now; least used today for its size. The credential that just blocked is dropped by step 2,
because the platform records the report the worker sends (stamped with the job's own credential,
never one the worker names) before it picks. Never a limited, an off, a held or another harness's
credential. When nothing is free the answer is *no credential* and the run ends exactly as § A limit
reached mid-run says: a workflow job back to `pending` with `job.rate_limited`, a chat staying on
its credential, showing rate limited, until it is reopened. A run may be swapped again when its new
credential blocks in turn; each swap drops the one that blocked, so it cannot loop. There is no cap
on swaps: the swap hands the agent one more of the pool's credentials sooner than the re-queue
would, which already moves a job through the pool.

**On the machine.** The worker asks with what the stopped part reported — its window report and, for
a workflow job, its usage and the refreshed Codex login (a chat's turn report already carried both, and
its request carries an empty `harness`) — and **waits up to five minutes** for the answer
(`:swap_wait_ms`). The harness is ended if it still lives (a conversation's may outlive its
turn), the old secrets file is gone, and the new process starts with `--resume` of the same session
and the new credential in its environment through the sealed path of § Delivery to the machine —
nothing else of the old credential reaches it, and a Codex `auth.json` is the new login — or **no
file at all** when the new credential is an access token, the shell prefix removing the one the first
login left (`ForgeWorker.Harness.Codex`), so that a login the platform has taken back and may have
handed to another run is never read again. Masking covers every credential the run held: the
runner's events, the link's reports, and — as the link tells the job's task of each credential as it
comes — the transcript and the session that are uploaded when it ends, and a conversation's session
after every turn. **A Codex login's refreshed tokens are known only from the `auth.json` as it is when
something is masked**, which the swap replaces or removes: so when the link relays the answer it reads
the file as it stands, **before** the runner is answered (`Secrets.retire/2`), seals it as a credential
is sealed, and adds it to what the link, the job's task and a conversation mask with. Nothing is pushed or fetched in between.

- **Prompt mode** hands the resumed process the same continuation a run resumed after a limit gets
  (`ForgeCore.Prompt.continuation/4`) and **only what was left of the run's budget**, tokens and turns.
  A run with nothing left ends `budget_exhausted` without asking. **One run, one clock**: the time
  limit keeps counting from the run's start across a swap, the wait included; when it runs out during
  the wait the worker stops waiting and ends the run as a limited run, never as a timed-out one. The
  correction rounds are counted across the swap: `max_corrections` for the whole run.
- **A conversation** is sent every message the cut-off turn was answering, after one line saying the
  previous answer was cut off by a usage limit and continues on another credential
  (`ForgeCore.Prompt.cut_off/0`). A message held behind that turn goes after it, as always; none is
  lost and none sent twice. The conversation's own cap counts what both credentials spent.
- **A resume the swapped process cannot make** ends as a resume that never got going does today
  (`Forge.Jobs.complete/2` re-queues it as a fresh run), the new run closed on the new credential.

**On the platform** (`Forge.Jobs.Swap.answer/3`, one transaction with the job row locked): the
blocking report is recorded as `job.rate_limited` is today, now with the `run_id` it ended; a Codex
login is returned through `put_renew/3` **before its hold ends**; the old run is closed with its
usage **on the old credential**; a new `job_runs` row opens on the new one on the same worker,
carrying the old run's extension; `jobs.credential_id` moves; `job.credential_changed` names both
and the request's `ref`. Spend for each credential is exactly what was spent on it (§ Spend). The
run's usage still counts against the ticket allowance and the node's daily cap. The platform answers
only a worker at protocol 19, only for a job running on that worker with a live run, only a job that
is not a command, not cancelled and whose ticket is not held, and only when the report it was sent
blocks. Anything else is *no credential*, and records nothing. A request is answered by its `ref`:
sent again after a reconnect, it gets the same credential and swaps nothing twice — a platform
restart never strands a swap. No migration: `job_runs` already holds a run per credential.

**An answer the worker did not take.** A wait that ran out, a cancel, a chat closed during the wait:
the run ends as today and its result (a chat's `hibernated`) carries `harness["credential_request"]`,
the ref it did not take. If the platform swapped for that ref, it closes the swap's run with nothing
on it, adds nothing to the job, the ticket or a credential (all counted at the swap), and records
the end as a limited run. **For a chat this differs from "as today" in one case**: a harness that
survived its limit is ended when the wait runs out, so that it cannot go on spending on a credential
the platform may have already left. An answer that arrives after the wait is ignored by the worker.

**What a person sees.** `job.rate_limited` reads as its window and reset, `job.credential_changed`
as *moved to another credential*, for every member and naming nobody. A credential's name reaches
only its owner (`ui.md` § A chat, § The job page): the `credential` fact, *on {name}* on a run, and
*usage limit · continued on {name}* in a chat's Talk.

**Not verified here.** No rejecting status has been observed (`capacity.md` § Open), so the trigger is
the naming convention's, like the path it sits in front of. Nor whether Claude Code in a
conversation's streaming mode ends its process or only the turn on a limit; the worker ends it
either way. None of the Codex side has run against OpenAI. The suite drives the path with the fake
harness.

## Spend

**A credential's spend is a query over the runs that used it.** A job starts once or many times —
after a question, after a lost machine, after a limit — and each start is a **run**:

```
job_runs
  job_id         the job
  credential_id  what this run spent; nullable only for runs from before credentials
  worker_id      where it ran
  started_at     when this run started
  usage          what it used, in weighted tokens, recorded as it reports (`tokens` by kind, `models` — each named model's tokens by kind, null where nothing was kept per model (ticket 120) — and Claude Code's own `claude_cost_usd`)
  finished_at    set when it reports
```

A run is inserted in the transaction that marks its job running, and costed when it reports: a
workflow job's result, a conversation's turn. **A credential's figure for today is the sum over
its runs that started today in UTC**, and `Forge.Spend.day_total/1` sums the same rows for the
node, so the two add up rather than disagree about the edge of a day.

**A swap in place is a new run** (§ Swapping a credential in place): the stopped run closes with what
it used on its own credential, and the next opens on the new one at the swap, so each credential's
figure is exactly what was spent on it, and the *started* readouts (`Runs.started/1`, the job page)
show the swap's start where they used to show the run's. A run is counted by the day it started.

`jobs.credential_id` stays, as the credential the job is on *now*, which is what the pick reads.
It stopped being what spend is read from when a job became able to move: summed over jobs, a job
that ran on two credentials would have put all of its cost on the one it ended on. The old query
also put a job that resumed the next day wholly on the day it first started; per run, each day
has what was spent in it. The migration writes one run per job that ever started, with its
credential and its whole cost at its first start — exactly what both figures said before it.

`daily_limit` is shown beside it and **enforced nowhere**, as `identity.md` § Credentials
decided. The ticket allowance and the node-wide daily cap keep enforcing exactly as before. The
pick does read spend, but only to prefer a credential among those of one priority, divided by the
credential's size (§ A credential's plan); a credential
over its limit is still picked when it is the only one. **A rule may read it too**: *used today above
4M* is the owner's own rule about their credential, and it does not make the limit enforced.
`Forge.Credentials.used_today/2` is the query.

Each row on `/users/settings` says what the credential spent today, the limit beside it with
*not enforced* written out, and *rate-limited until* the reset when it is (`ui.md` § Account
settings). That is what an owner with several credentials in a pool reads to see which one the
pool is leaning on.

## Showing the windows

Three places, all drawn by `capacity.md`'s rules — a line only from a utilization the provider
reported, a reset from any known one, neutral and never accent — and laid out by `ui.md` § Usage.

- **Each row on `/users/settings`** (the You page) carries its credential's windows: five-hour and
  weekly, each its line with its utilization when one was reported, its reset, and *rate-limited*
  in warning colour while it blocks. A credential that has never reported a window — an API key, as
  far as anything recorded here shows — draws none.
- **The usage lines** frame the top bar on every signed-in page, one per window, **of a set of
  credentials chosen by the page**: on a page about a project — the project, a ticket, a job, a
  conversation in it — that project's pool, which is what its work draws on; everywhere else the
  viewer's own credentials. For each window the line is the **weighted mean utilization** of the
  credentials in the set that have reported one (ticket 116): the sum of each one's utilization times its
  plan's weight for that window, over the sum of those weights (§ A credential's plan). **A limited
  credential counts as full at its own weight**; one that reported nothing for the window is left out of
  both sums. **With every weight equal it is exactly the plain mean it was** — each weight is divided by the
  smallest in the set before the sum, so that equal weights are 1.0 and not, at 5 or 6.25, a float a hair
  off — so a set with no plan set anywhere draws what it drew. Where it is written out it says what it averages over — *2 of 3
  reporting · weighted by plan*: of the credentials that have a known window of that kind, how many gave
  a utilization (it counts credentials, not weight) — because a mean over the ones that happen to have
  reported is a different claim from one over all of them, and the **soonest reset** in the set. A
  set in which nothing has reported a window draws nothing. **It is the one figure wherever a set's
  window is drawn**: the lines and the desktop digits, the usage panel, the cards on `/usage`, the
  pace and the shares that split the figure among items. What reads one credential's own figures
  stays unweighted (§ A credential's plan).
- **The usage panel** (opened from either line or from the desktop digits) breaks the set down: its two
  windows, and **the viewer's own credentials, named, soonest five-hour reset first**, each with its plan,
  its state (free, limited until a time, off by a rule, in use by another run) and one line per window
  with its figure and reset. It names only the viewer's own: on a page about a project, the rest of its
  pool is one unnamed line with its weighted figure and soonest reset. It no longer says what is
  spending the window: that stays on `/usage`.
- **`/usage`** is about the viewer's own credentials and **lists every live one as a card** (ticket 116):
  its name and plan, its two windows and their resets as far as it reported them, whether it can take
  work now (free, limited until a time, off by its rules, in use by another run), its priority now as the
  settings row's *now* line works it out, and what is running on it, jobs and chats counted apart and
  linked. A running item in a project the viewer is not in is counted and never named or linked. **It is
  live**: an ordinary LiveView on the platform's `"credentials"` topic, redrawn when a run starts or ends
  on one of the viewer's credentials, a window report arrives for one, or its plan is changed, and — in
  a second message that carries its owner, since a credential just added is in no set the page drew —
  when one is **added or revoked**; its handler drops a message that names none of the viewer's
  credentials, or another owner, before it reads anything. A rule switching a credential
  on or off is the clock passing, not an event, and shows within a minute.

A project's pool holds other people's credentials, and the line over it is an aggregate of their
accounts' usage. That is shown to the project's members, whose work those credentials fund; with
one other person's credential in a pool, the aggregate is that person's usage, which is accepted as
the price of the line meaning *what this project can still draw on*. **A row that names a
credential stays its owner's alone** — on `/users/settings`, in the panel, on `/usage` — so a
member reads how full the pool is and never whose credential is filling it.

The lines, the panel and `/usage` are built (`ForgeWeb.Capacity`, `ForgeWeb.UsagePanel`,
`ForgeWeb.UsageLive`); the panel reads the set its line averages from the capacity assign's `:set`
and names a credential only when the viewer owns it (`Forge.Usage.credentials/3`). The rows on
`/users/settings` draw each window as a usage line with its figure (`UserLive.Settings`).

## Delivery to the machine

The assignment gains a `credential`: its harness, its kind and its secret — **sealed for that
worker and that job**. The platform opens the Vault and seals again for the wire in one function,
so the plaintext never sits in an assignment map, a channel process's state or mailbox, or a crash
report of any of them.

- **The key is the worker's token.** The platform keeps the SHA-256 of a worker's token
  (`Forge.Workers.create/1`), and the worker holds the token and can compute the same digest; the
  key is derived from that digest. AES-256-GCM, a random nonce per seal, the job id as associated
  data so a sealed credential cannot be replayed into another job.
- **The worker opens it at spawn, inside the harness driver's credential function** — the same
  zero-arity function `ForgeWorker.Harness` already accepts so a secret never sits in process
  state. The runner, the conversation process and the channel process hold ciphertext only.
- **What this buys is logs and crash reports, not a second layer against the database.** Whoever
  can read `workers.token_hash` and a captured assignment can open it. Before this the machine's
  token was in its environment file, readable by root on that machine, for the machine's whole
  life; now it is in a job's environment for that job's run, which the agent could always read.
- **And in that job's environment only.** It went to the unit as `--setenv`, and a unit's
  environment is a property systemd shows every user on the machine, so every other job there
  could read it while the job ran. It now reaches the process through a file the unit is handed
  with `LoadCredential=`, as every secret does (`worker-tier.md` § The job slice,
  `secrets.md` § Delivery).

- **On a Windows machine this is weaker, and says so** (ticket 101). The key is still the worker's
  token, and the job's credential still reaches the process through the harness driver's function and
  is never written to a file. But **every job on that machine runs as the one Windows user that also
  holds the token in `worker.env`**, so any job can read the token, connect as the machine and open the
  credentials sealed to it, and a job can read the environment of the jobs beside it
  (`docs/design/worker-windows.md` § What a job here can reach). The sealing there protects logs and
  crash reports and nothing more.

One implementation of the seal, in `forge_core`, used by both ends: two implementations of a
cipher that have to agree are two places to disagree.

## What a worker offers now

**A harness, not an account.** The `ready` probe keeps `claude --version` and the aliases and drops
the models request and `login`, both of which were questions about the machine's token. It adds
`"credential": "per_job"`, which is the worker saying it takes its credential from the assignment.

**The gate matches a job's harness against a worker's.** A worker serves a job when it reported
that harness and per-job credentials. **One that reported no harness takes no inference job**, and
that inverts the trap `worker-channel.md` § Open records: that a worker reporting no harness must
stay assignable, because filtering it out would idle the fleet on a network blip. That trap was
about the models request, which could fail; what remains of the probe cannot, so a current release
always reports a harness. A worker that reports none is running a release older than this, which
would ignore the assignment's credential and run the job on whatever is in its own environment — a
job the platform would then record against a credential it did not spend. Taking no work is the
honest answer, and the workers page says why.

A job's harness is `claude_code`, for both kinds that exist. The workflow grammar has no field for
it yet; when it does, the job's harness comes from there and nothing else in this note changes.

## The node's own key is gone

`ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` in the platform's environment are **not read**.
Not as a fallback and not as a seed.

- **Not a fallback**, because a credential nobody owns that funds any job whose project has none
  is the node-wide substitution `provisioning.md` § Whose account removed for machines, arriving
  again for inference: work runs, on money nobody chose to spend on it, and no surface says so.
- **Not a seed**, because a secret read from the environment on some boot and written into
  somebody's account is a thing that happened to a person without them doing it, and a seed that
  runs only while the table is empty is a rule nobody will remember the day it matters.

**On upgrade, a node that ran on the environment's key stops running jobs until a person adds a
credential.** Every ticket sticks with *no credential is assigned to this project* — visible, in
the queue, saying what to do — and comes back by itself once one is assigned (§ How a job picks).
That is a stop, and it is deliberately a loud one: the alternative was every existing node
continuing to spend a key whose owner the product cannot name.

What the operator does, once: open `/users/settings`, add the token as a credential, assign it to
the projects it should fund. The variables can then be removed; leaving them set does nothing.

Machines are the other half of the upgrade. A worker made before it holds the old key in its
environment and a release that does not take one from an assignment, so it takes no inference job
(§ What a worker offers now): a managed one idles out and its replacement boots the new image, and
a permanent one on the new layout updates itself (`worker-tier.md` § Updating a permanent machine),
and one still on the old layout needs `bin/worker-update` or a reinstall.

## Deliberately not here

- **Enforcing `daily_limit`.** `identity.md` § Credentials decided it is tracking.
- **Holding a machine through a wait.** A job waiting for a reset lets its machine go, and its
  session goes with the job rather than the machine (`claude-code-events.md` § Resume). Holding
  the machine would save a download at the price of an idle machine billing for up to a week.
- **A conversation resuming by itself after a limit with nothing free.** A person is in it, and they
  decide when it goes on; the pick moves it to a free credential when they do. With another credential
  free it is swapped in place (§ Swapping a credential in place); with none it stays on its own, and
  does not try again at its next message or hold its machine until the reset.
- **A pick weighted by anything but spend, priority and size.** Inside a priority tier, least spent
  today for its size (§ A credential's plan, ticket 116) is a spread in proportion to account size, and
  not a share of a window the provider reports. Priority still comes first: a plan never lifts a
  credential over a better priority. A pick by the provider's own room left (which would count use
  outside forge) is not built: it is missing for a credential that has not reported.
- **Detecting a plan.** A Claude token reports none, and a Codex login's own `plan` is not used.
- **Refusing to pool a subscription across people.** A subscription is individual-use, and
  assigning one to a project other people work in lets their jobs spend it. The owner does that
  on purpose now, where before it happened because a machine was shared; that is narrower, and it
  is still `identity.md`'s residual rather than something decided here.

## Sequencing

1. This note, and the notes it changes.
2. **Built.** `credentials`: the table, the seal, the check on save, revocation, and the section
   of `/users/settings` that lists, adds, checks and revokes them (`ui.md` § Account settings).
   Nothing funds a job from them yet.

   Two things it found on the way, both the same class as the credential itself. **A template
   could name somebody else's provider credential**: `Template.changeset/2` checked the
   credential's provider and not its owner, so an id off the wire made a template that created
   machines in another person's account. And **a typed token went back into the page**: the
   provider-credential form on `/templates` assigned every field of every `phx-change`, and
   `<.input>` renders a password field's value like any other, so the token sat in the
   LiveView's state and in the HTML. Both are closed, and `password`, `secret` and `token` are
   now all filtered from the request and event logs, where Phoenix filtered only the first.
3. **Built.** Machines have owners: `workers.user_id`, `project_worker`, the owner-only rule, a
   machine made from a template reaching the projects its template is assigned to, the gate
   matching a job's project, `/workers` showing the caller's own machines, and placement sticks
   that come back. `WorkersHaveOwners` backfills an existing node so that, with one operator,
   nothing visible changes: a machine made from a template is its owner's, any other is the only
   node admin's and serves every project they are in. With more than one node admin it will not
   guess, and `Forge.Release.own_worker/2` is the repair. Assigning a template, and leaving a
   project, are now in the event log and take effect on the leaver's templates and machines.
4. **Built.** The job holds the credential: `project_credential`, `jobs.credential_id`, the
   credential in the assignment sealed by `ForgeCore.Job.Credential`, the worker opening it at
   spawn (`ForgeWorker.Job.Credential`), the probe without an account, the gate on harness and
   `per_job`, model pickers reading the pool, and the node's key read by neither the platform nor
   a worker. The pick was *oldest first* until step 5. `mix forge.e2e.chat` asks for a credential
   in the project's pool and checks the conversation ran on one, which is the one place this is
   exercised against a real harness — and it cannot run in the gate.
5. **Built.** Spend and limits: the per-credential spend query over `Forge.Spend.day/1`'s day,
   `rate_limit_event` mapped to `harness.rate_limit` and stamped with the job's credential, the
   pick that passes over limited credentials and prefers the least spent today, a job that waits
   for its own credential's window rather than leaving it, and the readout on
   `/users/settings`. Everything limited leaves the job pending and the ticket active, which the
   scheduler already did for any answer that was not a stick; it is now asserted rather than
   inherited.

   What it found is the claim this note's § Rate limits records: `claude-code-events.md` called
   the mapping done while the driver dropped the message into `harness.unknown`, so nothing on
   the node had ever read a window. And one it closed before it opened: the event's payload is
   the worker's, so a stamp that kept a `credential_id` already present would have let one
   machine mark somebody else's credential limited.
6. This note's second revision: a job moves off a limited credential when another is free,
   § A limit reached mid-run, the run ledger in § Spend, windows per type, and § Showing the
   windows. It reverses step 5's *a job waits for its own credential*, on request, before the
   evidence § Deliberately not here named for it had arrived.
7. **Built.** Windows per type: `Forge.Credentials.windows/2`, the latest report per credential
   *and* `rateLimitType` for what blocks, `unifiedWindows` mapped by the driver and read for the
   figures of every window a report names (ticket 32: first only from the newest report, which
   dropped the week whenever it left it out), and a credential limited until the last of its
   blocking windows resets. This closes the hole step 5 left, where a five-hour
   `allowed` hid a weekly block.

   Two things the tests settled rather than the design. A report with no usable type is a window
   of its own, `unknown`, so that a blocking one still blocks. And the rows come back from the
   query ordered by type, not by age — a report typed `7` before one with none — so which of two
   such reports is newer is read from its sequence, never from where it arrived.
8. **Built.** The run ledger: `job_runs` and `Forge.Jobs.Runs`, opened where a job is marked
   running and closed wherever it stops — a result, a failure, a cancel, a lost machine, a
   restart, a resume that never started, an assignment that never arrived, a conversation's end —
   `CreateJobRuns`' one run per started job, and both spend figures read from it.

   What it found: **a reopened conversation forgot what it had spent.** A turn's figure is its
   process's running total and was *set* on the job row, which is right within one process; a
   reopening is a new process, and its first turn replaced everything before it. The job's cost
   is now the sum of its runs, and a turn sets its own run's.
9. **Built.** A limit reached mid-run: the runner's `rate_limit` in the result, the job back to
   pending with its session and `job.rate_limited`, its machine released and its git token
   revoked, the pick moving a job off a limited credential, and the idle sweep no longer held off
   by a job waiting for a reset.

   What building it settled that the design had not: `job.rate_limited` is itself a window report,
   because the pick otherwise depended on an unacked event to know the credential was limited;
   and the limit is asked before a failed resume, because a resume the limit refused is
   indistinguishable from one whose session was gone. How a real limit reads is still the
   third-party accounts' — `worker/test/support/fake_claude.sh`'s `rate_limited` scenario is built
   from them — and the first real exhaustion is what checks it.
10. **Built.** Showing the windows: a line per reported window on each `/users/settings` row, and
    the gauge in the top bar — `Forge.Credentials.gauge/2` for the figure, `ForgeWeb.Capacity`
    for whose credentials, mounted on every approved page and switched to the project's pool by
    the six pages about one, after each has allowed the viewer.

11. **Built** (ticket 100). Rules and rulesets: the three tables and `credentials.ruleset_id`, the
    ten kinds of condition, the pick by priority now (`Forge.Credentials.Pick`) with *off* as a third
    way not to be free and a job moving up a tier at a later start and never sideways, the two new
    waits, the owner-only context and its events, the Follows control and *now* line on `/users/settings`
    and the Credential rules page (`ui.md`).

    **Not verified here:** no rule has run against a real window's reset — a *resets within* or
    *window used* rule is tested against reports the suite writes, and what a real provider's window
    does around its reset, and what Claude Code reports of it, is the first real account's to show.

12. **Built** (ticket 105). Swapping a credential in place: `ForgeCore.RateLimit` as the one trigger
    rule, the worker's respawn for a workflow job and a conversation, `credential_wanted` and its reply
    on the channel (protocol 19, not a new minimum), `Forge.Jobs.Swap` and `job.credential_changed`
    with the request's `ref`, `run_id` on `job.rate_limited`, and the credential's name drawn to its
    owner on the chat and the job page (`ui.md`). **Not verified here:** § Swapping a credential in
    place, *Not verified here*.

13. **Built** (ticket 116). A credential's plan: `weight_plan` and the two Custom weights, one table in
    `Forge.Credentials.Plans`, `Credentials.set_plan/3` and `credential.plan_changed`; the weighted
    figure in `Credentials.gauge/2` and so everywhere a set's window is drawn; step 4 of the pick by
    spend over size (`Forge.Credentials.Pick`, the swap through it); `/usage` listing the viewer's
    credentials as cards, live on the `"credentials"` topic (`Forge.Events.notify_credentials/1`); the
    usage panel by resets and the digits opening it; *Plan* on the settings row and the add form
    (`ui.md`). **Not verified here:** what a real Ultra or Team account reports, and whether the
    numbers in the table match what the providers now sell.

## Codex kinds, holds and returns (ticket 43)

Built (ticket 43, phases 2–5 in part); `docs/design/codex.md` has the harness and what has not been
run against OpenAI.

**One mechanism, differences declared per kind.** Every job holds its credential the same way; a
kind declares `exclusive` (at most one live run holds it, across machines and projects) and
`returns` (a run hands back a changed copy), and how it is `checked` on save. Claude tokens and
keys: not exclusive, not returned, checked against the provider. A Codex `chatgpt_login`:
exclusive, returned, checked by shape only. A Codex `access_token`: neither, shape only. Making
Claude tokens one-at-a-time was declined: they do not rotate.

**How a job picks** gains *and not held*: the pick passes over rate-limited credentials and over
exclusive ones with a live run, and prefers the one that has **used** least today (weighted
tokens; § Spend below moves to them). When nothing is free and nothing is merely limited the job
stays pending with *Waiting for a Codex login: all in this project's pool are in use*, out of the
queue; a project with no Codex credential at all sticks as an empty pool does.

**Checked on save.** The rule that a credential is tried before it is kept does not hold for
Codex kinds, whose check is a shape check: nothing is sent to OpenAI, and a row says *not checked
with OpenAI: the first job is the check*. A refused Codex credential fails jobs like a dead
Claude token; nothing marks or skips it.

**Holding a login.** A hold is a live run (`job_runs.exclusive` and a partial unique index), so it
ends however the run ends — result, cancel, lost machine, platform restart, a chat losing its machine
or being ended. A conversation holds its login from process start to end, not only while answering.

**A login comes back.** `Credentials.renew/3`, inside the result's transaction before the run
closes, keeps a returned login only from the holder's worker, while live, for a `returns` kind,
and naming the same account as the stored one; otherwise the stored login is kept and
`credential.renewal_refused` records a fixed reason.

**Spend becomes usage.** `daily_limit_usd` is `daily_limit` in weighted tokens, tracked and never
enforced; `spent_today` is `used_today`; the run ledger's `cost_usd` is `usage`, `tokens` by kind
(and since ticket 120 `models`, which a credential's row groups by model class) and, for Claude, `claude_cost_usd`, shown only for an API key.

**What a worker offers** gains `harnesses`, each with its version, and protocol 11 is needed for
usage counting during the run, for every kind of job.
