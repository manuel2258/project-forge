# Decisions

These decisions are settled. They are not to be reopened.

## Purpose and framing

- The scarce resource is the operator's attention, not compute and not model quota. Every design decision follows from this.
- Nothing reaches the operator until it has been verified.
- The platform is self-hosted.

## Lifecycle

- A ticket moves through a statechart, not a linear pipeline. Backward transitions are normal, not exceptional.
- Every project defines its own lifecycle in a definition file committed to that repository. The engine has no built-in default lifecycle. *Widened to one or more: a project may declare ticket types, one workflow file per type under `.forge/workflows/`, and a ticket's type is chosen at admission and pinned with its workflow; there is no default type (`design/ticket-types.md`).*
- **A schedule is declared in a workflow file, admits nothing until a project admin switches it on, admits in that admin's name, and never admits a release.** A new door for admission, beside "any job may propose; none may create": every ticket that spends money still has a person behind it, here made once in advance and undone by a switch or by that person losing the right to admit (`design/schedules.md`, `design/workflow-grammar-v1.md` § Schedules). Times missed while the platform was down are made up by one ticket, and no lower bound is put on how often one fires.
- **A hold is a flag on the ticket, set and lifted by a person, not a state in any workflow.** Resting states, and `initial` naming a human state, were considered and dropped: a hold needs no grammar change, works on every project and type at once, and can hold a ticket at any step (`design/workflow-grammar-v1.md` § Holding a ticket).
- The workflow definition is pinned per ticket at admission. *Amended: a workflow may bring a ticket's branch up to date with an `update` step, which also re-pins the ticket to the workflow at the default-branch commit the code was brought up to; a person's re-pin stays (`design/workflow-grammar-v1.md` § Bringing the branch up to date, § Pinning).* *Amended again (ticket 108): a person may turn on a ticket's own-workflow switch, and while it is on the ticket's jobs, a hand-back and a chat's merge may change `.forge/` on its branch, and the ticket is re-pinned to what the branch holds before its next step; a ticket pinned from its own branch never merges without a person's approval, whatever that workflow says, and cannot name a secret its baseline did not (`design/own-workflow.md`).*
- Approval requirements are declared per transition, and only on some transitions.
- **A jump goes around every approval it does not take.** A member on the ticket's page, a token with API write access or a ticket chat may move a ticket to *any* state of its pinned workflow, whether or not a transition leads there; a target one declared transition reaches is still reached by that transition, with its approvals, its `queue` and its `max` count. A jump records no approval — the approvals of the transitions it skips are not made for it, since a jump exists to get past a transition that is broken — except that one into a state that merges approves the changeset's latest version, in the name of whoever made it. It reopens a ticket that is done and never a cancelled one, and it is refused for want of an input the target's job would require. Every jump is logged with who made it, from where, to where, and the comment (one into a merging state that conflicts is logged as the conflict route an approval takes). A step conversation has none, and the merge queue offers none. It modifies no gate and bypasses none by itself: the guard is who may move a ticket, which is unchanged (`design/workflow-grammar-v1.md` § Jumping).
- Sub-structure within a state (fan-out and join) is declared as named, reusable blocks.
- An agent may spawn children only from an explicitly permitted set — bounded choice.
- A subagent is an ordinary job: same specification, isolation, artifacts and record.
- **Any job and any conversation may propose a ticket; none may create one.** A proposal is a
  document a person accepts or declines, and accepting calls the ordinary admission, pinning the
  workflow at that moment rather than when it was proposed. An agent's write scope is its own
  ticket; beyond it, it can only speak. See `design/ticket-proposals.md`.
- **Every job is handed the project's tickets and its open proposals**, as a snapshot composed
  when the job is assigned with its hash recorded. It is the one input that is not pinned to a
  version, because a generated index has no version to pin. `tickets/` is bodies only, and the
  pinned `inputs/` stay the only approvable input. What a job may *read* is wider: the project's
  past — every ticket's documents and files in every version, and a ledger of the jobs that ran —
  is read live through forge's MCP server, fetched when asked and pinned to nothing, because the
  person who owns the project chose that over handing it all over at every start. *It was a
  read-only folder, `$FORGE_JOB/archive/`, until ticket 109 replaced the folder with the MCP server
  and a token a job may ask to widen; see `design/archive.md` (retired) and `design/tokens.md`
  § A job's access.*

## Jobs

- A job receives an immutable specification: prompt, inputs pinned by version, environment, commit, budgets, permitted children.
- A finished workflow job is final, except in one case: a person may extend a job that ran out of
  budget. It then runs again on its own session with its spec untouched, and the next run's ceilings
  are the person's, kept on a record of their own. No engine outcome, scheduler or retry reopens a
  finished workflow job (a conversation is reopened by a message, which is its own rule) (`design/capacity.md` § Four exhaustions, three treatments).
- Jobs are disposable. Anything that must survive is committed to the job's branch or written to the artifact store. Nothing else exists.
- A job commits its work before hibernating, when its state declares a `changeset`. A state
  that declares none has a scratch tree and commits nothing, ever. History is squashed.
- Resuming the agent's own conversation is an optimisation, never a dependency. Artifacts are the contract.
- **A page's store is the other thing a job reads live and nothing pins** (as the project's past is, through MCP): the
  keys a page's script and people write are read and written by a running job through its own door
  and are not an input (`design/pages.md`). *This widens "inputs pinned by version" above, and it
  is the second such widening.*
- A job waiting on a human holds no process and no machine, so waiting is free.

## Artifacts and the human loop

- Artifacts live in the platform's own store, not in git. Code is git's job.
- Artifacts are immutable and versioned. Approval attaches to a specific version. Human edits produce a new version like any other. **A version's record is never changed or deleted; the one way the bytes of a blob an act claimed leave the store is a person withdrawing a file — the attacher, or an admin of the project (an admin only, for a file a project token attached)** (`design/attachments.md` § Withdrawing), which keeps the record and says it was withdrawn.
- People may attach files of any kind to what they write; every run on the ticket (and a chat, each turn) is handed the pool as files to open, and the pages draw no new preview (`design/attachments.md`).
- Three kinds: documents (the contract between steps, approvable), blobs (behind a storage behaviour, referenced by URI), presentations (rich, human-only, never consumed downstream).
- Blobs are served to the operator through the platform, not via provider-specific signed links.
- **A page is hosted by forge and runs sandboxed**: a job or chat declares `name@` and writes HTML,
  script, images and video; forge serves them from its own address under `sandbox allow-scripts`
  and never `allow-same-origin`, so the page's script has no session, and it reaches only its own
  store, through the forge page around it, as the viewing person (`design/pages.md`). A page's files
  are blobs (the three kinds above stay three) and its store is not an artifact.
- Questions are embedded in the document, next to the passage they concern, with a small set of options and a recommended default.
- Non-blocking questions state the assumption taken and let work continue. Blocking questions stop the job until answered — no timeout, no automatic fallback.
- Answers are their own versioned, attributed artifact.

## Environments and experiments

- Job environments are declared declaratively, in-repo, per job type, using Nix. *A permanent Windows machine has no Nix: a state or command that runs on Windows may declare no `env`, and the toolchain is whatever is installed on the machine (`design/worker-windows.md`).*
- Agents may modify their own environment during a job. The change is job-local and becomes a reviewable proposal for the shared definition, never a mutation of shared machine state.
- The same applies to workflow structure.
  *Amended (ticket 108): a person's switch on a ticket lets its jobs and chats change the workflow in place, on the ticket's branch, with no experiment state and no approval of each change; the approval that remains is the merge's (`design/own-workflow.md`).*
- A job may request an experiment state permitting environment and workflow modification. Experiments always require human approval, requested through the same interruption mechanism as any other blocking question.
- Promotion of an experiment result into the shared definition is a separate human approval.
- Approval gates, budgets, spawn permissions and depth limits are never modifiable in any mode. *Amended (ticket 108), honestly: on a ticket whose own-workflow switch is on, a self-written workflow may change its budgets, cap, resources, time limits, spawn permissions and depth limits, and the approvals on its edges, since nothing but secrets is held back from it. What stays fixed is one approval, and it is not declared in the workflow: a ticket pinned from its own branch never merges into the default branch without a person's approval of the changeset, and a self-written workflow may not name a secret the ticket's baseline did not (`design/own-workflow.md` § The merge guard, § Secrets: the baseline). This is a widening of "never modifiable in any mode", chosen by a person for the tickets that switch it on.*

## Execution

- Three tiers: a small always-on orchestrator, workers created on demand, and a durable store for blobs and seeds. *Two things here changed. The worker tier was one large machine and is plural: a worker template says what machine to make, how many may exist (`max_workers`), how long one may idle and which job kinds it takes (`design/provisioning.md`). And the store was to become object storage once deployed; it is a directory on the platform host and object storage is not planned (§ Technology, below).*
- The orchestrator holds the state machine, event log, artifact store, git, credentials and the web application. It compiles nothing.
- A worker hosts several agents at once and is destroyed after a configurable idle period — its template's, or the node's when the template names none. *It goes only once nothing has a claim on it — a job parked on it within its commands' timeouts, or one that last ran on it just back in the queue. On a provider that bills every started hour the period is the least it is kept: it goes at the leeway point before an hour it has paid for ends, and only if nothing claimed it then (`design/worker-tier.md` § The hour already paid for).*
- Each job runs in its own resource-limited slice: hard memory ceiling so an out-of-memory build kills one job rather than the machine, and proportional CPU sharing so agents idle on inference donate capacity to whoever is compiling.
- Each job gets its own worktree and its own build directory, cloned from a warm seed using filesystem-level copy-on-write.
- No attached block volume, therefore no single-writer constraint.
- Provider-specific surface is confined to a driver. Hetzner is the first cloud target, after the PoC; nothing in the design may assume it. The PoC's provider is a local VM driver.

## Git

- The platform hosts its own repositories. Merge approval is a state in the machine.
- Repositories mirror to an external host so one machine is never the only copy.

## Interface

- A mobile-first web application; a native client is possible later. The API is the product surface.
- The home screen is a queue, not a dashboard: blocking questions, transition approvals, experiment requests, promotion decisions and review-ready tickets in one ordered list, answerable in sequence. *Widened: beneath those and beneath the digest, in its own group, **Open tickets**, that counts towards nothing and is never pushed, the queue also shows every open ticket that is not on hold and has nothing waiting on a person, each drawn as the project's Tickets list draws it — including a ticket the day's spend cap is holding, as `paused · spend`; a paused ticket is still never an item, never counted and never pushed. No migration and no new column: the age of a running line comes from the run ledger and the pause from the day's spend, both of which already serve the ticket page (`docs/design/ui.md` § A job waiting for a machine). A decision is still the only thing in the queue that carries a mark or a count.* *Widened again: last of the quiet groups, **On hold**, lists the tickets on hold that have a decision waiting, and a held ticket's decisions are no longer items — they are not counted and never pushed, neither while it is held nor at its release; a conversation is waiting on its person only once the agent's turn has ended.* *Widened a third time (ticket 106): a person may **snooze** an item for themselves alone, for a time or until they bring it back, and snoozed items go into a *Snoozed* group that counts towards nothing for them, is never pushed and never changes anyone else's queue (`docs/design/ui.md` § Snoozing).*
- Push notification for everything that starts waiting on a human — a blocking question, an
  approval, a stuck ticket, a ticket ready for review, a conversation's completed reply — and
  nothing else; assumptions and the rest are digested. The rule is the queue's own
  `waiting?/1`. *Widens an earlier decision twice: first for a conversation's replies, a reply to a
  question you asked being the same shape of thing as an answer you are owed
  (`docs/design/conversations.md` § In the queue, and on the phone); then to every waiting kind,
  once the phone became a client the operator develops from rather than an inbox for questions;
  then to a schedule that fails to admit or switches itself off, which every member of the project
  is told of on the phone and in the queue (`docs/design/schedules.md` § Alerts); then to **every new
  ticket proposal**, which a job writes and a person must sort, though nothing is blocked on it
  (ticket 127, below). See `docs/design/ui.md` § The phone.*
- Additional views: ticket timeline, job view showing the pinned input manifest, and merge approval showing the diff alongside the verification report, the documents the change was built from, the questions answered, and total cost. *Amended by the UI redesign (`docs/design/ui.md`): the board is dropped — a project's tickets are one list and its workflow a map with the open tickets on it — and the review page is folded into the ticket's Changes view, where the merge approval still shows the documents the change was built from, the questions answered and the cost, under Files and in the approval's panel. Reverses "board" in this list; the person deciding the redesign confirmed it. `/board` and the review page's address are gone.*
- Live output is shown on a page about one piece of work that the operator has opened — a
  conversation's reply and tool calls, a ticket's running job, a job's stream — and never on a
  list, board or queue. *Reverses an earlier decision ("there is no live transcript view"), which
  generalised a true point about unattended work into a ban on live output as such, and then
  narrows its first replacement ("where the operator is waiting for it") from who is waiting to
  who is looking. `docs/design/ui.md` § Motion and structure carries the distinction.*
- ~~Ticket proposals are digested, never queued.~~ **Reversed (ticket 127): every proposal recorded
  after that release is a queue item for every member of its project, pushed, and decided once on
  arrival** — declined, or admitted on hold or to start now. The earlier line reasoned that a proposal
  blocks nothing; the pile it left (114 open on forge, some done, some duplicated, while people kept
  the same ideas as held tickets) showed that what is kept out of the queue is never decided. Agents
  are told to propose far less instead: only real findings, two a job unless the state says
  otherwise (`proposals: 0..5`), small things fixed where they are
  (`docs/design/ticket-proposals.md` § Where it surfaces). Proposals open at that release stay in the
  Proposals view and are never queued. *Earlier widening, kept: a schedule that failed to admit or switched
  itself off is in the queue, since nothing it was meant to start will start until a person looks
  (`docs/design/schedules.md` § Alerts). The queue also serves open non-blocking
  questions, beneath its decisions and in no count of what is waiting (`docs/design/ui.md` § Not
  waiting on you); a proposal is not among them, and is decided on the project page.*
- Message delivery must be visibly reliable: message state shown, sends retried, answers composed offline and synced. A silently dropped message must be impossible.

## Security and users

- Proportionate and well designed: sessions, second factor available but not mandatory, all mutations audited into the event log, provider tokens confined to the orchestrator, short-lived scoped credentials per job, usage caps (weighted tokens, `design/capacity.md`).
- Single operator today, but users and roles are in the data model from the start so team use is an expansion rather than a rewrite.
- **Authentication is local accounts and OIDC, both first class.** More than one issuer may be
  configured. A local account is also the recovery path: a self-hosted platform whose only door
  is an external IdP is bricked by a bad redirect URI.
- **An OIDC login provisions a user on the spot** — no prior row, no invitation, no linking
  step. Identity is `(issuer, subject)`, never email; the same person arriving through two
  issuers is two users, deliberately.
- **An account that arrives through a login page is pending until a node admin approves it.**
  Approval is the perimeter, which is what lets everything behind it be permissive. Only an OIDC
  first login creates one: browser registration is off, a magic link goes only to an address that
  already has an account, and an account made on the host (`Forge.Release.create_operator/3`,
  `mix forge.user.add`) is approved outright. *This said "local and OIDC alike"; no local login
  creates an account.*
- **`node_admin` is account governance and nothing else**: approve, suspend, promote. Seeded on
  the host. It grants no access to any project. It is the only global role.
- **Authorization is per project.** `project_member` with two roles: `admin` (settings, delete,
  membership) and `member` (everything else the product does). Any approved user may register a
  project and becomes its admin. There are no invitations — an admin adds an existing user.
- **No authorisation decision compares a role name**, it asks for a capability, so splitting the
  two roles later changes one function rather than every call site. Counting admins and ordering
  them for display do read the name; neither decides access.
- **Every human write is guarded in a context, never by the page that calls it.** `Forge.Operator`
  holds the ticket, conversation and project-settings actions; `Forge.Projects` holds the
  membership ones, because they are about that table. A hidden button is not a guard, and the
  mutation that tests one of these rules deletes the check in the context.
- **Forge never reads an IdP claim to decide access.** Membership derived from a claim is revoked
  only at the next login, and a role changed at the IdP is a change to who can spend money here
  that leaves no trace in the event log.
- **Reads are membership-scoped**, not only mutations: queue (page and API), board, project and
  ticket lists, `/tickets/new`, artifacts, conversations — both the list and the page — push
  fan-out, and the event log, which gains a `project_id` because it could not otherwise answer
  the question. A suspended account receives no push.
- **A project always has an owner.** `Projects.register/2` refuses a nil one rather than creating
  a project with no members, which is invisible to everyone including node admins. The command
  line resolves one with `Accounts.owner_for/1` and `Forge.Release.add_member/3` is the repair
  path, since a project with no admins has nobody for the product's own page to act through.
- **A user owns credentials; a credential is a subscription token or an API key**, one type
  covering both because the harness already takes that union. This answers which credential funds
  execution for team use: each person brings their own, so individual-use licensing is respected.
- **A credential's daily limit is tracked, not enforced.** The ticket allowance and the node-wide
  daily cap are untouched and keep enforcing.
- **A job holds the credential, not the machine.** A job picks one from its project's pool when it
  starts and the credential travels with the assignment, so a project can pool several tokens and
  a machine is not tied to one account or one harness. A credential's owner assigns it to projects
  they are a member of; nobody else can. The node's own `ANTHROPIC_API_KEY` and
  `CLAUDE_CODE_OAUTH_TOKEN` stop being read — neither fallback nor seed. See
  `design/credentials.md`.
- **A job picks, among the credentials that are free (not rate-limited, not held by their kind's
  limit of jobs, not switched off by their owner's rules), those of the lowest priority now, and of
  those the one that has used least today for its size (weighted tokens over its plan's five-hour weight,
  1 with no plan set); the oldest wins a tie.** A credential's
  priority now comes from the ruleset its owner gave it, and is 0 with none. **At a later start it
  keeps its credential while it is free, unless a free credential has a better priority** — it moves
  up and never sideways, and never mid-run. A job whose own credential is limited or off moves to a
  free one; a pool with nothing free leaves the job pending and the ticket active, because time or
  the owner resolves it and nobody is being asked for anything.
- **A job stopped by its credential's limit mid-run is not failed.** It goes back to pending with
  its session, lets its machine go, and resumes — on another credential at once if one is free,
  on its own after the reset if not. Spend is recorded per run, so a job that moved is on each
  credential's figure for what it spent there. See `design/credentials.md`.
- **A user owns workers; its owner assigns it to projects they are a member of.** A project admin
  cannot reach for someone else's machine, because the machine is paid for by its owner. A machine
  made from a template reaches the projects its template is assigned to, read at placement. A job
  runs only on a worker assigned to its project.
- **A project's secrets are the project's, written by its admins and named by every member.**
  Nobody reads a value back. The platform never uses one; it carries it to the jobs that list it.
- **The workflow is the access list for jobs.** A job state or a command names the secrets it
  receives, and a ticket entering that state gets them; the secret itself carries no rule about
  where it may go. A conversation's secrets are picked by the person opening it, so every project
  secret is readable by every member. Delivered values are masked in what the worker uploads where
  that is easy — the exact value and its JSON-escaped form — and nothing more is claimed. See
  `design/secrets.md`.
- *MCP is a second door with the API's tokens and areas (ticket 79, 96).* `POST /mcp` takes the JSON API's one kind of token and asks `Forge.Operator` for every write, so a token writes where its areas say and a person's token is the person via the token; *a job's token was refused here, as at the API, until ticket 109 reversed it: an agent job's and a conversation's token now opens MCP and the API, by default its own project read only, and a command's is still refused*; its tool list shows only what the token may call; a foreign `Origin` is refused. Its tools are the ticket operations only, and a token is never in an answer. See `design/api-and-ui.md` § MCP.
- *One kind of token, fine grained (ticket 96).* A token has an owner (a person or a project), a reach, seven API areas (Tickets, Decisions, Documents, Pages, Build copies, Milestones, Schedules, each none, read or write) and git; it replaces the user token and the project token and cannot be changed after issue. A person's token is never more than the person. See `design/tokens.md`.
- *A job reads forge through MCP, and may ask for more (ticket 109).* Every agent job and conversation is handed forge's MCP server and its own per-job token, which reaches its own project, read only, and nothing else; **a job or a chat may ask for more** (any area, reach or git a token can have, with a reason) and parks until a person decides, and any person may also grant a job more unasked, or withdraw it. **A grant is its granter's authority lent to one job**: checked on every use against the granter, never past what the granter may do, one at a time, recorded as *the granter via the job*, and ended with the job. Only the project's past moved out of the folder; `attachments/` and the copied folders stay folders. See `design/tokens.md` § A job's access.

See `design/identity.md`.

## Harnesses

- Claude Code is the first execution harness, not an assumption. Agent events are normalised into the platform's own schema at the driver boundary.
- Capabilities that differ between harnesses — conversation resumption, permission prompting — are declared, and both are already optional in the design.
- Codex CLI is the second (`design/codex.md`), on a ChatGPT login or a Codex access token; no OpenAI API key. A credential kind declares how many jobs may hold it at once and whether a run hands it back changed. A job's harness is its state's, else its project's, else Claude Code.
- A run's usage is its tokens weighted by kind and by the class of the model that used them (Fable, Mythos, Opus, Sonnet, Haiku, each with four weights, Opus's fresh input as 1; a model in no class, every Codex model included, input 1, cache write 1.25, cache read 0.1, output 5), held in one table, counted during the run; forge stops a run itself. Ticket 43's "no model table in forge" was reversed for classes only (ticket 120), not for versions. Dollars are kept for information only (`design/capacity.md` § Usage in weighted tokens).

## Analysis

- An optional, offline, propose-only analysis job may read the event log and propose workflow or environment changes. It runs no experiments, changes nothing, has no elevated permissions, and its proposals go through the normal approval path.

## Technology (decided for the proof of concept)

Settled for the project:

- Elixir throughout.
- Phoenix with LiveView for the platform.
- A standalone Elixir release for the worker-side agent manager.

Settled for the PoC, reversible afterwards on evidence from it (see `poc-plan.md`):

- One repository, three Mix projects joined by path dependencies, no umbrella: `forge_core`, `forge`, `forge_worker`.
- Postgres on the orchestrator. Durable background work is rows in Postgres: a job is a row, `Forge.Jobs.Scheduler` (one GenServer) hands pending ones out, and `Forge.Jobs.recover/0` re-queues on boot the workflow jobs a previous node left running on a machine that is gone, and leaves the rest to their machines' rejoins (`design/worker-channel.md` § A platform restart). *This said "Oban for durable background work"; Oban was never added.*
- Worker dials out over a Phoenix Channel, authenticated by a per-worker token injected at creation.
- Git served by the platform over smart HTTP with a per-job short-lived token. No SSH: the operator reaches a repository over the same endpoint, with a token they mint — including an *admin* project token that may fast-forward the default branch, which is what seeds a repository and changes a workflow, and, **since ticket 109, a job's token that a project admin granted git *admin*** (the person chose it knowingly; it reverses *no credential a job holds can move it*) (`design/git-hosting.md` § One project token, two doors, and § The default-branch token, and what it costs).
- The operator's Claude subscription (OAuth token) funds execution. API key billing remains a configuration choice; the comparison is not run.
- Job isolation by transient systemd units with memory and CPU limits, a Unix user per job, environment via `nix develop`. *A permanent Windows machine has none of these — no memory ceiling, no user per job, no `nix develop` — and says so (`design/worker-windows.md` § Every guarantee a Linux worker gives that this one does not); it closes a job's process tree with a Job Object instead.*
- btrfs for copy-on-write worktrees and build directories.
- A local VM driver behind the provider driver for the PoC; Hetzner as the second implementation in the closing step. **The Hetzner driver is written and has created and destroyed real Hetzner machines; no Hetzner worker has yet connected to a platform and run a job**, so what the closing step still owes the driver is that, not an implementation. Which driver speaks for a machine is resolved per machine from the row rather than per node from configuration (`docs/design/provisioning.md`), which is what a fleet spanning two providers needs and what one global `impl` prevented.
- A storage behaviour for blobs and worker seeds, like the provider driver: one implementation, a directory on the platform host served over HTTP by the platform. No S3 client and no MinIO.
- **Object storage is not a precondition for deploying, and the closing step no longer carries it.** The case for it was durability — "so seeds and blobs survive the platform host" — and durability is not what a bucket buys on its own. `artifact_version.blob_uri` is the only thing that maps a key to meaning and keys are opaque by design, so blobs that outlive the database are bytes with no names; of the three things the host holds that must survive it — Postgres, the bare repositories, the store — the store is the most replaceable (a seed is a warm build directory a job can rebuild) and the only one a bucket would cover, while the repositories already have the mirror and Postgres has nothing. One backup covers all three. What would move the decision is the host's disk becoming the binding constraint, or the store having to outlive the host it sits on; `design/storage.md` § What would move this to S3. The behaviour is what keeps that cheap: a second implementation is a module and a config key.
- The PoC's goal is a functionally minimal platform the operator then deploys for their own project (a game); nothing in it may depend on that project or its language. The workload is a parameter: environment, build command and build directory come from the project's own workflow and flake.
- The PoC runs entirely on the operator's machine and is independent of any particular real project. No deployment, no cloud machine, no phone until it concludes; those are one closing step after the last milestone. *Overtaken in part: the deployment path and the Hetzner driver were built without waiting for milestone 5, and `poc-plan.md` § Closing step says which parts of that step remain.*
