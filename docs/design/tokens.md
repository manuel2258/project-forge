# Tokens

The standard for what a bearer may do at forge's doors (ticket 96). **One kind of token**, GitHub
style: whoever issues it chooses its **owner** (a person, or a project), its **reach** (which
projects or tickets), what it may do in each of seven **API areas**, and what it may do in **git**.
It replaces the *user token* (`mix forge.token`, which was its user in every project, for ever) and
the *project token* (two coarse permissions, one project). A job's own token is **not** one of these.

Read with `identity.md` (who a person is and what a guard is), `git-hosting.md` (the git door and
branch discipline) and `api-and-ui.md` (§ JSON API, § MCP). Those point here and do not restate it.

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
| `issued_by_id`, `last_used_at`, `last_used_via` | who issued it; when and through `git`, `api`, `mcp` or `archive` |
| `revoked_at` | a revoke keeps the row |

The secret is 32 random bytes shown once; only its sha256 is kept. It opens the JSON API and MCP as
a bearer and git as the Basic password. **A token cannot be changed after issue**: to change what it
may do, revoke it and issue another, so a row says what the token could do for its whole life.
A token that allows nothing — every area `none`, git `none`, Register projects off — is refused at
issue; the baseline does not count.

A job's token (`job_id` set) has no owner, always expires, opens git for its branch and **never**
the API, MCP or this note's guard (`authenticate/2` refuses it as it refuses an unknown secret).

## The areas

Each is *none*, *read* or *write*; write includes read.

| area | read | write |
|---|---|---|
| **Tickets** | a ticket, its timeline, jobs and command logs, the review, proposals, the queue | open a ticket, hold, release, stop, run again, extend, cancel, restore, retitle, milestone of a ticket, move in the order, take over, hand back, keep work, accept or decline a proposal |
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

A project's token does none of the four. **No token reaches** settings, members, secrets, mirrors,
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
  host command, no API): a later ticket will hand one to a worker job. A person's may name tickets of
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

`git-hosting.md` § The default-branch token still holds: the default branch moves only on a token
issued so, and no credential a job holds can move it. A push is recorded as the person via the token.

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

## Expiry, revoke, issue

Expiry is chosen at issue, by either owner: 1 to 365 days, or *never* (drawn in warning). An expired
or revoked token is refused by every door with the same 401 as an unknown one — as is every other
refusal to authenticate (a job's token, a suspended owner).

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

## Not built

Project admins seeing or revoking their members' tokens; handing a ticket token to a worker job; any
way to issue a ticket token; a node-wide token policy; a warning before expiry; per-token address or
rate limits; IdP-issued JWTs.

## Not verified here

No real client has used a person's token through a proxy, MCP in a real agent with a trimmed tool
list, a phone issuing one, or a ticket token's hidden refs with a real `git` of another version than
the devshell's.
