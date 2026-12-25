# Core data model

Scope: what the platform persists — milestone 1's tables, and what conversations, the worker
tier, identity, provisioning and inference credentials added to them. Users, roles and workers were present from the
start so that team use and the worker tier would be additions, not rewrites; the one that did not
survive is `users.role`, which project membership replaced (see **user**). All ids are UUIDs.
Times are UTC.

## Entities

**project** — `name`, `repo_path` (bare repository on the orchestrator; the API only ever
sets `<repos_dir>/<name>.git`, an arbitrary path needs the command line), `default_branch`,
`seed_id` (the seed a worker fetches for this project, set by `mix forge.seed.publish`; null means
none was ever published and the job clones cold — `design/storage.md`), `model` and `effort` (the
project's defaults when a state names neither; null means the machine's).
A mirror is deliberately **not** a column: it lives in the repository's own `git config` under
`forge.mirror.<name>.url`, because the `post-receive` hook is what pushes it and a hook can read
only git config. See `design/git-hosting.md`.

**ticket** — `project_id`, `number` (per project, human-facing, allocated under a lock on
the project row), `title`, `body`, `base_commit`, `branch` (`ticket/<number>`), `workflow`
(parsed definition, JSON), `workflow_commit`, `state` (a state name from the pinned
workflow), `status` (`active | stuck | done | cancelled`), `usage` (denormalised sum
over jobs), `pending_transition` (set while a transition waits for approval). **The hold**:
`held_at` (null is not on hold), `held_transition` (`{job_id, state, outcome, from, to}`, an engine
transition waiting for release) and `held_entry` (`{state, entered, came_back}`, a job, command or
conversation waiting to be made) — a flag and not a status (`design/workflow-grammar-v1.md`
§ Holding a ticket). **The order**: `milestone_id` (null: in none; no cascade) and `position`
within `(project_id, milestone_id)`, meaningful for open tickets; existing tickets were given their
number. **The priority** (ticket 127): `priority`, smallint, not null, default 2 — `high` 1, `normal`
2, `low` 3 — so ordering by `(priority, position)` is the priority order; every earlier ticket is normal.

**ticket_dependency** (ticket 127) — `ticket_id` and `depends_on_id` (both cascade), unique on the
pair, indexed on `depends_on_id`, and a check that the two differ. The row says who depends on whom and not who made it so: the
`ticket.dependency_added` and `…_removed` events do — one each for what a ticket was admitted waiting
on too, after its `ticket.admitted`, which also says a priority that is not normal. A dependency blocks while its ticket is open and
is satisfied once done (`design/workflow-grammar-v1.md` § Dependencies of a ticket's first start).

**queued_proposal** (ticket 127) — one row per proposal whose *current wait* began after the
release: `artifact_id` (primary key), `project_id` (indexed) and `since`. A proposal is a queue item
when it is open and has a row (`design/ticket-proposals.md` § Where it surfaces).

**schedule** — one row per schedule of a workflow file that anyone has switched on
(`design/schedules.md`): `project_id` (cascade), `ticket_type` (null for the single file), `name`
(unique among the project's *of one type*, the null type counting as one type), `enabled_by_id` and `enabled_at` (null
is off — checked together with `fires_after`), `cron` (the line last read), `fires_after` (only
times after it are due, moved by every firing), `last_ticket_id` (nilified), `problem`,
`problem_kind` (`failed | switched_off`) and `problem_at`, and `alerted_at` (set is an open queue
item; a check says it needs a problem). The cron line, title and body are in the repository and
never here.

**milestone** — `project_id`, `name` (at most 80 characters, unique among the project's, closed
ones included), `description` (at most 2,000), `position` in the project's order, `current` (at
most one per project: a partial unique index, and a check that a current one is not closed) and
`closed_at`. Never deleted (`design/ui.md` § The backlog page, § A milestone's page).

**job** — one execution of one job state, one command invocation, or one conversation. `kind`
(`workflow | command | chat`), `project_id`, `ticket_id`, `state`, `attempt` (per ticket and state
for a workflow job, per ticket for a command), `parent_job_id` (the job that invoked a command;
null otherwise),
`spec` (immutable, JSON: prompt text and path, inputs with name, version and content inlined, `env`,
`commit`, budgets (`budget.timeout_ms` among them: how long one run may take, resolved from the
state, the workflow's `defaults` and the engine's two hours when the job is made; absent from a spec
stored before it existed, which runs on the default), permitted children, which is empty in v1; `answers.md` and the answered keys are
added at run time, not stored; a command's is its script, argv, commit, env and timeout),
`status` (`pending | running | waiting | parked | hibernated | finished` — `parked` is a job waiting
on commands it invoked, holding no slice: `design/commands.md` § Always park. **`finished` is final
but for one move**, `finished → pending`, made by a person's extension of a workflow job that ended
`budget_exhausted` and by nothing else (a conversation that went idle is reopened by a message, which
is `docs/design/conversations.md`'s rule): `outcome`, `declared_outcome`, `exhausted`, `finished_at`
and `worker_id` are cleared, and `turns`, `usage` and the session are kept; `design/capacity.md`
§ Four exhaustions, three treatments), `exit_status` (a
command's, null for every other kind and for a command that ended without one),
`outcome` (`converged | did_not_converge | budget_exhausted | error | cancelled`, null until
finished), `declared_outcome` (the workflow outcome the agent selected, null unless converged),
`exhausted` (`turns | tokens | timeout` — which ceiling stopped a `budget_exhausted` job, null
for every other and for one whose worker was too old to say; `design/capacity.md` § Four
exhaustions, three treatments), `turns`, `usage` (what the job has used and what
its runs have cost between them — a conversation's read from them with `Runs.total/1`, a workflow
job's added up as each run reports; see **job_run** — and both running totals over every
invocation the job has had, so neither is commensurate with `spec.budget`, which is one
invocation's ceiling),
`harness_session_id` (opaque, nullable, an optimisation only), `session_blob` (the latest session
file the worker uploaded — its store key, the Claude Code version that wrote it and the session's
running total when it did, which the resumed run's cost is reported less — which a resume
on another machine puts back; `design/claude-code-events.md` § Resume), `resume_from_id` (the
previous attempt of the state whose session a new attempt forks, set when the ticket came back to
a state that attempt finished in, and cleared when a resume is refused; since ticket 119 it is
the attempt a carried `start` carries on from), `start` (`fresh`, `resume` or `compact`: how the
attempt began), `start_by` (`first`, `transition`, `state`, `defaults`, `auto`, `person` or `engine`),
`start_reason` (`below`, `at_or_above`, `no_size`, `ended`, `nothing_to_carry`,
`instructions_changed`), `start_size` (the previous attempt's context, tokens) and, for a person's
choice, `start_user_id`, `start_token_id`, `start_via_token_id` (`workflow-grammar-v1.md` § How a
return starts; `job_runs` gains `context_tokens`, `compacted_before` and `compacted_after`, and
`job_extensions` its own `start`, `start_by`, `start_reason` and `start_size`), `restart_id` (the
`ticket_restarts` row of a person's *Run again* that made this job, or that released it from hold;
null for every job a transition made), `worker_id` (nullable),
`credential_id` (the inference credential its current or last run spent, nullable until it first
starts), `model` and `effort` (a conversation's, chosen when it was opened; a workflow job's are
its state's and are not on the row), `memory_max` and `cores` (what the scheduler gates on,
resolved once at creation and never rewritten — `design/provisioning.md` § What a job asks for), `secret_names` (the project
secrets it asks for: its state's or command's `secrets`, or what was picked for a conversation —
names only, resolved to values at each assignment; `design/secrets.md` § Delivery), `started_at`,
`finished_at`.
Its timestamps are sub-second: jobs are read back in creation order and that order is the ticket's
timeline, so two jobs created within one second must still be ordered.

A chat is a job with a project, no spec and — unless it is a chat step — no state, and a ticket only when it is a ticket
chat — `design/conversations.md` § Shape. `ticket_id`, `state` and `spec` are therefore nullable,
and the CHECK constraint `jobs_kind_shape` is what says which shape a row must have: a workflow
row and a command row carry all three, a chat row has no spec and has a state only when it is a
chat step (`conversations.md` § A conversation that is a step), which needs a ticket. The `(ticket_id, state, attempt)`
unique index is partial, over workflow rows, because Postgres treats NULLs as distinct and would
otherwise constrain nothing.

**artifact** — `ticket_id` or `job_id` (exactly one, by the CHECK `artifacts_one_scope`: a
project conversation's documents and every conversation's proposals belong to the conversation,
and a ticket conversation's documents to its ticket — `design/conversations.md` § Commits), `name` (as in the workflow, e.g.
`plan.md`), `kind` (`document | blob | presentation`). Unique per scope and name, by two partial
unique indexes — one over rows with a ticket, one over rows with a job. Holds no content. The
`changeset` is a blob artifact whose versions record the branch head (`git:<sha>`) when a
job that produces it finishes, so approval attaches to an exact commit.

**artifact_version** — `artifact_id`, `version` (1, 2, 3 per artifact), `author`
(`{job, id}`, `{user, id}` — with `via: {id, name}` when it came through a person's token — or `{api, id, name}`, a project's token, its name carried so a revoked one reads the same), `content` (documents: the text), `blob_uri` (blobs),
`content_hash`, `meta` (parsed front matter, JSON), `inserted_at`. Never updated or deleted.

**question** — `artifact_version_id`, `key` (stable within the document), `anchor` (the
passage it concerns), `text`, `options` (`jsonb`: a list of `{label, detail, recommended}`, at
most one recommended), `blocking` (bool), `assumption` (non-blocking only: what the job proceeded
with). Extracted from a document version at write time. There is no `default` column: the
recommendation is a flag on its option.

**answer** — `question_id`, `user_id` or `token_id` (exactly one, by a check constraint), `choice` (one of the question's labels, or nil), `text`
(free-form: the whole answer without a choice, a note beside one),
`artifact_version_id` of the `answers` document version that records it. Answers are
themselves versioned, attributed artifacts; this row is the queryable index.

**approval** — `artifact_version_id`, `user_id` or `token_id` (exactly one), `decision` (`approved | rejected`),
`comment`, `transition` (`{from, to}`), `inserted_at`. Approval attaches to a version. A
newer version has no approval until it gets one.

**proposal_decision** — `artifact_version_id` (unique), `user_id` or `token_id` (exactly one), `ticket_id` (set exactly
when accepted), `decision` (`accepted | declined`), `comment`. A person's decision on one ticket
proposal. Deliberately **not** an `approval`: `approvals.transition` is required because an
approval authorises an edge in the statechart and the engine reads it against a ticket's
`pending_transition`, and a proposal has no edge — what it authorises is admission. See
`design/ticket-proposals.md` § Deciding.

**event** — `seq` (bigserial), `project_id`, `ticket_id`, `job_id` (all nullable; `project_id`
is denormalised so "the events I may read" is one indexed query, and null means node-wide, which
only a node admin reads — `design/identity.md` § Read scoping is the half that leaks), `actor`
(`system`, `{user, id}`, `{job, id}` or `{api, id, name}`), `type` (dotted, e.g. `ticket.admitted`,
`job.started`, `job.harness.tool_use`, `question.answered`, `transition.taken`),
`payload` (JSON), `inserted_at`. Append only, but for the harness's swept stream
(§ Invariants below, `storage.md` § Retention and archiving).

**user** — from the Phoenix auth generator: `email`, `hashed_password` (null for an account
that only logs in through an identity provider), plus `node_admin` (account governance only:
approve, suspend, promote; it reaches no project), `approved_at` and `suspended_at` (an account
acts only when approved and not suspended). The `role` column this entry once had
(`operator | approver | promoter | spender`) was dropped by `20260916100000`: what a user may
reach is per project, in **project_member**. See `design/identity.md` § Approval.

**identity** — `user_id`, `issuer`, `subject` (unique together), `email` (as claimed at the last
login, for display, never looked up by), `last_login_at`. An account at an external issuer; a
user has zero or more. `design/identity.md` § Identity is `(issuer, subject)`, never email.

**project_member** — `project_id`, `user_id` (unique together), `role` (`admin | member`).
`admin` is settings, deletion and membership; `member` is everything else. `Forge.Access` expands
the role into capabilities, and all but two readers go through it — `Projects`' last-admin rule
compares `:admin` by name (`design/identity.md` § The capability seam). `design/identity.md`
§ Projects and members.

**push_subscription** — `user_id`, `endpoint` (unique), `p256dh`, `auth`, `last_sent_at`. One
browser's Web Push subscription.

**worker** — `provider`, `provider_id`, `status` (`creating | ready | busy | idle | destroyed`),
`token_hash`, `memory_budget`, `cores`, `accepts` (the job kinds it takes), `managed` (whether the
platform made it and may destroy it — `design/worker-tier.md` § Managed and unmanaged), `harness`
and `reported` (what the machine said about its harness and about itself at `ready`, verbatim;
recorded, not scheduled on), `last_error` (what the driver said about a create that never became a
machine), `idle_since`, `last_seen_at`, `template_id` and `provider_credential_id` (provenance: the
recipe and the account it was made from, both null for a permanent machine, minted by
`Forge.Workers.mint/2`), `user_id` (its owner: the template's for a machine the platform made; for
a permanent one, whoever minted it from `/workers`, whoever the host named with `mix
forge.worker.new --owner` or `Forge.Release.new_worker/2`, or whoever adopted it).

**provider_credential** — `user_id`, `name` (unique per user), `provider`, `secret`. An account
at a machine provider (e.g. Hetzner) that a user owns; `secret` is a driver-shaped map encrypted
by `Forge.Provisioning.Vault` and never rendered. Not a harness credential.
`design/provisioning.md` § Whose account.

**worker_template** — `user_id`, `provider_credential_id` (null for a provider that needs no
account), `name` (unique per user), `provider`, `size` and `image` (opaque above the driver),
`memory`, `cores`, `accepts`, `max_workers`, `idle_ms`, `failures` (consecutive machines it
failed to make; disabled is derived from it, not stored) and `last_error`. A recipe: its values
are copied onto a worker at creation and never read back through. `design/provisioning.md` § Two
tables, and the second is only a recipe.

**project_template** — `project_id`, `template_id` (unique together). A template a project may
have machines made from, assigned by the template's owner.

**project_worker** — `project_id`, `worker_id` (unique together). A permanent machine a project
may run its jobs on, assigned by the machine's owner; one the platform made reaches projects
through its template instead. `design/identity.md` § Workers.

**credential** — `user_id`, `name`, `harness`, `kind` (the harness's kinds of secret — for Claude
Code `oauth` or `api_key`), `secret` (encrypted, never selected by default), `daily_limit`,
`models` (what the check on save found it may use), `checked_at`, `check_error`, `revoked_at`,
`ruleset_id` (the one ruleset it follows, nullable, cleared when it is revoked). An
inference credential: what an agent authenticates with, owned by a user and never by a machine.
Revoked rather than deleted, because spend stays attributed to it. `design/credentials.md`.

**project_credential** — `project_id`, `credential_id` (unique together). A project's pool: the
credentials its jobs may be paid for with, assigned by each credential's owner.

**credential_rule** — `user_id`, `name` (unique per user), `condition` (jsonb with a `kind`, one of
ten) and `off` or `priority` (0–99; a check holds that exactly one is set). **credential_ruleset** —
`user_id`, `name` (unique per user). **credential_ruleset_rule** — `ruleset_id`, `rule_id`, `user_id`,
`position`, primary key `(ruleset_id, rule_id)`; composite keys with `user_id` hold that a ruleset
holds only its owner's rules and a credential follows only its owner's ruleset, and neither a rule in
a ruleset nor a ruleset a credential follows can be deleted under it. Their owner's alone.
`design/credentials.md` § Rules and rulesets.

**project_secret** — `project_id`, `name` (unique among the project's live ones), `value`
(encrypted, never selected by default), `version`, `set_by_id`, `set_at`, `deleted_at`. A value a
project's jobs may be handed and the platform never uses, written by a project admin. Deleted
rather than removed, and deleting destroys the value. `design/secrets.md`.

**release_record** — `id`, `project_id`, `ticket_id` (unique: a release has one), `version` (nil when none
was known), `concluded_at`, `commit_sha`, `notes` (text, nil without any), `notes_document` and
`notes_version` (where it came from), `files` (jsonb list of `{name, version, size}`: the exact
blob versions listed, not copies), `links` (jsonb list of `{label, url, document, version}`),
`tag_name`, `tag_status` (`tagged`, `taken`, `failed`, `no_version`), `tag_detail` (the other
commit a taken name points at, or the reason a tag was not made), `inserted_at`. Written once when a
release ticket ends `done` and never updated, so it has no `updated_at`; releases concluded before it
existed have none. `design/ticket-types.md` § The record, the tag, the history.

**job_run** — `job_id`, `credential_id`, `worker_id`, `started_at`, `finished_at`, `usage`, `tokens`,
`extension_id` (the extension this run was given to — the first run started on it, null for every other run, a later one of an extended job included, and for a run the platform took back with no result — its machine lost or never reached, a hibernation, or the harness refusing its session — which lets go of it so that the next run is told) and `resumed` (whether the run resumed its session, as the worker reports it: false for any run that did not — a session refused or not restorable, and
also a job's first run, which had none — null where nothing reported). One
process of a job: a resume, a requeue or a reopened conversation is a new run. Spend is recorded
here per credential, set from the harness's running total for that process, less what a session it resumed had already
spent (`Forge.Jobs.Runs`).

**job_extension** — insert-only: what a person gave a job that ran out of budget
(`design/capacity.md` § Four exhaustions, three treatments). `job_id`, `ticket_id`, who
(`user_id` or `token_id`, exactly one), `tokens` (what the reopened run may spend, on top of what the
job has used), `turns` (null when the harness does not bound turns, or the job's own), `timeout_ms`
(how long the reopened run, and each later run of the job, may take: what the person gave, or the
limit the job's own runs had where they left the box empty — never null), `note`
(at most 4,000 characters), the stop it extended (`exhausted`, `stopped_at`, `usage_before`,
`turns_before`, `runs_before`) and `inserted_at`. A job has as many as it was extended.

**ticket_restart** — insert-only: a person running a state again. `ticket_id`, `state`, who, `note`,
`inserted_at`. **ticket_cap_raise** — insert-only: a person raising a ticket's allowance. `ticket_id`,
who, `from_tokens`, `to_tokens`, and the `extension_id` or `restart_id` it was made with (exactly one).
The ticket's `cap_raise` is the sum, and its allowance is the workflow's `limits.ticket_tokens` plus
it.

**git_token** — the one kind of token (`tokens.md`); the table keeps its historical name.
`owner_id` (a person) or `project_id` (a project), exactly one; `reach` (`project`, `every_project`,
`projects`, `tickets`), `areas` (jsonb: the seven API areas, each `none`, `read` or `write`),
`register_projects`; `token_projects` and `token_tickets` name what a chosen reach names (a deleted
project is a null `project_id`, drawn as a project the owner is no longer in); `expires_at` null is
*never*; `ticket_id`, `job_id` (the last two nullable), `token_hash`,
`ref` (the one ref a `branch` token may update: `refs/heads/ticket/<n>` for a ticket's job,
`refs/heads/chat/<uuid>` for a conversation, or the project's default branch for the older
default-branch token, which no job is ever given), `name`, `git_access` (`none`, `reader`,
`branch`, `developer`, `admin`), `issued_by_id`,
`last_used_via` (`git`, `api`, `mcp`, or `pages` for a job's use of `/job/pages`; `archive` on a row from before ticket 109, which removed that door),
`expires_at`, `revoked_at`, `last_used_at`. Answers, approvals
and proposal decisions have a `token_id` beside `user_id`, exactly one of the two set (a project's
token), and **a `via_token_id` beside a `user_id`** when a person acted through one of their tokens —
on every table with that author pair (`answers`, `approvals`, `proposal_decisions`, `attachment_uploads`,
`attachments`, `ticket_restarts`, `job_extensions`, `ticket_cap_raises`, `page_entries`, and
`ticket_takeovers` as `via_token_id` and `back_via_token_id`), with a check that a `via_token_id` has
a person; a job's token's `via_token_id` is the granter acting through a job (`docs/design/tokens.md` § A job's access), a real row of this table whose delete is restricted. A job's token has no owner and an expiry, and opens git for its branch, and (an agent job's or a conversation's) MCP and the API under the guard.
Rows are revoked rather than deleted, because they are the audit trail behind the
`token.issued` and `token.revoked` events.

**merge_queue_entry** — `project_id`, `ticket_id` (unique: a ticket is queued once), `position`
(a database sequence, the order approvals were recorded in), `status` (`waiting`, `merging`,
`integrating`), `from_state`, `to_state`, `edge_outcome` (the edge's own outcome, to pick it again by
`ForgeCore.Engine.choose/4` among parallel edges; nil for a **jump**'s entry, which has no edge),
`jump` (a boolean, true for an entry made by a jump until an integration puts the row back in the
line on a real edge, which sets it false, `docs/design/workflow-grammar-v1.md` § Jumping,
and a check constraint holds `jump = (edge_outcome IS NULL)`), `outcome` (the job's outcome behind it, nil for a
person's choice),
`changeset_sha`, `changeset_version`, `commit_message_version` (what was current at the approval, replaced by the integrated changeset and
the latest message when an integration puts the row back in the line),
`approval_ids` (the approvals it recorded, so that exactly those are withdrawn), `entered_by`, `comment`. A
ticket has a row exactly while it is in the merge queue and rows are deleted when it leaves, so the
events (`merge_queue.entered`, `.returned`, `.taken_out`, `.left`) are the history. A partial unique
index on `(project_id) where status = 'merging'` is the guard on one merge at a time
(`workflow-grammar-v1.md` § The merge queue). An **approval** has a `withdrawn_at`: set when taking
the ticket out of the queue withdrew it; the row stays.

## Statechart persistence

The ticket's current state is `ticket.state`. The history is the `transition.taken` events.
There is no in-memory statechart: the engine is a pure function
`(workflow, state, outcome, transition_counts) -> transition | :stuck`, and every application
of it writes the ticket row and an event in one transaction.

The platform runs no job processes. A job is a process only while `status` is `running`, and
that process is on the worker it was assigned to: one supervised process per job there, keyed
by job id. A job in `waiting` (blocked on a human) or `hibernated` has none anywhere.
On boot, `Forge.Jobs.recover/0` deals with the rows a previous node left `running` that no
machine can report on any more — on a destroyed or missing worker row: a workflow job goes back to
`pending` for the scheduler to place again, a conversation goes `hibernated` until a person
resumes it. Every other `running` row is left for its machine to report on at its rejoin
(`docs/design/worker-channel.md` § A platform restart). Answering a waiting job's blocking questions sets it `pending` too; its next
run rebuilds from the branch and the manifest.

## Invariants

- A job's `spec` is written once. Resumption reads it; nothing rewrites it. An extension does not
  rewrite it either: the figures a person gave are on the `job_extension` row, and the run that
  follows reads them in place of the spec's.
- `artifact_version` rows are insert-only. Editing is a new version. Human edits carry a user
  author.
- The input manifest references versions, so a job's basis is answerable after later
  versions exist. The job view flags inputs that have newer versions.
- Approvals, answers and transitions reference specific versions, never "latest".
- Every mutation writes an event in the same transaction. `event` and `artifact_version`
  rows are append-only, enforced by a database trigger — **but for** the harness's stream, which
  the trigger lets a swept type be deleted and nothing else; the archive is what
  decides when, thirty days after the job's ticket was done or cancelled
  (`storage.md` § Retention and archiving).
- Recording a job's result never depends on what follows it: the result is one transaction,
  the engine's decision another; a follow-up that fails sticks the ticket with the reason.
- A job whose ticket moved on while it ran (a person took a transition) is recorded as
  orphaned and decides nothing. Human transitions are refused while a job for the current
  state is live.
- Budgets in `spec` are copied from the pinned workflow at job creation and the row is never
  rewritten. The *effective* cost budget a run is handed is the least of what the spec declared,
  what the ticket allowance has left and what the daily cap has left, computed at start and
  recorded as `job.budget_lowered` when it differs. The turn budget is the spec's, except for a run
  an extension reopened, whose ceilings — tokens and, where the harness bounds turns, turns — are the
  extension's, and whose base for the lowering is its tokens. The ticket allowance is the workflow's
  plus the ticket's `cap_raise`.

## Queue snoozes (ticket 106)

**`queue_snoozes`**, one row per person and item (`docs/design/ui.md` § Snoozing):

| Column | |
|---|---|
| `id` | |
| `user_id` | cascades; unique with `ref` |
| `ref` | the item's reference, built by `Forge.Queue` (`approval:<ticket>:<mark>`, `questions:<version>`, `chat:<chat>:<reply>`, `schedule:<id>:<alerted_at>`, `accounts`…) |
| `project_id`, `ticket_id` | nullable, cascade; what the item is about, so losing access can forget it |
| `until` | null is *until I bring it back* |
| `choice` | `hour`, `four_hours`, `evening`, `tomorrow`, `forever` or `picked`, by a CHECK |
| `inserted_at`, `updated_at` | |

A snooze is active while `until` is null or later than now; bringing one back sets `until` to now and
keeps the row so its `choice` can be offered first again. Losing the project, being suspended or ceasing
to be a node admin deletes the rows; a daily sweep deletes those of items that stopped waiting.

## Asking for access and grants (ticket 109)

Three tables hold what a job asks for and what a person lends it (`docs/design/tokens.md` § A job's
access):

**`access_requests`** — `job_id`, `reason` (1 to 2000 characters), `reach` (`project`, `projects`,
`tickets` or `every_project`), `projects` and `tickets` (text arrays, **as the agent wrote them**:
never resolved), `areas` (jsonb, as a token's), `git_access`, `git_ticket` (text, as written),
`status` (`open`, `granted`, `refused` or `replaced`), `decided_by_id`, `decided_at`, `comment`,
`inserted_at`. A partial unique index on `job_id` where `status` is `open`: **one open request per
job**.

**`access_grants`** — `job_id`, `granter_id` (`on_delete: :delete_all`: a deleted person's grant is
gone at once, and the events keep the record), `request_id`, `how` (`as_asked`, `changed` or
`unasked`), `reach` (`project`, `projects` or `every_project`: no ticket reach), `areas`,
`git_access`, `git_ticket_id`, `ended_at`, `ended_by_id`, `end_reason` (`replaced` or `withdrawn`),
`inserted_at`. A partial unique index on `job_id` where `ended_at` is null: **one grant in force per
job**. A grant is not rewritten when its job ends: whether it counts is asked of the job
(`Forge.Grants.live?/1`).

**`access_grant_projects`** — `grant_id`, `project_id`: the projects of a grant that reaches *chosen
projects*.

## Files people attach (ticket 60)

Two tables (`design/attachments.md`). **`attachment_uploads`** is staging, uncounted and swept:

| Column | |
|---|---|
| `id` | the key is `upload/<id>` |
| `project_id` | |
| `user_id` / `token_id` | exactly one is set |
| `key`, `original_name`, `size`, `content_hash` | `size` is what the store wrote |
| `inserted_at` | |

**`attachments`**, one row per file attached in one act, beside the version that holds its bytes:

| Column | |
|---|---|
| `id` | |
| `ticket_id` / `job_id` | the pool: a ticket's, or a project chat's; exactly one, by a CHECK as on `artifacts` |
| `artifact_version_id` | unique; null for a file that was not received |
| `name` | `attachments/<file>` |
| `original_name` | as uploaded, never trusted |
| `size` | null when not received |
| `to_kind` | `ticket`, `document`, `message`, `answer` or `note` |
| `to_version_id` / `to_event_seq` | what it was attached to; exactly one is set |
| `author` (map), `user_id` / `token_id` | who attached it |
| `inserted_at` | |
| `withdrawn_at`, `withdrawn_by` (map), `withdrawn_user_id`, `withdraw_reason` | withdrawal, null until then |

A trigger refuses a delete, and any update but setting the withdrawal columns from null, once. The
foreign keys restrict, as `artifacts`' do. Withdrawing never touches the version row, which stays
append-only.

## Archives (ticket 114)

What archiving a ticket or a project chat remembers (`storage.md` § Retention and archiving). Two new
tables and four new columns, in one migration; the rest of the ticket's rows are untouched.

**`archives`**, one row per archived subject — **exactly one of `ticket_id` and `job_id`** (a project
chat is a job), by the CHECK `archives_one_subject` and a unique index on each:

| Column | |
|---|---|
| `project_id` | |
| `generation` | the pack's number, one more each time the subject is archived again |
| `pack_key`, `old_pack_key` | `pack/<subject>/<generation>.tar.zst`; the one it replaces until it is deleted |
| `pack_bytes` | what the pack weighs |
| `packed_count`, `packed_bytes`, `removed_count`, `removed_bytes`, `kept_count`, `kept_bytes` | what was done to the files; *kept* is a release's pinned files |
| `restored_bytes` | what an unpack put back and has not yet been taken away again |
| `archived_at` | |
| `state` | `packed` or `unpacked` (a CHECK) |
| `unpacked_until`, `unpacked_at`, `unpacked_by` (map) | the seven days, and who unpacked and when |
| `settled` | false from the moment the archive is recorded or an unpack starts until the store's bytes match it; a partial index finds the unsettled |
| `repack` | a packed file was withdrawn; the next run builds a pack without it |

**`archive_entries`**, one row per store key the archive took (`key` is the primary key, so a key has one
state): `archive_id`, `state` (`packed` or `removed`, a CHECK), `size`, `content_hash` and `inserted_at`
— the date it went. `Forge.Archiving.gone/1` reads it by key, on a miss only.

**`tickets.closed_at`** is when the ticket last became done or cancelled, set by
`Ticket.progress_changeset/2` and cleared when it opens again; the migration backfills it from the latest
`ticket.done` or `ticket.cancelled` event, else `updated_at`. **`tickets.blob_bytes`** and
**`jobs.blob_bytes`** (a project chat's) are the size of the subject's blobs, **`NULL` for not counted
yet**. **`jobs.sessions_pruned`** is false while a job may hold a session snapshot older than the one its row
names (existing rows are false, a command's true, and the default is true; `Job.progress_changeset/2`
sets it false when `session_blob` changes).

**A job's stored spec no longer holds the changeset's diff**: its `changeset` input keeps `name`, `version`
(the head commit) and `base`, and `content` is `nil`; a migration rewrote the existing rows and
compacted `jobs` (`job-prompt.md` § Job directory). Existing events `events.swept` stay and none is
written again; the archive writes `archive.run`, `ticket.archived`, `ticket.unpacked`, `chat.archived`
and `chat.unpacked`, and `job.swept` with `archived: true`.

## Pages (ticket 66)

Five tables (`design/pages.md`); a page's files are not among them, being blob artifacts
`<page>/<file>` written as a group's members are.

| Table | Holds |
|---|---|
| `pages` | `id`, `project_id`, `ticket_id` xor `job_id` (the chat; a CHECK as on `artifacts`), `name`, `seq` (the counter source, taken `+ 1` under `FOR UPDATE` by every write), `key_count`, `data_bytes`. Unique per scope and name |
| `page_versions` | `page_id`, `version`, the publishing `job_id`, `files` (file name → artifact version id). Append-only (`forge_append_only()`) |
| `page_entries` | `page_id`, `key`, `value` (`jsonb`), `counter`, `size`, `written_at`, and exactly one of `user_id`, `job_id`, `token_id` (a `git_tokens` row), with `via_token_id` beside a `user_id` |
| `page_outside` | `user_id`, `page_id`; a row's presence is the viewer's outside-access toggle on |
| `page_bursts` | `page_id`, the writer, `opened_at`, `last_at`, `changes`, `keys` (at most 50 names) and a count; one row per open burst, deleted when the sweeper writes its `page.data_changed` event |

The store is live and pinned to nothing; no document version is made of it.

## Not in v1, but shaped for

`parent_job_id` and `spec.permitted_children` carry subagents. `worker_id` carried the
worker tier, which has since arrived. `role` was to carry multi-user; it was dropped for
`node_admin` and `project_members` when multi-user arrived.

## Usage and harnesses (ticket 43)

`job_runs`, `jobs` and `tickets` carry `usage` (bigint, weighted tokens) where `cost_usd` was;
`jobs` and `tickets` also `usage_converted`; `job_runs` also `tokens` (jsonb by kind), `claude_cost_usd` and
`converted` (all true only where the figure was converted from dollars at the migration); `credentials.daily_limit_usd` is `daily_limit`.
Also built: `jobs.harness` (null for a command), `projects.harness` / `codex_model` /
`codex_effort`, `workers.harnesses`, and for Codex credentials `account_id`, `plan`, `expires_on`,
`renewed_at` and `job_runs.exclusive` with a partial unique index on live exclusive runs.

## Usage by model (ticket 120)

`job_runs.models` (jsonb, null) is a map from model name to the tokens by kind that model used in the
run, kept only for runs a worker reported per model: null for a run recorded before ticket 120 and not restated, or by an older worker; `{}` where a worker reported and no call named a model (a Codex thread with no model name; a Claude run that streamed under a model names it even when it stopped before its first result), which draws as one *model not recorded* part and is not restated. **`tokens` stays the run's total by kind; the
part whose model is not recorded is derived, not stored**: per kind `max(0, tokens − Σ models)`
(`ForgeCore.Usage.remainder/2`), which covers calls streamed with no model name, the calls a restated
run streamed after its last result, and a run with no `models` at all. The migration `usage_by_model`
adds the column and runs `Forge.Jobs.Restate` once: past closed Claude runs with results are
restated by model, their `usage` may go down, and their job's and ticket's follow (`capacity.md` §
Usage in weighted tokens). A `usage.restated` event carries `runs`, the signed net `usage` and
`rule: "model"`; ticket 122's event, with no `rule`, is the earlier restate, whose migration now does
nothing.

## A ticket that may change its own workflow (ticket 108)

`docs/design/own-workflow.md`. Three columns on `tickets`, in a migration that makes this change breaking;
no backfill, so every existing row is `default` and null.

| Column | Is |
|---|---|
| `tickets.workflow_edits` | boolean, not null, default false: the switch. |
| `tickets.workflow_from` | `Ecto.Enum` `default \| branch`, not null, default `default`: where the pin was read from. `branch` makes every transition into a merging state need a person's approval. |
| `tickets.baseline_secrets` | `text[]`: null while `workflow_from` is `default`; the secret names the pin used when the first pin from the branch was made, otherwise. A check constraint holds `(workflow_from = 'branch') = (baseline_secrets IS NOT NULL)`. |

New event types: `ticket.workflow_edits` `{on, via}`; `chat.merged_into_ticket` `{from, to, chat_head,
kind, version_id}`; `job.push_refused` `{ref, paths (at most 30, each cut at 120), count}`. `ticket.repinned`
gains `"branch" => "ticket/<n>"` when the pin was read from the ticket's own branch. A change that could
not be applied is the ticket's stick `{:workflow_refused, facts}` (`commit`, `code`, `why`, `secret`,
`stays_on`, and `job_id` and `outcome` from a job's end), not an event of its own. The commit a branch pin
was read at is kept at `refs/forge/workflow/<n>` in the project's repository.

## A ticket's warm build (ticket 76)

`docs/design/worker-tier.md` § The command copy. The rows say only facts; the copy itself is on a
machine and in no table.

| Column | Is |
|---|---|
| `tickets.warm_epoch` | integer, not null, default 0. **Clear** adds one, in the same transaction as the `ticket.warm_cleared` event. A copy is usable only under the epoch it was kept in. |
| `jobs.warm_epoch` | integer, the ticket's epoch when this command was marked started; what the assignment carried. Null for a job that was not a command and for a command started before this. |
| `jobs.warm_source` | `copy`, `ticket`, `seed` or `clone`: where the command's tree came from. Null when the worker did not report it. |
| `jobs.warm_from_id` | the job that left the copy, when `warm_source` is `copy`; references `jobs`, nilified if that job is deleted. Recorded only if it is a command of the same ticket. |
| `jobs.warm_kept` | boolean: whether the command's build was kept as the ticket's copy. Null when not reported. |
| `jobs.warm_unkept` | the reason it was not (`ForgeCore.WarmBuild.reasons/0`). |
| `jobs.warm_size` | bigint, bytes of a kept copy. |

A partial index on `jobs (ticket_id, finished_at) WHERE warm_kept` is what finds a ticket's latest
copy. Every word is checked against `ForgeCore.WarmBuild` before it is stored, and a value a
worker sends that is not in its lists is dropped rather than carried.

A command's **folder sizes** (ticket 84, `worker-tier.md` § Looking into a copy) are one more column,
and the migration that adds it is the one that makes this change breaking:

| Column | Is |
|---|---|
| `jobs.warm_folders` | jsonb, null unless the command kept its build and the worker reported it: `{"folders": [{"path" or "path_base64", "bytes"}], "more": {"count", "bytes"}, "loose": {"count", "bytes"}, "rest": bytes}`, at most 50 folders, largest first (`ForgeCore.WarmBuild.folders/1`, which cleans what a worker sends). The topmost ignored folders of the kept tree, the ignored files that are in none, and everything else. `warm_size` stays the total. |

A command's steps are `command.step` events and its line times a blob named in `job.finished`'s
payload (`times`); neither has a column.
