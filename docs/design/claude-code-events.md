# Claude Code driver and event normalisation

Scope: how milestone 1 runs Claude Code as a job and turns its output into the platform's own
events. Claude Code is the first harness, not an assumption; everything harness-specific stays
in `ForgeWorker.Harness.ClaudeCode`. Sources: the headless, CLI reference, authentication and
sessions pages under code.claude.com/docs, read on 2026-09-11.

## Invocation

One OS process per job, opened as an Erlang Port in line mode, stdout consumed line by line,
stderr captured to `stderr.log` in the worker's own directory beside the job's
(`ForgeWorker.Job.Dir.stderr_path/1`). There are two shapes, and
`ForgeWorker.Harness.ClaudeCode.command/3` picks one by its `:mode` option.

**Prompt**, for a workflow job. The composed prompt is written to `prompt.md` in the job directory
and redirected into stdin, which is therefore at EOF from the start:

```
claude -p \
  --output-format stream-json --verbose \
  --max-turns <spec.budget.turns> \
  --permission-mode bypassPermissions \
  --model <configured> \
  --effort <configured>
```

**Streaming**, for a conversation (`conversations.md`). Stdin stays open: the composed prompt,
then every message, is written to it as a stream-json `user` line, and closing it is how the
conversation ends. A reopened conversation with nothing waiting to be answered holds the
composed prompt instead, and writes it with the first message as one line (`conversations.md`
§ Lifetime). A port cannot half-close, so the runner writes through a shell `read` loop that
exits on a sentinel line, which the harness sees as EOF (`ForgeWorker.Job.Runner`).

```
claude -p \
  --output-format stream-json --verbose \
  --input-format stream-json --replay-user-messages \
  --permission-mode bypassPermissions \
  --model <configured> \
  --effort <configured>
```

No `--max-turns`: a conversation ends when a person stops talking. There is no `--max-budget-usd` on either invocation: forge counts weighted tokens during the run
and stops it itself (`capacity.md` § Stopping a job already running), a conversation's ceiling
being what was left of the day when it was assigned (`conversations.md` § Spend). `--replay-user-messages` is what makes delivery observable
(`conversations.md` § Turns). A conversation is given `--resume <session_id> --fork-session` only
once it has been reopened with a session carried (§ Resume).

In both, `--model` is the model the platform resolved into the spec, else the machine's
`FORGE_CLAUDE_MODEL`, and is absent when neither names one. `--effort` is the same thing one dial
over — the spec's, else `FORGE_CLAUDE_EFFORT`, else no flag, leaving the harness its own default
(`workflow-grammar-v1.md` § Effort). **A variable that is present and empty names nothing**, and
is refused rather than passed on as `--model ''`: an empty flag fails the run, which is not what
"the machine's setting" can mean (`worker-tier.md` § How a machine learns what it is). A workflow job whose assignment
carries a session also gets `--resume <session_id>` (§ Resume), and its `<spec.budget.cost>` is the
budget it was assigned, which the platform may have lowered to whichever cap binds first
(`capacity.md` § Spend caps).

Working directory is the job's worktree, inside `nix develop .#<env>`, with `FORGE_JOB`
pointing at the job directory described in `job-prompt.md`. Permissions are
bypassed because the slice is the sandbox: the job has its own Unix user, worktree, branch and
credential, and nothing outside them. `--permission-prompt-tool` and the `permission_denials`
result field are therefore unused in v1; the driver declares `permission_prompting: false`.

Not used: `--bare` (it skips OAuth credentials, which the credential comparison needs),
`--no-session-persistence` (resume is an optimisation we want to keep available).

## Environment and credentials

The harness process gets a clean environment built from an allowlist of the worker's own
variables (PATH, locale, proxies, Nix settings), a private HOME inside the job directory,
`FORGE_JOB`, `FORGE_MEMORY_MAX` when the slice has a ceiling (`worker-tier.md` § The job slice),
and exactly one of `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`, and the project secrets the
run holds, by their own names (`secrets.md` § Delivery) — none of them a name this list or the
harness reads, which `ForgeCore.Secret` refuses on both ends. The worker also sets
`DISABLE_AUTOUPDATER=1` and `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1` on every process (the second is
explained under § Compaction and the size a run reports). Secrets
are written at spawn to a file only root can read, which the unit is handed with `LoadCredential=`
and the process loads itself (`worker-tier.md` § The job slice): never placed on a command line,
never in the unit's environment, which systemd shows every user on the machine, and resolved at
spawn time so they never sit in process state or crash reports. What the harness
prints of a project secret — in an event, the transcript, the session file — is masked by the
worker before it leaves the machine (`secrets.md` § Masking).

The harness runs on a worker, not beside the platform, in a worktree the worker made for the job
and pushes back over the git endpoint with a token scoped to one ref (`worker-tier.md` § Git). On
the worker image (`FORGE_SLICE=systemd`) it runs in a transient systemd unit as a Unix user made
for that job, which owns the worktree and the job directory while it runs and is deleted after
(`ForgeWorker.Slice.Systemd`, `worker-tier.md` § The job slice). Where systemd is not PID 1 — a
development machine, a container — `ForgeWorker.Slice.Direct` runs it as the worker's own user
with no unit and no ceiling. That is not a sandbox, and it is a machine for running your own
agents on. Documented precedence puts
`ANTHROPIC_API_KEY` above the OAuth token, so both are never set. **Which one is the job's
credential's `kind`**, not a project setting — this line said *per-project* from the day it was
written, and nothing ever made it one. A job picks a credential from its project's pool when it starts
(`docs/design/credentials.md` § How a job picks), the credential says whether it is an API key or
a subscription token, and the driver sets that variable and unsets the other. A project gets one
or the other, or both in turn, by what its members assign to it. The credential arrives with the
assignment, sealed, and is opened only when the process is spawned.

## Input messages

Each stdout line is JSON with a top-level `type`. The types the driver knows and what it does:

| `type` | `subtype` | Driver action |
|---|---|---|
| `system` | `init` | Record `session_id`, `model`, `tools`, `claude_code_version`. Emit `harness.started`. |
| `system` | `api_retry` | Emit `harness.retry` with `attempt`, `max_retries`, `error`. |
| `system` | `thinking_tokens` | **Dropped**: a running counter, 38% of every row recorded, drawn only behind the notice count and read by nothing else. The platform refuses one from a worker that still sends it. |
| `system` | other | Emit `harness.notice` with the subtype and the raw message. |
| `rate_limit_event` | | Emit `harness.rate_limit` with `status`, `resets_at`, `rate_limit_type`, `utilization`, `is_using_overage`, and `windows` when the release sends `unifiedWindows`. Undocumented; see below. |
| `assistant` | | For each content block: `text` -> `harness.text`, `tool_use` -> `harness.tool_use` (`id`, `name`, input). Any other block, `thinking` included, is dropped. |
| `user` | | For each `tool_result` block -> `harness.tool_result` (`tool_use_id`, `is_error`, byte size, first 4 KB). For each `text` block -> `harness.delivered` (`text`): the echo `--replay-user-messages` writes when the harness takes a message, so only a conversation produces one. |
| `control_response` | | Emit `harness.control` with the response's `request_id` and `subtype`: the acknowledgement of an interrupt a conversation asked for. |
| `stream_event` | | Ignored. Not requested (`--include-partial-messages` is off). |
| `result` | `success` | Emit a `usage` event that settles the run (below; none when the result lacks `model_usage_since_last_result`), then `harness.finished`. |
| `result` | `error_max_turns` | The same settling `usage` event, then `harness.finished`. Outcome `budget_exhausted`. |
| `result` | anything else | The same settling `usage` event, then `harness.finished`. Outcome `error`. |
| unknown | | Emit `harness.unknown` with its `type` and the raw message. Never crash. |
| unparseable line | | Emit `harness.malformed` with the raw line. Never crash. |

Messages carrying a non-null `parent_tool_use_id` belong to a harness-internal subagent. In v1
they are recorded with that id and otherwise treated the same; the platform's own subagents
are separate jobs and do not use this mechanism.

An event that stands for a whole message keeps it in `payload.raw`: `started`, `retry`, `notice`,
`control`, `rate_limit`, `finished` and `unknown`, and `malformed` keeps the raw line. The per-block events —
`text`, `tool_use`, `tool_result`, `delivered` — carry their block's fields and not the message;
the whole line is in the run's transcript regardless (below). The documentation does not list
all `result` subtypes nor every field (`duration_api_ms`, `modelUsage`, `model_usage_since_last_result` and the shape of
`permission_denials` are undocumented; forge reads `model_usage_since_last_result`, the one that says what a process used), which is why `finished` keeps the whole message rather
than only the fields named here.

## Emitted events

All are `job.harness.*` in the event log, with `job_id`, `ticket_id`, `actor = {job, id}`:

`started` (session_id, model, tools, version), `text` (text), `tool_use` (id, name, input),
`correction` (round, of, problems — the worker's own, § Correcting the outputs), `starting`
(waited_s, gave_up, stderr, memory — the worker's own, § A harness that never starts), `memory`
(what, ceiling, current, peak, oom_kills, new_kills, pressure — the worker's own, § Memory),
`tool_result` (tool_use_id, is_error, bytes, excerpt), `delivered` (text), `control`
(request_id, subtype), `retry` (attempt, max_retries, error), `notice` (subtype), `rate_limit`
(status, resets_at, rate_limit_type, utilization, is_using_overage, windows), `unknown` (type),
`malformed` (reason), `finished` (subtype, is_error, num_turns, duration_ms, total_cost_usd,
usage, result, session_id).

**What is kept of them, and for how long, is `storage.md` § Retention and archiving**: `text`, `delivered`,
`started`, `finished`, `rate_limit` and `memory` for good, every other type until the job's ticket is
archived, thirty days after it was done or cancelled.

`text`, `tool_use`, `tool_result` and `delivered` also carry `parent_tool_use_id`. A conversation
forwards `delivered` with the platform's `message_id` added, and does not forward the echo of its
opening prompt (`conversations.md` § The wire). The process's exit status is not on `finished`: it
arrives separately from the output (often before its last chunk, so the runner waits for both),
and is reported with the run's result as `exit_status` in its harness summary.

**The worker's own events are `job.harness.*` too**, and that is where the platform expects them:
`Forge.Jobs.record_harness_event/2` keeps that namespace and nothing else from a worker, because
the rest of the log is the platform's own record. `correction`, `starting` and `memory` are the
worker speaking about the harness it runs, not the harness speaking.

## Memory

The worker reads the job's cgroup while a run is live (`worker-tier.md` § What the slice reads
while a job runs) and says what it saw as `job.harness.memory`. Each event carries `what`, the
ceiling, the current use and the peak so far in bytes, the OOM kills so far, and the pressure
figure when there is one. `ForgeWorker.Job.Memory` decides, from each sample and what came
before it, which to say — pure, so the rules are tested without a cgroup:

- **`oom_kill` — a process in the job was killed for memory.** One event per increase of
  `memory.events`' `oom_kill`, with `new_kills` saying by how many. Each correction round runs
  in a cgroup of its own whose counters start at nought, so the run's count is the rounds'
  summed.
- **`ceiling` — the job reached its ceiling and is being reclaimed or throttled.** The first
  time `max` rises in a run and never again: it counts every time the kernel had to reclaim at
  the ceiling, which is thousands of times a minute for a build that fits only just.
- **`pressure` — the job is thrashing at its ceiling.** `full avg10` at or above the threshold on
  two samples in a row (twenty percent, `worker-tier.md` says why), once per episode: an episode
  ends at the first sample below it, and the next one needs two above again. This is the case a
  ceiling that binds without killing produces, and the case of 2026-09-29's first chat, whose
  harness could not so much as exec.

**A `starting` event carries the sample too**, as `memory`, so a harness that has not said it
started says whether memory is why — and its row in the timeline says it: *not started after
120s · stderr: Running as unit: forge-job-4eb6….service · memory 0.0 GiB of 2 B · full
pressure 100.0%* (`Forge.Events.summary/1`). The stderr there is its last line as it is, and
under `Slice.Systemd` that is usually `systemd-run`'s own `Running as unit:` — kept on purpose,
since before the harness has said anything it is the one line that says the unit exists: the
difference between a harness that is slow and a `systemd-run` that never got an answer. `Slice.Direct` has nothing to read, and there `memory` is
nil and no `memory` event is ever made.

**What a run ends with** is `memory: %{ceiling, peak, oom_kills}` in its harness summary
(`ForgeWorker.Job.Runner`'s `harness_summary/5`), and in a conversation's per-turn summary as
it stood when the turn ended. It comes from the unit's own last reading (`worker-tier.md` § The
job slice) when there is one: a harness killed for memory takes its cgroup with it, and the
sample before may be seconds older than the kill. The same reading is given to
`Memory.observe/2` once more at the end, so an OOM kill no sample saw is still an event before
the result.

**When the harness itself was killed for memory, the reason says so in words** — *the harness
was killed at its 2 GiB memory ceiling* — rather than *harness produced no result message* or an
exit status. That is a run with no result message, not stopped by the platform, whose unit's
last reading has its main process ending on `killed`/`KILL` and an OOM kill counted. The
ceiling is named when the slice had one.

## Rate limit events

`rate_limit_event` is not in the documentation but is emitted in practice, carrying a
`rate_limit_info` object: `status`, `resetsAt` (unix epoch), `rateLimitType`, `isUsingOverage`,
and — only once `surpassedThreshold` is crossed — `utilization`. Some also carry
`unifiedWindows` (the schema of 2.1.312 declares it), the figures of `five_hour` and `seven_day`
together, on some events and not others; the version that sent the ones recorded on a platform
was not noted. It is the provider's own report of a window, `five_hour` in every one recorded in
`capacity.md`. The platform stamps each one with the credential its job ran on, and the pick reads
it to pass over a limited credential (`credentials.md` § Rate limits are per credential); the
operator readout draws the windows from it (`capacity.md`).

This section said it was mapped before it was. Until `credentials.md` step 5 it fell through the
catch-all into `harness.unknown`, which is the behaviour the unknown clause exists for and the
reason nothing was lost — the samples in `capacity.md` were read back out of stored transcripts.

The full raw stdout of each run is written to `transcript-<run>.jsonl` beside the job directory,
in the worker's own (`worker-tier.md` § What a machine that never dies accumulates). A
workflow job's is uploaded to the store and recorded as a blob version with its content hash; a
conversation's is uploaded when it ends and recorded nowhere (`conversations.md` § Lifetime). It
is never rendered live; it exists for debugging after the fact.

## Accounting

`total_cost_usd` and `num_turns` from the `result` message are written to the job — **added to
what is already there**, with one correction to the cost: `total_cost_usd` is the *session's*
running total, and a run that resumes a session, forked or not, starts it from **what the restored
file carries: the `totalCostUSD` of its last `cost-state` record naming the session**, plus this
process's spend (measured on 2.1.330 and 2.1.332, `docs/measurements.md` § Session resume). Claude
Code writes that record when a process exits, and in a conversation only when its stdin closes, so
a file copied while its process runs carries nothing for that process.

The worker reads the baseline from the file it restores (`ForgeWorker.Job.Dir.session_cost/3`, in
`Session.restore/5`) and reports a run's own spend as `cost_usd`, the total less that baseline, and
the total as it came as `session_cost_usd`. **It does not read `session.cost_usd`**, the figure the
platform kept when the file was uploaded: that is the running total at that moment, which is not what
the harness carries for a conversation's per-turn upload (it overstated the baseline, and a total
below it was recorded as 0) or for a run a token stop killed (no total was kept, so the carried one
was recorded as its own). The platform still stores and sends it, for a worker older than this one
(`Forge.Jobs.session_blob/2`). A resumed run's ceiling is its own: the worker counts only that
process's calls, so the carry is never charged against it (`--max-budget-usd` is no longer passed).

A resume with no baseline to take off — the file holds no `cost-state` for the session, no file was
carried (none of the job's uploads succeeded), or it would not download — reports the raw total. If
the file will not download and the resume finds what the machine holds, that file may carry a
`cost-state` the worker has not read (it is the job user's, and is not read before the run), so the run's
cost is then over-recorded by it. A run that reports no total reports none. A total below the
baseline means the harness carried less than its file says; it is recorded as 0, with a line
saying so (`session.cost.below`).

### Usage, counted during the run

The figure that governs is **weighted tokens** (`capacity.md` § Usage in weighted tokens), from two
things, because the stream alone does not hold the whole of a call. Each `assistant` line carries
`message.usage`, and the driver emits a `usage` event keyed by `message.id`; the worker's meter
(`ForgeWorker.Job.Meter`) keeps a map of id to what has been counted, so a line that repeats a call
adds only its increase and a call is counted once. Lines with `parent_tool_use_id` (subagents) count
the same. **Those lines are written as each content block ends, before the API's `message_delta`
carries the call's output**, so every line of a call holds the `message_start` usage: the right
input and cache figures and an output of a few tokens (measured on 127 runs of eight tickets, 43 to 119:
recorded output a median of 7% of the result's, 1–3% on runs that wrote more than 50k). Nothing
later in the stream restates a call.

**Each `result` carries the rest**: `model_usage_since_last_result`, a map of model to
`inputTokens`, `cacheCreationInputTokens`, `cacheReadInputTokens` and `outputTokens`, for the calls
the process made since its previous result. Every model, subagent and internal call is in it, it
starts at zero in a resumed process, and a result queued behind another carries `{}`. The driver
emits it as a `usage` event with `settled` and no id, ahead of `finished` (a conversation reads its
total when `finished` is handled), and the meter sums them: a model's tokens are what the
settlements hold for it plus what was streamed under it since the last one, `settled[m] +
(streamed[m] − streamed_at_settle[m])`, and a run's tokens per kind are the sum over its models and
the calls that name none (`ForgeCore.Usage.by_model/1` reads the field; `Forge.Jobs.Restate` reads kept results by the
same rule). **Not read:** `modelUsage`, the session's total, which a resume carries over exactly as
it does `total_cost_usd` (`docs/measurements.md` § Session resume); and `usage`, which covers the main
thread only (in one run of ticket 101, five forked subagents: 15,627 output against 343,117). A run
with no result is what it streamed. The runner keeps the weighted sum and the result carries
`usage` and `tokens` (by kind). A resumed run's usage is its own by construction: only this
process's calls and results are summed. `total_cost_usd`, baseline-corrected as above, is kept as
`claude_cost_usd` and is information only, read by no cap and no pick.

**Per model** (ticket 120): the driver puts the line's `message.model` on each call's `usage` event
(nil where the line names none), and a result settles as a map of model name to tokens, the names it
keys. The meter keeps a call's model with the call and a model's tokens are what the results say it
used plus what was streamed under that name since the last one (`capacity.md` § Usage in weighted
tokens says why this is no longer the larger of the two). Neither the stream's name nor the result's
key is verified here to be the same string for a model (an alias, a `[1m]` suffix); the rule does
not depend on it. The result carries `models`, what each named model used, beside `tokens`.

So `jobs.turns` and `jobs.usage` are the job's running totals over every invocation it has had,
and a job the engine resumed after a rate limit has more than one.
This is why the two are not the same quantity as `spec.budget.turns`, which is one invocation's
ceiling, and why nothing draws them as a ratio (`capacity.md` § Four exhaustions, three
treatments). The documentation calls the cost a client-side estimate; it is stored as such and
reconciled against provider billing later if that ever matters. `--max-turns` is the
harness-side enforcement of turns, forge's token count of usage; the driver additionally enforces a time limit
(the workflow's `timeout`, `workflow-grammar-v1.md` § Timeout; two hours where it names none) and kills the process with SIGTERM, then SIGKILL
after a grace period. No `finished` event is emitted for that; the run's result records why it
was killed, and § Outcome mapping reads it as `cancelled` or `budget_exhausted`.

## Outcome mapping

Decided in this order, first match wins:

1. Process killed by the platform: `cancelled` (operator) or `budget_exhausted` (time limit; the worker reports it as `wall_clock`, the platform records `timeout`).
   A harness that had already produced its result before the signal is not relabelled.
1. A collected document holds an open blocking question (one whose key was not answered):
   the job becomes `waiting`, and nothing below applies until it resumes and ends again.
2. No `result` message before exit: `error`.
3. `result.subtype == error_max_turns`, a subtype starting `error_max_budget`, or exit
   status 2 with an error result (documented as the cost ceiling): `budget_exhausted`.
4. Any other non-success `result`, or `is_error`: `error`.
5. Success, but a declared artifact in `produces` is missing or has no parseable front
   matter: `error` — once § Correcting the outputs has had its rounds.
6. Front matter `outcome` is `did_not_converge`: `did_not_converge`. An agent may always
   report this, whatever the state declares.
7. Front matter `outcome` is a declared outcome of the state: `converged`, with
   `declared_outcome` set. Anything else: `error` — once § Correcting the outputs has had its
   rounds, which also covers an undeclared file in `out/` (rule 5's neighbour in
   `ForgeCore.Job.Outcome`).

### Naming the failure

The outcome says a job failed; the reason stored beside it is what says why, and it is what the
timeline and the queue have to work with. **The reason comes from the result message's `result`
field — the harness's own last words — in preference to its `subtype`.**

One thing is no longer only in the reason: a `budget_exhausted` job also carries **which ceiling
stopped it** — `:turns`, `:tokens` or `:timeout` (the worker's `:wall_clock`, renamed where the platform records it, `Forge.Jobs.Job.from_wire/1`) — structurally, on the job row
(`ForgeCore.Job.Outcome.exhausted/1`, `jobs.exhausted`, `capacity.md` § Four exhaustions, three
treatments). `exhausted/1` and § Outcome mapping's rules 1 and 3 read the same facts, so a run
one calls a budget stop is a run the other names a ceiling for; `ForgeCore.Job.OutcomeTest` holds
the two together. Everything else about a failure is still the reason's alone.

`subtype` is not a diagnosis and sometimes not even a fact. A machine with no usable credential
returns `subtype: "success"` with `is_error: true`, exit status 1, one turn and zero tokens, and
`result: "Not logged in · Please run /login"`. Reading the subtype alone produced the reason
*"harness result: success"* on a job that failed without reaching the model — the operator was
told the opposite of what happened, while the sentence naming the cause sat unused in the same
message. So: prefer the text, keep the subtype alongside it when the subtype is informative, and
never print `success` as the reason a job failed.

This also retires a guess recorded earlier in this note. Exit status 2 was described as the cost
ceiling "or an authentication failure before the first turn, which yields no result message and
is caught earlier". It does not: an authentication failure exits **1** and does produce a result
message, so it was never caught earlier. Rule 3 is unchanged — exit 2 with an error result is
still the cost ceiling — but nothing may assume an unauthenticated run is silent.

## Correcting the outputs

A run can end cleanly and still end in `error` because of what it wrote: a document that does not
parse, a declared output it never wrote, a file in `out/` nobody declared, or an outcome the state
does not accept. **Before the worker reports such a run, it resumes the same session and tells it
what is wrong** — up to twice — and reports only what the last round leaves behind.

The case that made it a rule: two refinements failed in production, one on a `question` block
whose unquoted text held `: `, one on `options: [5, 10, 20]`, which YAML types as integers. Each
agent had finished its work and said it was waiting for answers; each document was dropped with
its questions, the job ended in `error`, and the ticket stuck with no transition out. Either
mistake is a sentence away from fixed, and the session that made it is the one that knows what it
meant.

**Where.** In the worker's runner (`ForgeWorker.Job.Runner`), not on the platform. The validator
is `ForgeCore.Document.parse/2`, which the worker already runs when it collects `out/`, and the
session lives in the job's private `HOME` on this machine — a round trip through the platform
would ask a question the worker can answer, and would then need the machine to still be there.
The platform hears one result, as before, and still checks what arrives.

**When** (`ForgeCore.Job.Correction.needed/2`, pure): the run is `finished` with outcome `error`,
nothing killed it, the harness's result is `success` without `is_error`, and the reason is in the
outputs — `missing`, `undeclared`, `invalid`, or an outcome document whose `outcome` is absent or
not the state's. A run the harness stopped for its budget, one that failed to authenticate, one
that is `waiting` or parked, and one that failed for any other reason is reported as it is.

**How.** Another harness process in the same runner, the same slice and the same job directory,
with `out/` exactly as the last round left it: `--resume <session_id>` and, on stdin, the problems
one per line (`Correction.prompt/3`), written to `correction-<n>.md` beside `prompt.md` so both
stay readable. It ends like any run and is collected and decided again. Each round is announced as
`job.harness.correction` with the problems it was sent, so the timeline says it happened.

**What it may spend.** The job's budget, not a new one: a round gets the turns and cost the
earlier rounds left (`Correction.remaining/2`), and none starts on less than one turn or no money.
Every round resumes the session the one before it ended, so a round's total already holds the
rounds before it: the job's cost is the **latest** round's own figure, not a sum, and the remaining
budget is the job's budget less that figure. The wall clock is the runner's and covers every
round. A cancel reaches whichever process is
running, because it is the same runner — and one that lands after a round printed its result and
before it exited is still a cancel: a run asked to stop is never corrected, and is reported
killed. The spawn options a round is started from are kept behind a function, because they carry
the git token and the runner's state is what a crash report prints. Two rounds at most (`:max_corrections`); after the last,
the run is reported as it stands.

**What the platform is told.** One result: the last round's documents and outcome, with the
harness summary's `turns` and `duration_ms` summed over every round, its `cost_usd` the job's own
spend (the last round's, see *What it may spend*), and `corrections`
saying how many ran — the platform adds a result's figures to the job once, so a result carrying
only the last process's would lose the rest. One transcript holds every round, in order.

**What is not corrected.** A conversation: it has no outputs to accept, and a person reads every
turn. A proposal that does not parse: it never fails the job (`ticket-proposals.md` § Malformed
degrades, never drops). And whether the failure reached the operator at all: when every round
fails, `job.finished` carries each invalid document's errors as text (`invalid`), and the reason
names them in one line — the name alone was what the two production failures left.

### A swap's respawn (ticket 105)

A swap of credentials (`credentials.md` § Swapping a credential in place) starts the harness again
in the same job directory and session the way a correction does, and shares its code in the runner
(`respawn/…`). Two differences. **A process's messages are tagged by its generation** — a counter that
goes up on every spawn — **and not by the correction round**, which now counts only the rounds that
correct outputs, and is **counted across a swap**: at most `max_corrections` for the whole run. And a
swap hands the process the continuation prompt (`ForgeCore.Prompt.continuation/4`) and only what was
left of the run's budget (`Correction.remaining/2` over everything spent so far); the wall clock is the
run's own and keeps counting, the wait included.

## A harness that never starts

`system/init` is the harness saying it started. A process given its prompt that has not said so
is reported every two minutes as `job.harness.starting` — how long it has waited and the last
2 KiB of its stderr, which is where `nix develop` writes what it is building — and stopped after
thirty (`ForgeWorker.Job.Runner`, `:start_notice_ms` and `:start_timeout_ms`). The run then ends
like one with no result message, and its reason says it never started, with stderr's last line.
A conversation that ends this way is reported hibernated with that reason, so it can be reopened
on a machine that works.

The case: two new chats on one machine, which had just closed a third after an hour of Android
builds, sat for 38 minutes with the worktree fetched and not one `job.harness.*` event, until the
machine was destroyed by hand. The same chat started within a minute and a half on a fresh one.
Why the first machine stalled is **not known** — the machine is gone, its journal with it, and
nothing that could have said was sent anywhere. The candidates are the ones a used machine has and
a fresh one lacks (a disk near the Nix store's `min-free`, so a garbage collection under the
store's lock; a leftover of the earlier chat), and they are guesses. What is fixed is that the
next one says what it is waiting on while it waits.

**2026-09-29 added a candidate with the same shape**, and it is only that: a machine whose PID 1
had stopped answering, so that every `systemd-run` on it waited on the bus and a chat placed there
never started (`worker-tier.md` § A machine whose systemd stops answering). In that case the second
chat's `starting` events carried `Failed to start transient service unit: Connection timed out`;
the 38-minute case sent no events at all, so nothing says whether it was the same thing. The wedge
itself has since been reproduced on the worker image: a run that meets it now ends after 25
seconds, when `systemd-run` gives up on the bus (`worker-tier.md` § How a machine finds out).

**A harness that exits before it starts ends at once.** It did not: in streaming mode the wrapper
was `<relay> | exec env -i … <harness>`, and when the harness side exited — `systemd-run` giving up
on the bus, say — the shell went on waiting for the relay, which was blocked in `read` on the
port's stdin for a line that was never coming. The port never reported an exit, and the run was
stopped by the thirty-minute limit above instead. Now the harness side, once its process has
exited, signals the port's process group with `USR1`: the relay, which has the default action,
goes; the wrapper shell ignores it and carries on; and the shell exits with the harness's status.
Not `PIPE`, which would have read better: the BEAM ignores it, an ignored signal stays ignored
across `exec`, and a shell may not trap one it started ignoring — which is also why the relay
never died writing into the pipe the harness had left.

**And the relay is ready before it is signalled.** The first version had the wrapper trap `USR1`
and relied on the relay, a forked subshell, dropping that trap: between the fork and the moment
the subshell resets its traps the signal is caught and lost, and a harness that exits that fast
leaves the relay in `read` for the thirty minutes this was meant to end. Review found it; it hung
2 runs in 3,000 under dash and 3 under bash with a harness that exits at once. So the wrapper
ignores `USR1`, the relay restores the default and then writes one empty line, and the harness
side reads that line before it starts the harness — so it cannot signal a relay that is not
listening yet. The line never reaches the harness; the harness side restores the default too, so
the harness runs with `USR1` as it always had. 0 hangs in 3,000 runs under each shell.
Everything the wrapper's comments defend still holds — the prompt goes down the pipe, the close
sentinel still gives a clean EOF, it is POSIX `sh` with no `awk`, and the wrapper is still the
leader of the process group `Exec.signal/2` signals. What goes with the relay is anything else
still in that group, which on the image is nothing — the job's own processes are in its unit —
and on a development machine is what the harness left behind it, which a unit would have ended.

Such a run's reason is stderr's last line, as a stopped one's is: *the harness exited with status
1 before it started; stderr: error: flake 'git+file:///w' does not provide attribute
'devShells.x86_64-linux.default'*. Not a bus error, whose run nobody reports: it is the machine's
failure, and the job goes back to the queue (`worker-tier.md` § How a machine finds out).
`systemd-run`'s own lines are taken out first (`worker-tier.md` § The job slice, *Not `--quiet`*),
so the last line is the one that names something. A run that produced a result message without
starting — a resume the harness refused — keeps the harness's own words.

The watch starts when the prompt is delivered, not when the process is spawned: a reopened
conversation holding its prompt until someone writes (§ Invocation) is silent because it has been
given nothing. Each correction round (§ Correcting the outputs) is timed from its own start. A
harness that said it started and then works for hours is the wall clock's business, not this.

Two more gaps from the same case are closed in `ForgeWorker.Link`. A conversation process that
crashed was never reported — nothing monitored it — so the platform went on believing it ran; the
link now monitors each one and reports a crash as `failed`. And a message for a chat that is not
running on the machine was a line in the journal only; it is a `chat.missing` line in the machine's
log, which reaches the platform's worker log.

## Resume

`system/init` supplies `session_id`, stored as `job.harness_session_id`. When the job is assigned
again — resumed after a blocking question is answered, say — the assignment carries it as
`resume_session` and the driver adds `--resume <session_id>`. The prompt is then a continuation
naming the answers, the branch and the commit the worktree is at, and the pinned manifest — not
the whole prompt a fresh run gets — and the runner chooses it from the same `resume_session` the
flag comes from (`job-prompt.md` § The continuation prompt). Resume is never required for
correctness, and no outcome depends on it: what it saves is context, which is this system's
expensive resource.

**A job a person extended resumes its own session, not a fork** (`workflow-grammar-v1.md`
§ Extending a job). It is the same job, so the assignment carries `resume_session` and the session
file as it does after a question, and the continuation opens by saying a person gave the job more
room (`job-prompt.md` § The continuation prompt). A session that cannot be restored **ends the job
`error`** (ticket 119; it ran cold on the full prompt before): the person chose to carry the session
on, and an agent told it is carrying on that is not would act on what it does not have. The
assignment carries `session_required` and the worker refuses to start without the session, reporting
`start_failed: {step: "session", reason}` in its result. `job_runs.resumed` stays recorded, and is
false of a job's first run (`workflow-grammar-v1.md` § How a return starts).

**What `--resume` needs is a file, and the file is carried.** Claude Code keeps a session as
`$HOME/.claude/projects/<the working directory, each character not a letter or digit a dash>/<session_id>.jsonl`,
and `HOME` is `$FORGE_JOB/home` — on the machine that ran the job and on no other. So after every
run the worker reads that file the way it reads `out/` (one open, the handle's owner checked, a
size cap; `ForgeWorker.Job.Dir.stage_session/4`) and uploads it under the job's own key, and the
platform records it as `jobs.session_blob`, beside the Claude Code version that wrote it
(`system/init`'s `claude_code_version`) and the session's running cost when it did, which a worker
older than this one took off the next run's total (§ Accounting says where this one reads it). A resume's assignment carries a `get` token for it, and
the worker puts it back before the harness starts — on whatever machine that is. The transcript
that is already uploaded is the harness's stdout and is not this file; it cannot stand in for it
(below).

**It is checked before it is used, because a wrong file does not fail.** The worker restores the
file only when it holds this session's own chained records — every line JSON, and a `user` or
`assistant` record naming the session and carrying `parentUuid` — and, **for a harness that does not
say it reads another release's file, when the machine's version is the one that wrote it.** Claude
Code says it does (`resume_across_versions`): a session written by 2.1.330 was resumed by 2.1.332
and the reverse, with every earlier message in the request, so an update between two runs of a job
no longer sends it cold, and a session recorded with no version is restored too. **That was measured
on two releases and a fake API, which a future release can still overturn**: one that refuses an
older file would fail or forget like any harness error, and nothing detects it
(`docs/measurements.md` § Session resume, what was not verified). Codex keeps the exact match
(`codex.md` § The version check). Anything else is a cold start **for a run that is not carrying a
start**: the worker drops the session, runs the full composed prompt, and logs `session.unrestored`.
A run that was told to carry one (`session_required`, § Compaction and the size a run reports) is
refused instead and ends `error` with `start_failed`, because starting it cold would be the choice
nobody made (`workflow-grammar-v1.md` § How a return starts). A file that fails to
download, or that no run uploaded, leaves the resume to whatever the machine holds, which is the
case this section used to be about: found on the machine that ran it, and not on any other.

**Measured, 2026-09-29, Claude Code 2.1.284** (`docs/measurements.md` § Session resume):

| Case | What happened |
|---|---|
| The session's own `HOME` and working directory | Resumed; remembered. |
| An empty `HOME` — another machine, nothing carried | Exit 1, one `result` of subtype `error_during_execution`, no `system/init`, no cost; stderr `No conversation found with session ID`. |
| An empty `HOME` with the session file restored | Resumed; remembered. |
| The same, run from another working directory | Resumed; remembered, and the turn was appended to the restored file. |
| An empty `HOME` with the stdout transcript placed as the session file | **Started — `system/init` and all — and remembered nothing**, with only a stderr warning that no record carried `parentUuid`. |

The second row settles what this section used to call unmeasured: a session that is not there
ends before `system/init`, which is what `Forge.Jobs.resume_refused?/2` reads, and the re-queue
with no session is sound. The fourth retires a caveat this section carried from the CLI's
documentation — that session lookup is per project directory — for this version at least. The
last is why the file is checked: a restored file that is not the session's own is not refused, it
is silently a fresh session handed a continuation prompt it has no memory to continue.

**A new attempt that came back resumes its predecessor as a fork.** When a transition sends the
ticket back into a state it has run before — `reviewing` returning work to `implementing`, a
tester sending a build back, a state's own `budget_exhausted` self-loop sending it back to itself
— and that state's previous attempt ended either with an outcome its agent declared (`converged`)
or by running out of budget (`budget_exhausted`), the new job records the previous one as
`jobs.resume_from_id`. Its first run restores the previous attempt's session and adds
`--fork-session`, so it begins with its predecessor's conversation under a session id of its own,
and the old one's file is untouched. Its continuation says it is a new attempt that came back, and
why; `out/` is empty and every output is written again. **That is `auto`'s rule**, which holds where
the workflow says nothing or says `auto` (ticket 119, `workflow-grammar-v1.md` § How a return
starts): an attempt after one that ended `error`, `did_not_converge` or `cancelled` is started fresh,
so as not to carry on from whatever went wrong, and a person's *Run again* opens on *Fresh*, a
request to redo that a person reaches for after a failure. `resume`, `compact` and a by-size value
(`on_return`, a transition's `start`) carry the session after **any** ending, `fresh` never does, and
a person's act may name its own — *Carry on* or *Compact* on Run again included. No state forks another's session: a reviewer does
not share the implementer's memory. Nor does the engine fork one that was given other
instructions — another prompt, after a re-pin moved it, or another preamble, after the platform's
changed: the fork would remember the old ones and be told they were its own. **A person may**: the
form says the instructions changed and the attempt is told the ones it is given now are the ones that
hold.

**A budget stop is the one failure worth carrying on from**, and it is here because of what it is
not: the three that start fresh each say something about the *work* — the agent could not reach an
outcome, the run broke, a person stopped it — and a fork of one carries whatever went wrong into
the attempt meant to escape it. A budget stop says nothing about the work at all. The
instructions never changed and the agent never concluded anything; it simply ran out of room to
act on them, which is exactly the rule the fork depends on — that it is told its session's
instructions are its own. Carrying the context is also the whole point: a cold second attempt
re-reads the code and re-derives the findings the first one already paid for, which is the
expense that pays for a state's budget twice. The risk this leaves open is the one the other
three are kept out for: an attempt that spends its budget the same way twice makes no progress
but costs a second budget. No workflow declares an edge on `budget_exhausted` any more, so nothing
bounds that but a person, who is the one who sends the ticket back.

**So the continuation says so.** A self-loop sends the state from itself to itself, which is not
the ticket going on and coming back, and the fork's opening paragraph said it was. An attempt
whose way in was its own state on `budget_exhausted` is told instead that the last attempt ran out
before it reached an outcome, that the budget below is a fresh one a workflow allows only so many
of, and to reach a declared outcome inside it rather than read again what it remembers reading.
The same outcome out of *another* state is an ordinary way back and reads as one. The outputs
paragraph is unchanged either way: a run that wrote a document before the harness stopped it had
that document kept as a version like any other, and this attempt's `out/` is still empty.

A forked resume that is refused is the same re-queue as any other: `resume_refused?/2` asks whether
the run was a resume, and the re-queue clears the fork with the session, so it is tried once.

**What it costs** is the previous context read again on the first turn, uncached — by then the
prompt cache has long expired — so a lap starts at the size of the last one's context, bounded by
Claude Code's own compaction. Whether that is cheaper than a cold start reading the code again is
open, and answerable from the costs the platform already records per job.

**A conversation resumes too**, once it has been reopened (`conversations.md` § Lifetime). Nothing
re-queues it, so a resume the harness refuses is handled where it ends: the platform forgets the
session (`Forge.Conversations.ended/4`), and the next reopen starts cold, with the replay.

## Compaction and the size a run reports (ticket 119)

**Compaction.** An attempt whose start is `compact` runs in two processes in one job directory and
slice. The first resumes the previous attempt's session as a fork (`--resume <id> --fork-session`; an
extension's compaction resumes the job's own session and forks nothing) and is given `/compact` as
its whole prompt, in a prompt file; it ends before the second begins. The
second resumes **the session the compaction left** (`--resume <compacted id>`, no fork) with the
attempt's own prompt, composed after the compaction so the budget it prints has the compaction's
tokens already taken off. Measured on Claude Code 2.1.348 against a fake API
(`docs/measurements.md` § Compaction and account switch): `/compact` is accepted in prompt mode;
the stream carries `system/status` (`compacting`), `system/init` with the new session id,
`system/compact_boundary` (`compact_metadata.trigger`, `pre_tokens`, `post_tokens`), synthetic `user`
lines that are the summary and the command's own output (`isSynthetic`, `isReplay` — the driver
emits neither as `delivered`), and a `result` with `local_command: "compact"` whose `usage` is zero
and whose real spend is in `model_usage_since_last_result`. The driver settles that spend as it
does every result's (§ Usage, counted during the run), so a compaction's tokens are the attempt's own,
and one that spends the whole budget ends the run `budget_exhausted` and starts nothing. The
boundary is the event `job.harness.compacted` (`trigger`, `pre_tokens`, `post_tokens`), which is part
of the job's stream and is swept with it when its ticket is archived (`storage.md` § Retention and
archiving); what stays is the result's `compaction: {before, after}`, recorded on the run.

**A compaction that fails** (a non-zero exit, `error_during_execution`, no boundary, a result with
`is_error`) ends the run `error` with `start_failed: {step: "compaction", reason}`; nothing starts
after it.

**The size a run reports.** `context_tokens` in the result's `harness` is the context the run's
last main-thread model call held: its `input_tokens` plus `cache_read_input_tokens` plus
`cache_creation_input_tokens`. Subagent calls (`parent_tool_use_id` set) and a compaction's own are
not it. It is recorded on the run (`job_runs.context_tokens`) when it is a non-negative integer, and
a run that made no call reports none. A compaction's `before` and `after` are
`job_runs.compacted_before` and `compacted_after`.

**An account that stops a run.** Every Claude Code process is started with
`CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1` so that an account switch, which would put a dialog where
the harness waits for input no job can give, cannot stall one (the `CLAUDE_` prefix is already
reserved for a job's environment: `ForgeCore.Secret`). **What an account's own stop looks like is
not reproduced here** (`docs/measurements.md` § Compaction and account switch).

## Declared capabilities

The driver module exports `capabilities/0` returning
`%{resume: true, permission_prompting: false, budget_turns: true, budget_usd: true,
streaming_input: true, compact: :process}`, so a second harness is a module with a different map.
**Five keys are read.** `resume`, `resume_across_versions` and `session_layout` say how a session
is restored (`ForgeWorker.Job.Session`). The worker's runner refuses a streaming run on a driver
without `streaming_input` rather than starting one that ignores every message, and reads `compact` for an
attempt that begins by compacting: `:process` (this driver) runs the compaction as a process of its
own (§ Compaction and the size a run reports), `:thread` (Codex's) does it inside its conversation,
and a driver that says nothing cannot, so the run ends `start_failed` rather than running without
it. The map is also forwarded to the platform in the harness offer on `ready` and stored with the
worker's `harness`, where nothing reads it; the other four keys are declarations nothing checks yet.
