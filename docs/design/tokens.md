# Tokens

The standard for what a bearer may do at forge's doors (ticket 96). **One kind of token**, GitHub
style: whoever issues it chooses its **owner** (a person, or a project), its **reach** (which
projects or tickets), what it may do in each of seven **API areas**, and what it may do in **git**.
It replaces the *user token* (`mix forge.token`, which was its user in every project, for ever) and
the *project token* (two coarse permissions, one project). A job's own token is **not issued like
one of these**, and since ticket 109 it opens the same doors under the same guard: § A job's access.

Read with `identity.md` (who a person is and what a guard is), `git-hosting.md` (the git door and
branch discipline) and `api-and-ui.md` (§ JSON API, § MCP). Those point here and do not restate it.
What a job's token may do, and how an agent asks for more, is § A job's access.

## The model

A token is a row of `git_tokens` (`Forge.Git.Token`). The table keeps its historical name: a rename
would touch every foreign key and every `{:api, id, name}` actor already recorded for nothing.

| field | meaning |
|---|---|
| owner | `owner_id` (a person) **or** `project_id` (a project), exactly one |
| reach | `every_project`, `projects`, `tickets` (a person's), `project`, `tickets` (a project's) |
| chosen projects / tickets | `token_projects`, `token_tickets` |
| `areas` | jsonb, one entry per area: `none`, `read` or `write` (Decisions: `none` or `write`) |
| `register_projects` | yes/no; only an owner's token that reaches every project |
| `git_access`, `ref` | as `git-hosting.md`: `none`, `reader`, `branch`, `developer`, `admin` |
| `name`, `expires_at` | the name is required, at most 60 characters; no `expires_at` means **never** |
| `issued_by_id`, `last_used_at`, `last_used_via` | who issued it; when and through `git`, `api`, `mcp` or `pages` (`archive` on a row from before ticket 109) |
| `revoked_at` | a revoke keeps the row |

The secret is 32 random bytes shown once; only its sha256 is kept. It opens the JSON API and MCP as
a bearer and git as the Basic password. **A token cannot be changed after issue**: to change what it
may do, revoke it and issue another, so a row says what the token could do for its whole life.
A token that allows nothing — every area `none`, git `none`, Register projects off — is refused at
issue; the baseline does not count.

A job's token (`job_id` set) is a row of the same table and **never changes either**: it has no
owner, no areas and always expires. It opens git for its branch, and — an agent job's and a
conversation's, not a command's — MCP and the JSON API under this note's guard, which works out what
it may do from the job and the grant in force, not from the row (§ A job's access). A **command
job's** token opens git for its branch and nothing else: `authenticate/2` refuses it as it refuses an
unknown secret, decided by the job's kind and not by the row's shape.

## The areas

Each is *none*, *read* or *write*; write includes read.

| area | read | write |
|---|---|---|
| **Tickets** | a ticket, its timeline, jobs and command logs, the review, proposals, the queue | open a ticket, hold, release, stop, run again, extend, cancel, restore, unpack an archived ticket, retitle, milestone of a ticket, move in the order, take over, hand back, keep work, accept or decline a proposal, **turn a ticket's own-workflow switch on or off (a person's token only)** |
| **Decisions** | *(adds nothing)* | answer a question, approve or reject a transition, move a ticket to any step |
| **Documents** | every document, every version, raw bytes | a new version; files attached with any write the token may make; withdrawing an attachment |
| **Pages** | a ticket's pages and their data | put and delete keys |
| **Build copies** | list, look into and download | clear them |
| **Milestones** | list | create, edit, mark current, close, reopen, order |
| **Schedules** | list | dismiss an alert; on a person's token, switch a schedule on or off |

Decisions is apart from Tickets because approving and jumping can merge to the default branch, and a
script that files tickets should not be able to. **Anything that moves a ticket to another step is
Decisions *write*, whichever door it comes by**: `transition`, and a hand-back whose `to` is not the
step the ticket rests in (it continues with the same `Engine.choose/3`), which `Operator.hand_back/3`
asks for in addition to Tickets *write* and the engine asks again under the ticket's lock
(`:allow_move`). Handing back to where the ticket rests, or taking over, is Tickets *write* alone.

**Documents *none* does not hide a reviewed ticket's documents.** The review (`GET …/review`, MCP
`get_change`) is Tickets *read* (the table's row says "the review") and returns each document's
content; Documents
*read* is what opens a document by name and its versions.

### The baseline

Every token has, whatever its areas: `GET /me`, `GET /projects`, `GET /projects/:project`,
`GET /tickets` (number, title, type, step and status only, without Tickets *read*) and the MCP
tools `whoami`, `list_projects`, `get_project`, `list_tickets`. Nothing else is readable without an
area.

### What a person's token adds, and what no token does

- `GET /queue` — Tickets *read*, holding only items of projects and tickets the token reaches, and
  **no conversation items** (no token reaches conversations).
- Switching a schedule on or off — Schedules *write*, and only where the person is a project admin.
- Withdrawing an attachment — Documents *write*, the attacher's or a project admin's rule applied to
  the person.
- `POST /projects` — the separate **Register projects**, offered only to a person's token that
  reaches every project.
- Turning a ticket's own-workflow switch on or off, `POST /tickets/:project/:number/workflow-edits`, and
  asking for it on at admission — Tickets *write* on the ticket, with the token's reach checked as for
  every Tickets write (`own-workflow.md`, ticket 108). **Only a person turns it**: a job's token, a
  granted one included, is refused whatever it was granted (it is the person's authority lent to one job,
  not a person's token), a project's token is refused (`Guard.person_id/1` is nil), and MCP has no tool for it.
  A turn is recorded as *the person via the token*.

A project's token does none of the five. **No token reaches** settings, members, secrets, mirrors,
credentials, workers, conversations or other tokens: there is no route.

### The route table

`test/support/token_routes.ex` is this table as code and the suite's independent expectation: each
`/api/v1` route has `{area, level}`, `:baseline` or `:register_projects`, plus `person: true`
(refused to a project's token) and `whole_project: true` (a project-wide thing; a ticket token does
not reach it). A route missing from it fails the suite. Each MCP tool carries the same need as its
API twin and a test says so.

## Reach

- **Every project** — every project the owner is a member of *now*, including ones joined after issue.
- **Chosen projects** — those of them the owner is a member of now; one the owner has left counts for
  nothing and is drawn *a project you are no longer in*.
- **Project** — a project's token reaches its project.
- **Chosen tickets** — built, enforced and tested at every door, **issued by nothing** (no form, no
  host command, no API): ticket 109 hands a worker job its own token and a grant instead
  (§ A job's access), so this reach stays unused. A person's may name tickets of
  several of their projects; a project's, tickets of its own. It sees those tickets and the baseline
  list of the projects they are in; project-wide things (opening a ticket, proposals, milestones,
  schedules, other tickets in the list) answer as if they did not exist. A done or cancelled chosen
  ticket stays readable; what it refuses, the token is refused.

**Outside the reach is a 404** with the body of a thing that does not exist, and lists leave it out.
A refusal for lack of an area is a 403 before anything is looked up.

### Never more than the owner

Checked on **every use**, never cached past the request. A person's token passes the guard a human
write passes, as that person, and also needs the area: an area held on a project where the person
cannot do the thing is refused as the person would be; removed from a project, the token loses it
at once; a suspended or deleted person's tokens are refused at every door at once (the same 401).
A project's token is a member and never more: no `:manage`.

## The one guard

`Forge.Tokens.Guard` is the only code that answers a token's area or reach. It is asked in three
places: **the route** (`ForgeWeb.Plugs.ApiAccess` and MCP's `call`, by area, before any lookup),
**the reach** (`ForgeWeb.Api.Reach`, over it), and **the operation** (`Forge.Operator`'s `allow`,
which names each function's need, and again inside the engine's `allow:` callbacks), so a route and
the operation behind it cannot disagree. Git asks it too (`Forge.Git.Tokens.authorise/3`).

- `area(token, need)` — pure; `:ok` or `{:error, {:forbidden, need}}`.
- `projects/1`, `project?/2`, `whole_project?/2`, `ticket?/2` — reach, read from the database each
  call.
- `permit(token, target, need, capability)` — area, then reach, then the capability: a person's
  through the person's own `Scope`, a project's `:use` only.
- `git_access(token, project)` — the token's effective git access in a project, below.
- `person_id(token)` — the one answer to *which person does this token act as*: the owner for a
  person's token, the granter (while active) for a job's token with a grant, and nil otherwise.
  § A job's access says why every site that once read `owner_id` for this asks it.

Each of the first four has an explicit clause for a job's token (§ A job's access).

MCP's tool list shows only what the token may call; that is a courtesy, not the guard — a call to a
tool not listed is refused as an API call outside the areas is.

An area refusal says what was missing: `403 {"error": {"reason": "forbidden", "detail": "this token
needs tickets: write", "need": "tickets: write"}}`, and the MCP tool error says the same.

## Git

A person's token's git access applies in each project it reaches, never beyond the person's role:

- *reader* reads every project it reaches;
- *branch* (one ticket's branch, `ref`) writes that branch only, and is a reader in the other
  projects it reaches. On You it names a ticket of a project in reach;
- *developer* acts as any open ticket's branch, in every project it reaches;
- *admin* also fast-forwards the default branch **only where the person is a project admin**;
  elsewhere it is *developer*.

`git-hosting.md` § The default-branch token still holds in this form: the default branch moves only
on a token issued so, **or on a job's token that a project admin granted *admin***
(§ A job's access), and on nothing else. A push is recorded as the person via the token, and a job's
as the granter via the job.

**A ticket token's git is read-only**: it reads its tickets' branches and the default branch, and
**never writes**. It is issued with git *nothing* or *reader* (`Forge.Git.Token`'s changeset refuses
*branch*, *developer* and *admin* for it), and `Forge.Tokens.Guard.git_access/2` caps a row that got
past the changeset at *reader*, so `allowed_refs/2` is empty and the git door answers a write with the
same 401 as an unknown secret. The read is held by what `git http-backend` does, in `Forge.Git.Http`:

- `GIT_CONFIG_COUNT` entries set `transfer.hideRefs` to `refs` (git matches a hide pattern as a
  prefix ending at a `/` or the end of the name, so `refs/` would match nothing), then un-hide with
  `!refs/heads/<default>` and `!refs/heads/<branch>` of each chosen ticket, closed ones too (the last
  matching pattern wins), so the other branches are not advertised;
- `uploadpack.allowTipSHA1InWant`, `allowReachableSHA1InWant` and `allowAnySHA1InWant` are `false`;
- `GIT_PROTOCOL` and `HTTP_GIT_PROTOCOL` are not passed (the latter is cleared for **every** token),
  which forces protocol v0. Protocol v2 serves any object it is asked for, hidden or not, while v0
  over HTTP refuses a want that is not reachable from a ref that is not hidden. A commit that is an
  ancestor of the default branch or of a chosen ticket's branch is therefore still fetchable: that
  is reachable history, not a hidden branch.

**Why not a push.** Hiding refs holds a read, and has held under attack in every round of review. It
does not hold a write: `receive-pack` completes a pack against any object the repository holds,
hidden branches included, and accepts a commit whose parent or tree is such an object, so a fetch of
the pushed branch then serves it. The review of ticket 96 found three shapes in turn (a commit whose
tree is a hidden branch's, a commit built on one that a rewritten branch no longer names, and a thin
pack whose delta base is a hidden object that `index-pack --fix-thin` completes into the quarantine),
and each check made after `receive-pack` had resolved the pack closed one and left the next. The
refinement's own rule (Decision 18) is that where git cannot be made to hold, a ticket token opens no
more git than it can hold; so a ticket token has no write, and **`git_token_reach_test.exs` pushes a
hand-built commit and a real clone's commit with one and sees both refused**. A later ticket that
issues ticket tokens and wants them to push has to constrain what `receive-pack` may resolve against
(for instance, a namespace of its own for what a ticket token may push on, which no other ref's
objects are reachable from), not inspect what it resolved.

**Git LFS refuses a ticket token**: an object id reaches across branches, and the later ticket that
issues one decides what it gets.

## Who did it

An act through a person's token is recorded as **the person via the token**: the actor is
`{:user, id, {:via, token_id, name}}`, the event's actor carries `"via" => %{"id", "name"}`, and a
row with an author pair (`user_id` / `token_id`) gains `via_token_id`. Activity, the job page and the
review draw *Ana · via token ci-reader*. A project's token is recorded as before, *API · name*.
Past events are not rewritten.

## A job's access (ticket 109)

An agent job and a conversation read their project through forge's MCP server (`api-and-ui.md`
§ MCP) and may ask for more. **What they read is a token** and not a folder; this section is what
that token is, and replaces the folder of `archive.md`.

**The credential.** It is the job's own per-job token, `$FORGE_GIT_TOKEN`, the one it already holds
(`git-hosting.md` § The per-job token): minted per run, hashed at rest, in the job's environment
and never in argv or its spec, revoked when the run ends. The worker also gives it to the MCP
configuration of the harness it starts (`worker-channel.md` § Protocol 21): for Claude Code a file in
the job's home, mode 0600, which no one reads who could not read the environment; for Codex the name
of the environment variable and no secret. **Nothing is added to what a job holds**; the token now also
opens MCP and the JSON API, and so a download address a tool returns works with it. A **command
job's** token stays as it is: git for its branch, never MCP and never the API. The row is not
changed: no areas, no owner, and the changeset rule that a job's token never opens the API is a rule
about the row. `Forge.Git.Tokens.authenticate/2` (API and MCP) and `authorise/3` (git) accept a live
token of an agent job or a conversation, and load, on every request, the job and its grant in force
into two virtual fields of the token, `job` and `grant`, each `:unloaded` until loaded. **`Guard`
raises on an unloaded job token**, so that a door that forgot to load them fails in a test and does
not grant the default. `Access.can?/2`'s comment and the changeset's say that what a job may do is
worked out by the guard.

**The default.** With no grant, a job's token reaches **its own project, read only**: *read* on
every area that offers it (Tickets, Documents, Pages, Build copies, Milestones, Schedules), Decisions
*none*, no write, and git for its own branch and its own `refs/forge/kept/<job>`. A call outside
that is refused as any token's is: a 403 naming the need before anything is looked up, a 404 outside
the reach, the same 404 as for a project that does not exist. Writes still go through `out/` and
`transition.json`, checked by the engine. Through this a job reads, for every ticket of its project,
every document and file in every version, the people's attached files, each page's data and the job
ledger (`archive.md`), and `search_documents` finds text across the documents it can read.

**It begins and ends with the job.** A grant is in force, and a request is open, only while the job
is **live** (`Forge.Grants.live?/1`): a workflow job is live from the moment it has started until it
is in a terminal status; a conversation from the moment it has started until it is closed or
accepted. **An idle conversation stays live**, so a reopened one keeps its credential and its grant.
Nothing is rewritten when a job ends: the queue, the Access section and the guard all ask
`live?/1`, so no way for a job to end can be missed, and the credential ends in any case because the
token is revoked at every run's end. A later job of the same ticket starts again from the default.

### Asking for more

`request_access` is an MCP tool for a job's token alone (need `:job`; no other token lists it, and
it has no API twin). It takes **what** — any areas at any level, any reach (other projects, chosen
tickets, every project of whoever grants it), any git access up to *admin*, and Decisions *write* on
the job's own ticket — and **why**, which is required. The bounds: a reason is 1 to 2000 characters,
at most 20 project names of at most 100 characters each, at most 50 ticket names, a comment at most
2000. **Anything over a bound is refused to the agent as `bad_request` and never cut.** Names are
stored as the agent wrote them and never resolved for it, so a request cannot be used to ask which
projects exist.

- **One open request** per job or conversation; asking again replaces it (the earlier one is
  recorded as replaced).
- **Asking parks the job.** The tool answers, and then the platform ends the run, with messages
  the worker already understands (`worker-channel.md` § Protocol 21): a workflow job is sent `cancel`
  and reports `hibernated`, with its work pushed and its session kept; a conversation's turn is
  interrupted. **The platform's rule decides the outcome, not the race:** a workflow job whose run
  ends, however it is reported (`hibernated`, `complete`, or requeued after a lost machine), while a
  request of its own is open goes to `waiting`, its outputs from that run are not read, and its
  token is revoked. An open request takes precedence over an `invoke.json` written in the same run:
  those invocations are dropped and the continuation says to invoke again. **The request need not
  still be open**: a person who decided it before the worker's `hibernated` report arrived resumed
  nothing (the job was still running), and the report is still the run's stop for its request — the
  session, the turns and the spend are recorded and the job goes back to the queue, told the
  decision. A run is that stop when an `access.requested` follows its `job.started` in the job's
  events.
- **A request nobody decides keeps the job parked**, as a blocking question does. A job that is
  cancelled, or ends otherwise, closes its open request.
- **It resumes** on the same session when it has no open request and no open blocking question,
  so answering questions never resumes a job still waiting for access, nor the reverse. Its
  manifest says how the request was decided: granted or refused, what was granted, and the
  decider's comment, quoted as data (`job-prompt.md` § Asking for access). **The decision is told to
  the first run that gets going and marked on the request** (`access_requests.told_run_id`, set once
  the assignment has gone out): a run taken back with no report — its machine lost, never reached,
  a pause, a session the harness refused, a usage limit — lets go of it, so the next is told again, which is
  harmless where a decision lost is not. A conversation is told by a notice that starts a turn
  (`conversations.md`).

### Granting

- **Who may decide.** Any person who could do what is granted themselves. The decider may change
  what was asked, in either direction, **but never past what they may do**: every chosen project is
  one they are a member of, an area at a level only where they hold that right in it, git *admin*
  only where they are a project admin, Decisions only where they may decide. A refusal is in words
  naming what they may not grant, and nothing is granted. It never says whether a project exists:
  **a requested project the decider is not in is listed by the name the agent wrote and *you cannot
  grant this*, in the same words whether it exists or not.**
- **Unasked, too.** Any person may grant a running or parked job, or an open conversation, access
  nobody asked for, by the same form. A job that has not started cannot be granted anything. **Any
  grant made while a request is open decides that request**, as asked or as changed, and resumes the
  job; otherwise granting from the job page would leave it parked.
- **Reach and git of a grant.** A grant's reach is *its own project*, *chosen projects* or *every
  project of its granter* (read at each use). The form offers project reach only; a request that
  names tickets is drawn in words and marked *asked:* on the reach row, and is granted as projects
  or not at all. **A grant has no ticket reach**, and the rules for a *chosen tickets* token above
  are untouched. Its git is *reader*, *branch* (one ticket of a project in its reach), *developer*
  or *admin*, **applied to the job's git credential as well**.
- **One grant at a time.** A new grant replaces the one in force, which ends as *replaced*, so a job
  always acts for one person. A grant is not an addition to the default: **a grant replaces it.**
  With one in force the token holds what the grant says, checked through its granter, and nothing
  else through MCP and the API; git is the one exception, where the job's own ref and its kept ref
  are always the job's to write and the grant's git is added to them. **One consequence, said to the
  person on the Access section too:** if the granter leaves the job's own project, the job loses its
  reads there as well, until someone changes the grant or withdraws it. **That granter can still
  withdraw it** — the one press that resolves the job without standing in its project
  (`Grants.visible_job/3`, `withdrawing: true`); opening the sheet, granting and refusing do not.
- **Applies at once.** A grant to a running job or an open conversation is in force on its next
  request, with no restart; one made to a parked job is there when it resumes.
- **Checked on every use, against the granter.** The token acts as the granter, as a person's token
  acts as its owner: a request is allowed only when the area the grant gives *and* the granter's
  own right to do the thing both say so, now. A granter removed from a project, demoted or suspended
  takes the job's right with them at once, and a deleted person's grants are gone (`granter_id` is
  deleted with the person; the events keep the record). **A grant never exceeds its granter.**
  *Decisions write on the job's own ticket* lets the job approve its own pending transition, which
  is recorded as the granter, via the job; it was chosen knowingly.
- **Withdrawn at once** by the person who granted it or by an admin of the job's project
  (`:manage`); the next use is refused. A member who is neither may *change* the grant, which
  replaces it, and that is the one way another person takes it over.
- **No token reaches any of this.** Granting, refusing and withdrawing take a `%User{}`, as issuing
  a token does: no route and no tool is made for them, and `request_access` is the job's half only.

### Who did it, and what is kept

An act through a grant is recorded as **the granter via the job**: the actor is
`{:user, granter_id, {:via_job, token_id, job_id, words}}`, where `words` is `implementing #2` or,
for a conversation, `this chat`; its event carries `"via" => %{"id", "name", "job_id"}`; and a row
with an author pair records `via_token_id` as the job token's id, a real `git_tokens` row (a
foreign key that restricts, so the sweep of expired tokens never deletes one a row names). Activity,
the job page and the review draw *Ana · via implementing #2*, as a person's token reads *via token
ci-reader*. A push is the granter via the job for any ref but the job's own, which is the job's.

`access.requested`, `access.granted` (what it covers; *as it asked*, *changed from what it asked* or
*unasked*; which request; what it replaced), `access.refused` (with the comment) and
`access.withdrawn` are lifecycle events, kept for good, with their actor, and carry ids and words:
**never the token's secret, which is in no request, grant, event, manifest, MCP answer or page.**
Every value a job or a person typed into them, the reason, a project name and a comment, is drawn as
text and never as markup.

### The guard's clauses

`Guard` has job clauses for `area/2`, `projects/1`, `capability/3` and `git_access/2`, and a need
`:job` that only a job's token holds. `person_id/1` is what every site that read `owner_id` to mean
*the person this acts as* asks instead (`Actor.of/1`, `Operator.person_of/1`, the counters, the
page writer, `ApiAccess`'s person need, `Scope.for_token/1`, `Git.Http.pusher/1` and `whoami`); the
route table and MCP's tool list are the guard's, so a job's token needs what a person's does and no
tool is added to it that its areas do not allow.

## Expiry, revoke, issue

Expiry is chosen at issue, by either owner: 1 to 365 days, or *never* (drawn in warning). An expired
or revoked token is refused by every door with the same 401 as an unknown one — as is every other
refusal to authenticate (a command job's token, a job's token once its job ends, a suspended owner).

A person issues, lists and revokes only their own tokens (a node admin sees none); a project's
tokens are issued, listed and revoked by that project's admins (`:manage`), on project settings
only. **A token issues, lists and revokes no token**: those operations take a `%User{}` and no API
route reaches them. A password change **revokes** a person's tokens, as `deploy.md` says it ends
their sessions; so does the confirmation of an account that was not yet confirmed, which runs the same
function (`Accounts.update_user_and_delete_all_tokens/1`) and ends the tokens that person owns. `token.issued` and `token.revoked` events carry areas, reach and expiry, never the
secret.

`mix forge.token EMAIL --name NAME` issues the person's own token reaching every project, writing
all seven areas, with Register projects, git *nothing* and no expiry (what the user token did).
`mix forge.token.list` and `.revoke` list and revoke a person's tokens, a revoke keeping the row.
`mix forge.git.token` keeps its flags; `--api read|write` maps as below. `Forge.Release` keeps
minting what it mints.

## Existing tokens, converted

Migration `fine_grained_tokens` (a breaking change):

- a project token with API *read* has *read* on the six areas that offer it and Decisions *none*;
  with API *write*, *write* on all seven; with API *none*, no area. Git, name, issuer, expiry and last
  use unchanged;
- every `users_tokens` row of context `api` becomes an owner's token with the same hash, reaching
  every project, writing all seven areas, Register projects on, git *nothing*, no expiry, no issuer;
  its name is the old `sent_to`, or *earlier token* where that was empty. The old rows are deleted.

`Forge.Tokens.Areas.from_api_access/1` is the same mapping for new tokens, used by `mix
forge.git.token --api` and the `api:` shorthand of `Forge.Git.Tokens.issue/2`. The migration writes the
same JSON in SQL and `fine_grained_tokens_migration_test.exs` states the expected areas itself.

## Decisions made here

- The table and the context keep their `git` names.
- The queue through a token has no conversation items.
- `GET /tickets` without Tickets read returns the baseline fields only.
- A ticket token gets no LFS, and no write: its git is read-only.
- On You, *one ticket's branch* picks a ticket of a project in reach.
- On You, the clone URL is a pattern, `…/git/PROJECT.git`, with the project's name to put in.
- A token made on the host has no issuer; its row says *issued on the host*.
- A job's token opens MCP and the API; a grant replaces its default, is the granter's authority lent
  to one job, and ends with the job (§ A job's access).

## Not built

Project admins seeing or revoking their members' tokens; any way to issue a ticket token (ticket 109
answered *handing a ticket token to a worker job* with a grant instead); a grant that carries over
to a job's successors, a grant with a ticket reach, a workflow that gives a step access in advance,
and a request or a grant for a command job; a node-wide token policy; a warning before expiry; per-token address or
rate limits; IdP-issued JWTs.

## Not verified here

No real client has used a person's token through a proxy, MCP in a real agent with a trimmed tool
list, a phone issuing one, or a ticket token's hidden refs with a real `git` of another version than
the devshell's.

Ticket 109's: a real Claude Code reading the `--mcp-config` file and calling an HTTP server with that
header; the pinned Codex's `bearer_token_env_var` (Codex has never run against OpenAI here) and
whether its `approvalPolicy: never` lets MCP calls through; a real job stopped right after the
`request_access` call resuming cleanly with `--resume`; a model seeing an `image` block; and a
proxy's limits on `/mcp` and `/api/v1` under a job's bursts.
