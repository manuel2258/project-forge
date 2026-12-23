# Git hosting

Scope: how the platform serves, guards and mirrors the repositories it owns, and how a ticket's
branch becomes a commit on the default branch. This note is the standard for milestone 4 — code
follows it, and a change of mind updates it first.

The governing idea, from `vision.md`: the platform hosts its own repositories so merge approval is
a state in the machine rather than a link to somewhere else, hooks enforce the branch discipline
mechanically rather than by convention, and a repository is never on only one machine.

## What is served

One scope, `/git/<project>.git/...`, served **before the router** from the endpoint. It takes
HTTP Basic with a per-job token, not the operator session and not the API bearer, so neither
router pipeline fits it; and the request body is a packfile that has to reach `git http-backend`
unread, which is not what a pipeline ending in `Plug.Parsers` is for.

Exactly four requests answer to git itself, and four more answer for Git LFS. Everything else is `404`:

| Request | Service | Needs |
|---|---|---|
| `GET /git/<p>.git/info/refs?service=git-upload-pack` | advertise for fetch | read |
| `GET /git/<p>.git/info/refs?service=git-receive-pack` | advertise for push | write |
| `POST /git/<p>.git/git-upload-pack` | fetch | read |
| `POST /git/<p>.git/git-receive-pack` | push | write |
| `POST /git/<p>.git/info/lfs/objects/batch` | LFS batch (`download`, or `upload`) | read; write for an upload |
| `GET /git/<p>.git/info/lfs/objects/<oid>` | LFS download | read |
| `PUT /git/<p>.git/info/lfs/objects/<oid>?size=<n>` | LFS upload | write |
| `* /git/<p>.git/info/lfs/locks…` | LFS locking | read, then `501` |

Anything else under `info/lfs` is `404` — a `GET` or `PUT` of `objects/batch` included, which is not an oid. The LFS paths name a capability like the four above and
are checked in the same place with the same token (§ Git LFS).

**The dumb protocol is not served.** No `/objects/...`, no `/HEAD`, no `/objects/info/packs`.
Those paths let a reader walk loose objects without ever naming a service, which is a bypass of
the one place capability is checked. A client that cannot speak the smart protocol is a client
from before 2010.

`PATH_INFO` is assembled from the *resolved project's* repository basename plus one of the four
tails above — never from the raw request — so `GIT_PROJECT_ROOT` cannot be traversed to a sibling
repository.

## How a repository comes into being

`Forge.Projects.register/2` reserves the name in the database **before** it touches the
filesystem. The `unique_constraint` on `name` is the authority on who owns a repository path, so
a registration for a name that already exists fails at the insert and the git steps — `init_bare`,
the hooks, `symbolic-ref HEAD`, the initial commit — never run. Without this ordering a second
caller, a member of nothing, could register an existing project's name and, before the uniqueness
check rejected them, rewrite that project's `HEAD` and `forge.defaultBranch` (desyncing the
default-branch guard § The per-job token depends on) and leave its clones empty. The guard is the
**name, not the directory**: a directory that already exists is imported as is (push first, then
register), which is why the check cannot simply refuse a pre-existing path. The git work runs last
and inside the transaction, so a failure rolls the row back and removes only a directory this
registration created — never an imported one.

`default_branch` is validated on the way in (`Forge.Projects.Project.changeset/2`), because it
reaches `git config forge.defaultBranch`, `symbolic-ref HEAD` and the pre-receive hook: an
unvalidated value such as `-rf`, `../evil` or one with a space either poisons the repository or
fails deep inside git as a 500.

## Why `git http-backend`

`git http-backend` is the smart protocol. Reimplementing `upload-pack` and `receive-pack` in
Elixir would mean owning protocol v2 negotiation, the ref advertisement, shallow and partial
clones, and `GIT_PROTOCOL` capability strings — the surface that fails subtly and late. The CGI
program is what every other self-hosted forge wraps, and it is one `System.cmd/3`.

### Talking to a CGI program from the BEAM

Erlang ports cannot half-close stdin and `System.cmd/3` offers no stdin at all, so a child that
reads its request body from stdin would block forever. All three of the child's streams are
therefore files:

```
sh -c 'exec git http-backend <"$1" >"$2" 2>"$3"' forge-git IN OUT ERR
```

The request body is streamed into `IN` a megabyte at a time with `Plug.Conn.read_body/2`, so a
push of any size costs a bounded amount of memory. The response is read back out of `OUT` with
`Plug.Conn.send_file/5` at the offset where the CGI headers end, so a clone's packfile goes
kernel → file → socket and never becomes a binary on the heap.

**Known limit:** the whole response is produced before the first byte reaches the client, so
there is no sideband progress during a clone. On a PoC that runs on one machine this is invisible.
The fix, when it stops being invisible, is a `Port` with `CONTENT_LENGTH` set — the child then
reads exactly N bytes and never waits for EOF — at the cost of incremental CGI-header parsing,
backpressure and client-disconnect handling on the stream. That is an upgrade, not a rewrite.

### The environment, and the one dangerous default

`System.cmd/3`'s `:env` **merges with the BEAM's own environment rather than replacing it**. The
platform process sets `FORGE_INTERNAL=1` when it performs a merge, makes a release's tag or
brings a ticket's branch up to date (`Forge.Git.push_internal/3`), and that variable is what the `pre-receive` hook accepts as
authority to write the default branch and to create a tag. If it leaked into a CGI child it
would let any client with a job token rewrite the default branch and create tags. Every `FORGE_*`
variable the wrapper does not set is therefore passed explicitly as `nil`, which removes it.
That is the single highest-consequence line in this note, and it has a test of its own.

What the wrapper does set:

| Variable | Value |
|---|---|
| `GIT_PROJECT_ROOT` | the repository's parent directory |
| `PATH_INFO` | `/<repo basename>/<whitelisted tail>` |
| `GIT_HTTP_EXPORT_ALL` | `1` — forge authorises, so no `git-daemon-export-ok` files |
| `REQUEST_METHOD`, `QUERY_STRING`, `CONTENT_TYPE`, `CONTENT_LENGTH` | from the request |
| `HTTP_CONTENT_ENCODING` | required: clients gzip upload-pack bodies, and `http-backend` inflates only when it sees this |
| `GIT_PROTOCOL` | required: without it every v2 client silently degrades to v0. **Not set for a ticket token** (`tokens.md` § Git): v2 serves any object it is asked for. `HTTP_GIT_PROTOCOL` is cleared for every token |
| `REMOTE_USER` | `forge-job-<job id>`; becomes the reflog identity |
| `REMOTE_ADDR`, `SERVER_PROTOCOL`, `GATEWAY_INTERFACE`, `SERVER_SOFTWARE` | CGI hygiene |
| `FORGE_ALLOWED_REFS` | the refs this credential may write, space-separated, e.g. `refs/heads/ticket/12` (a developer's is every open ticket's branch) |
| `FORGE_NO_REWRITE` | `1` for a token whose **effective** access **in this project** is developer or admin (a person's *admin* is a developer where they are not a project admin; a job's effective access is its grant's, `tokens.md` § A job's access), which may not rewrite any branch except those in `FORGE_REWRITABLE_REFS`; otherwise unset |
| `FORGE_REWRITABLE_REFS` | the refs a token under `FORGE_NO_REWRITE` may still rewrite: a job's own ticket branch, so that a job holding a *developer* grant can still squash its own work (ticket 109); otherwise unset |
| `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n`, `GIT_CONFIG_VALUE_n` | only for a ticket token: `transfer.hideRefs` `refs`, then `!refs/heads/<default>` and `!refs/heads/<branch>` for each chosen ticket (a ticket token's git is read-only, so only upload-pack serves it), and `uploadpack.allow{Tip,Reachable,Any}SHA1InWant=false` |
| `FORGE_WORKFLOW_FIXED_REF`, `FORGE_REFUSAL_FILE` | only for a `git-receive-pack` POST made with a job's token to its own project, when its ticket's own-workflow switch is off (ticket 108): `refs/heads/ticket/<n>`, and where the hook writes the paths it refused. Both are in `@cleared`, so nothing on the network sets them |
| `FORGE_TOKEN_ID`, `FORGE_TICKET_ID`, `FORGE_PROJECT` | identity for the hook's messages |
| `FORGE_INTERNAL` | **`nil`**, always |

`git http-backend` execs `receive-pack`, which execs the hooks, and custom environment variables
propagate untouched. This is convention rather than a documented contract, but it is the
mechanism GitLab uses for `GL_ID` and Gitea for `GITEA_PUSHER_*`, and it has been stable for as
long as either has existed.

## The per-job token

A git token is not a user token. It has no user, its scope is a ref rather than an account, and
its lifetime is a job rather than "until revoked" — so it is its own table, `git_tokens`, and only
the mechanics are borrowed from `Forge.Accounts.UserToken`: 32 random bytes, handed out once as
url-safe base64, stored as a sha256 hash, looked up by hash so no secret is ever string-compared.

- **Scope.** A project, a git access (a job's is `reader` or `branch`), and for a `branch` token exactly one ref:
  `refs/heads/ticket/<n>` for a ticket's job, `refs/heads/chat/<uuid>` for a conversation, or the
  project's own default branch for the token an operator mints by hand (§ Issuing a token). A job
  is never issued the third.
- **More than git.** The same token, held by an agent job or a conversation, opens forge's MCP
  server and the JSON API as well (ticket 109, `tokens.md` § A job's access): by default its own
  project, read only, and more where a person granted it. It no longer opens a folder (the archive of
  `archive.md` is retired). `Forge.Git.Tokens.authorise_job/1`, which `/job/pages` asks, accepts a live
  token that carries a `job_id` and touches `:pages`. A command job's token opens git for its branch
  and nothing else.
- **Lifetime.** Absolute `expires_at`, the job's time limit (`Forge.Jobs.timeout_ms/1`) plus a margin. Absolute rather than
  computed from `inserted_at`, because a waiting job may legitimately need a longer one.
- **Issuance.** `Forge.Jobs.assign/2`, immediately before the job is handed to a worker — the
  single choke point every invocation passes. This was `start/1` while the platform ran jobs in
  its own BEAM; milestone 3 moved them to a worker and the choke point moved with them, which is
  the whole of what changed here (`docs/design/worker-tier.md` § Git).
- **Delivery.** In the assignment, and from there into the job's process environment as
  `FORGE_GIT_TOKEN`, through the runner's `{:secret, _}` path, so it reaches the process's
  environment and never argv, and not the transient unit's environment either: it is in a file the
  unit is handed with `LoadCredential=` and the process loads itself (`worker-tier.md` § The job
  slice). **It is never written into the job's `spec`**, which is stored on
  the row forever. The worker holds it for the length of the job and dies with it.
- **Revocation.** When the job finishes or fails, and when it is requeued because its worker was
  lost, retired or rejoined without it (`Jobs.requeue/2`) — the next run is issued its own, and
  the old one would otherwise outlive a partitioned machine by the job's whole time limit. A
  waiting job keeps its token; a resumed one is issued a fresh one. **A job parked because it asked
  for access** (ticket 109) is the exception: the run that asked has ended, so its token is revoked
  with it and the resumed run is issued its own (`tokens.md` § A job's access). Rows are kept rather than deleted: they are the audit trail. (A job's token logs no event of its
  own; `token.issued` and `token.revoked` are logged for the tokens a person issues and revokes.)

The username in the Basic credential is ignored; the convention is `forge:<token>` so the URL form
`http://forge:TOKEN@host/git/project.git` works with no credential helper.

## Hooks

Two generated scripts in every bare repository, rewritten at boot so an upgrade to a hook takes
effect on repositories that already exist. A generated file that is only ever written at creation
time is a landmine.

**Per-request facts travel in the environment; per-repository facts live in `git config`.** That
split is the rule and it is load-bearing. The allowed ref is per-request, so it cannot come from
config. The mirror must fire for a push the CGI never mediated — the platform's own merge — so it
cannot come from the environment. Repository config, under `forge.*`:

- `forge.defaultBranch` — explicit, though `HEAD` implies it.
- `forge.mirror.<name>.url` — where one mirror pushes. `<name>` is `[a-z0-9-]+`, so the key path
  can never be ambiguous about where the name ends.
- `forge.mirror.<name>.refs` — a glob, default `refs/heads/<default>` **and** `refs/tags/v*`, the
  release tags (§ `pre-receive`). A mirror with a pattern of its own carries what that matches.
- `forge.mirror.<name>.user` — the username half of the credential, optional.
- `forge.mirror.<name>.lastStatus`, `.lastAt`, `.lastError`, `.lastOkAt` — written by the hook
  after every attempt, read by the pages that say whether the off-node copy is current.

**The token is deliberately not in that list**, and neither is a URL carrying one. See § What a
mirror URL may be.

There is deliberately **no `mirror_url` column on `projects`**: a column would be a second source
of truth that the hook, which is the enforcement point, cannot read.

**The migration from the old scalar runs at the same boot that rewrites the hooks.**
`Forge.Git.Hooks.install/2` is that one moment every repository passes, upgraded or not, so it is
where a pre-named-mirror repository's single `forge.mirror` (and `forge.mirrorRefs`) scalar is
converted into the named mirror `default`, then unset. It does nothing once any named mirror
exists — including a repository migrated by an earlier boot — so the conversion runs exactly
once per repository. **The URL is carried over even when the new rules would refuse it**, an
`ssh://` or `git@host:` remote from before mirrors spoke only https being the case that matters:
dropping it would make the mirror silently vanish, while keeping it lets the hook attempt the
push, fail, and write `lastStatus`/`lastError` the way any other refused URL does — so an
operator sees a mirror that stopped working rather than a mirror that was never there.

### `pre-receive` — the branch discipline

- A ref is never deleted.
- **A tag is written by the platform and no one else.** `refs/tags/*` is admitted only with
  `FORGE_INTERNAL=1`, only when it is created (`old` is the zero id: a tag is never moved), and only
  when the commit it peels to (`$new^{commit}`, the tag may be annotated) is in the default
  branch's history. Every token, a job's and an admin's included, is refused a tag, as it always
  was: the CGI strips `FORGE_INTERNAL` from every request, so nothing on the network reaches the
  clause. The platform makes release tags this way (`ticket-types.md` § The record, the tag, the
  history).
- Otherwise only branches are written.
- The default branch is written only with authority over it, and only fast-forward. Authority is
  either `FORGE_INTERNAL=1`, which the platform's own pushes set (the merge, a release's tag, an update step's
write to `ticket/<n>`) and the CGI strips from every
  request it serves, or a credential whose `FORGE_ALLOWED_REFS` (space-separated; the list
  `Tokens.allowed_refs/2` computes) names it — an *admin* project token or an old default-branch
  token, which only an operator can mint, **or a job's token granted *admin* by a project admin**
  (§ The default-branch token). So the default branch is fast-forward-only by construction, and no
  credential a job holds can move it *unless a project admin granted it* — which is the one way, and
  it is a person's authority lent to one job.
- Any other branch must be a member of the credential's `FORGE_ALLOWED_REFS` (one ref for a job or a
  single-ticket token, every open ticket's branch for a developer's; or be written by the
  platform's own `FORGE_INTERNAL` push), and must be `refs/heads/ticket/<number>` or
  `refs/heads/chat/<uuid>` — the second matched to a UUID's shape rather than to `chat/*`, because
  a glob in the enforcement point would hand out the namespace. One branch per ticket or
  conversation, enforced rather than assumed.
- A push with an empty `FORGE_ALLOWED_REFS` and no `FORGE_INTERNAL` writes nothing.
- A developer's or admin's credential (`FORGE_NO_REWRITE=1`) is fast-forward only on every branch it may write, ticket branches included — a job may be working on one, and a rewrite would drop its commits — **except the refs `FORGE_REWRITABLE_REFS` names**: a job's own ticket branch, which a job holding a *developer* grant may still squash or amend, since no one else is writing it. Only the platform's own `FORGE_INTERNAL` pushes are exempt from both, and none sets both. `pre-receive` reads the variable, and `Hooks.install` rewrites the hook on existing repositories at boot as for every hook.

- **A job's push may not change `.forge/` while its ticket's own-workflow switch is off** (ticket 108,
  `own-workflow.md` § The push rule). With `FORGE_WORKFLOW_FIXED_REF` set, for that ref only, the hook
  takes the paths under `.forge` changed `old→new` and the paths differing `default→new`, both from
  `diff-tree -r -z --no-renames --name-only` (with `old` replaced by the default branch when it is the
  zero id), and **refuses the push when the two share a path**: a path may change only to what the default
  branch holds, and only what the push changes is looked at. The hook writes the paths NUL-separated to
  `FORGE_REFUSAL_FILE`, prints one `forge: …` line with the count and up to 30 sanitised paths, and
  denies. The file, and not the hook's stderr, is how `Forge.Git.Http.report_refusal/2` learns of it, because a
  hook's stderr never reaches the fd it reads (§ What the mirrors say about themselves, *Neither outcome reaches the event log*): it
  appends `job.push_refused` `{ref, paths, count}`. The hook never sees an internal push, a person's token
  or a project's token with the variable, and the switch is read at the push. **Known consequence:** with
  the switch off, a job's merge of the default branch that touches a `.forge/` file the ticket changed
  earlier is refused. `Forge.Git.Hooks` rewrites the hook at boot, no migration.
- **A branch a push leaves behind must not point at an LFS object forge does not hold** (§ Git
  LFS, *Verification*). It is checked last, after every ref has passed the rules above, and for
  every pushed `refs/heads/*` tip — the platform's own pushes (a merge, an update step) included,
  because it does not look at `FORGE_INTERNAL`.

### Non-fast-forward on a ticket branch: allowed, recorded, and pinned

`decisions.md` says a job commits freely and history is squashed. The squash happens on the
worker, once per run of a state that declares `changeset`: `ForgeWorker.Checkout.squash/5` resets
softly to the fetched branch head and commits everything the run did as one commit, so the ticket
branch gains one commit per run rather than the agent's keystrokes. The merge does not squash
again — it keeps both parents (§ The merge). So the common case is append-only — but a resumed job amending its last commit, or
a rebase onto a moved base, is a rewrite, and refusing those would fail the job's own recovery
path with a git error the agent cannot act on.

**So the ticket branch accepts a rewrite from the credentials that have a reason to rewrite it,
and the default branch from none.** A job's token, and a single-ticket token, may rewrite the
branch they are scoped to. A *developer* or *admin* project token is a second writer of a branch a
job may be working on, and a rewrite would drop that job's commits, so it is fast-forward only
everywhere (`FORGE_NO_REWRITE`, § Hooks, § The environment); **a job's own branch is the exception
for a job that holds a *developer* or *admin* grant, which is fast-forward only on every other
branch it writes and keeps its right to rewrite its own** (`FORGE_REWRITABLE_REFS`). The ticket branch is otherwise scratch space, and the record that matters is not the ref: it is the
`changeset` artifact version, which pins `git:<sha>` in the database and is what an approval
attaches to. A ref moving does not move an approval.

**A state that declares no `changeset` reaches none of this.** `changeset` is reserved and means
the diff of the job's branch, so a state that does not declare it has promised its documents and
its log: its worktree is scratch, and `ForgeWorker.Link` never calls the squash for it — **the
platform stages nothing, commits nothing and pushes nothing** for such a run, whatever it left
in the tree when it ended, and however it ended. The run reports the branch head it started
from. The tree is discarded with the worktree and is not kept as the ticket's warm template
either, because the ticket's next job would inherit it and commit it with its own `add -A`. This
is the guard, and it has to be here: a run killed for budget gets a SIGKILL, so nothing the run
itself registered to clean up runs (ticket 3, where a review's mutation pass was killed between
breaking the code and restoring it and the broken tree was committed to the branch).

**What it does not stop is the agent pushing for itself.** Every workflow job is handed
`FORGE_GIT_URL` and `FORGE_GIT_TOKEN` (`ForgeWorker.Link`), scoped by the pre-receive hook to
its own ticket branch and nothing else, because a job works in a real clone and may fetch and
push. So the guarantee above is the platform's and not the run's, and two things follow from
saying it that way rather than the other. A no-`changeset` state's prompt tells it plainly that
its tree is scratch and that what must survive goes in a document (`job-prompt.md` § The
contract), which is the only lever there is on an agent that has a credential. And the head such
a run reports is the `origin/<branch>` its checkout fetched, so an agent that pushed behind the
platform's back leaves that head stale rather than wrong-by-construction — a parked run's
commands would then run a commit behind. Closing that would mean taking the credential away from
the states that do not need it, which is a larger change than this guard and not one this note
has decided.

The residual risk is that a rewrite makes an approved commit unreachable and therefore
collectable, and the merge would then act on an object that has gone. Two things close it:

1. Each merge attempt writes `refs/forge/approved/<ticket number>` at the commit it is merging,
   before it merges. Under `refs/forge/*`, so it is neither a branch nor mirrored, and the object
   is permanently reachable. This note used to say the ref was written on approval; it never was —
   the attempt, in the same request as the approval, wrote it. That is still the rule, and it is
   now also what makes the ref mean something when no approval is given *at that edge*: an
   engine-taken merge (`workflow-grammar-v1.md` § Merging, route (b)) pins the commit its
   transition named exactly as a person's does. Route (b) merges only a ticket whose approval of
   the changeset is on record and stands (§ *What follows the rebase*), so the ref names a commit
   somebody approved the ticket for, though not necessarily this exact commit.
2. `Forge.Merge.perform/4` verifies the commit its transition named still resolves, and refuses
   loudly rather than quietly merging whatever the branch head happens to be now.

**An integration merges, it does not rebase**, and the squash keeps it a merge. This paragraph is
about the *integrating* job's own merge commit on the *ticket's own* branch
(`ForgeWorker.Checkout.squash/5`), not about what lands on the default branch: that is one plain
commit with one parent (§ The merge), and nothing here makes it a merge. A ticket whose
changeset no longer merges is sent to its integrating state (`workflow-grammar-v1.md` § Merging),
whose job merges the default branch into the ticket branch. A rebase would leave the commit the
last merge attempt pinned off the branch, and the version a person approved no ancestor of the one
that merges. A merge keeps both — the old head is the new commit's first parent — and so does the
squash after it: `Checkout.squash/5` resets to the fetched ticket head and commits the run's tree
as one commit as always, and when the run's head contains default-branch history the fetched
ticket head does not — the merge base of the head and the fetched default branch is no ancestor of
the ticket head — that merge base is the commit's second parent. The merge base and not the fetched
head itself: a run resumed after the default branch moved fetches the newer head, which the merge
it made before it stopped does not contain. Without
it the squash would drop what made the commit a merge, and the next `merge-tree` would start from
the old merge base and find the same conflict again. The rule holds whatever the agent did: an
agent that rebased onto the default branch against its instructions still leaves a commit whose
parents are the old ticket head and the default branch head.

**A conflict still open when the run ends is not squashed.** `reset --soft` refuses on
`is_merge() || unmerged_cache()` (git's `builtin/reset.c`), so the squash settles the tree before
it resets and asks both halves — and the sequencer's heads with them, because a conflicted
cherry-pick, rebase or revert has no `MERGE_HEAD` and dies on the reset just the same. Before
this the squash died there with a bare git error, the run's work unpushed and nothing but a
machine-local line to say so (ticket 11).

**An unresolved conflict is one the index still holds both sides of.** That is git's own record,
it is what the reset refuses on, and it is the only question with an answer for every path:
resolving means editing *and* `git add`, which is what `git status` tells the agent to do.
**An edit left unstaged is not a resolution here**, and that is a decision. Judging the content
instead needs a model the operation does not have wherever git will not show a path as text — a
binary conflict, where git writes no marker, leaves *ours* on disk and nothing but `git add` can
say the agent chose; a path carrying `-diff` or `binary`, where every text-only reader skips
exactly the file the markers are in. The cost is a run refused for a `git add` it did not do, and
the tree is left untouched, so a conversation's next turn can stage it.

**A tree still carrying conflict markers is refused too, while any operation is open.** `git add`
on a conflicted path clears the index's record without resolving anything, so staging the markers
and stopping — the commonest reflex there is — would otherwise commit `<<<<<<< HEAD` *as the
merge's resolution*, second parent and all, which is the loss this exists to stop made permanent.
The question is `git grep` over the worktree and its untracked files, which is what `add -A` will
stage: **all three of git's markers in one file**, because a single line of seven `=` is a
Markdown heading underline and refusing a run for one would lose a turn's work over a file nothing
conflicted in. Read with `-a`, so an attribute cannot hide the file, and asked only while an
operation is open, so a repository whose own notes show a conflict is asked about it exactly when
it is resolving one.

Resolved, then: the index is staged whole, a merge — and only a merge — is committed with
`git commit --no-edit`, which is also what makes the second parent above findable, and the squash
carries on. The sequencer's three have no second parent to keep, so an index with nothing unmerged
in it is all they need; their own state is the agent's business. Unresolved: nothing is staged,
committed or pushed, the tree is left exactly as the run left it, and the run fails with
`{:merge_unresolved, paths}`. **Leaving the tree is worth something only to a conversation**,
which keeps its worktree from turn to turn; a workflow job's next attempt clones or resets to the
branch head (`Checkout.ensure/1`) and the conflict goes with the tree. What it is worth to both is
the reason: the paths, in the ticket's error or in the chat, rather than a git error about a soft
reset.

The rewrite is also visible: the hook prints a note on stderr, and `git http-backend` relays a
hook's stderr to the *pushing client* over the smart-HTTP sideband — the "remote: " lines a git
client prints. **It does not become an event.** That relay is embedded in the CGI's own stdout
(the response body), never written to the CGI's captured stderr, so `Forge.Git.Http.report/3`,
which reads that capture, sees nothing here. See § What the mirrors say about themselves for the
same gap on the mirror side.

### A job pushes with a lease, and the door records who pushed (ticket 79)

The paragraphs above say a job's token may rewrite its ticket's branch. **It may rewrite its own
run's commits and never another's**: the worker pushes with `--force-with-lease` on the commit it
fetched or last pushed, or on the branch head when the run's own history holds it and it builds on the lease (an agent that
pushed itself, ticket 88), and when the branch moved it pushes its work to `refs/forge/kept/<job id>`
instead (`worker-channel.md` § Protocol 17, `outside-work.md` § A job's push). A job's branch token
may therefore also write exactly that one ref, which `pre-receive` admits when it is listed in
`FORGE_ALLOWED_REFS` and never deletes.

**The door records pushes to ticket branches.** `Forge.Git.Http` reads the ref commands (`old new
ref`, the first pkt-lines of a `git-receive-pack` request body, up to the flush) from the body it
already captured to a file, and after `http-backend` has answered it logs `branch.pushed` for each
`refs/heads/ticket/<n>` command whose ref **now resolves to its `new`** — a push a hook refused, or
a ref some later write moved, logs nothing. The event is the ticket's, its actor is the token (`api`
with the token's name, or `job` for a job's own token), and the payload is `ref`, `from` (nil for a
new ref) and `to`. It is what the stuck item of a moved branch names pushers from
(`outside-work.md` § Keeping the job's work). A body that cannot be read as pkt-lines records
nothing: the push itself is unaffected.

### `post-receive` — the mirrors

Enumerates `forge.mirror.<name>.url`, and for each one pushes the refs matching that mirror's
glob. A project may have several; they are independent.

- **A mirror never fails the push.** git ignores `post-receive`'s exit status anyway; saying so
  explicitly makes it a decision rather than an accident of git's semantics. A durability copy
  that can block work is worse than no copy. A failure is reported to the pushing client and
  logged, and the push stands.
- **One mirror's failure is not another's.** Each is attempted, and the loop continues — which is
  why the hook sets `-u` and `-o pipefail` but never `-e`.
- **Only the configured refs mirror, by default the default branch and the release tags
  (`refs/tags/v*`).** A tag reaches a mirror when the platform creates it, through this hook and
  the same status reporting as a branch push, and a mirror that fails leaves the release as it
  was. A mirror configured with its own pattern carries exactly what the pattern matches, so one
  set to `refs/heads/main` gets no tags. The mirror exists so one machine is never the only copy
  of the project. Publishing every ticket branch's scratch history
  to the project's external home is a different thing, and not one anybody asked for.
- **A mirror receives the LFS objects before the refs.** When the repository holds any LFS object,
  the hook runs `git lfs push <url> <refs>` first, and pushes the refs whatever came of it. The mirror
  is then current on code even when its LFS store refused something; its `lastStatus` is `failed`
  and its `lastError` starts `LFS objects failed:`, so it reads as failing until a later push
  succeeds. Nothing is fetched back and nothing is retried (§ Not built).
- **A dead mirror costs seconds, not minutes.** `http.lowSpeedLimit` and `http.lowSpeedTime` bound
  it. Without them every push waits on git's own timeout, once per configured mirror, inside the
  push the person is watching.

### What a mirror URL may be

A mirror URL is attacker-adjacent input: a project admin sets it from the UI, and it becomes an
argument to `git push` on the platform's own machine. It is therefore an allowlist, enforced in
two places, and the list is short.

**`https://` and `http://`. Nothing else.** Not a local path, not `file://`, `ssh://`, `git://`,
scp-style `host:path`, and above all not `ext::`, which exists to run a command and would be a
remote shell in a text field. Nor may the URL begin with `-`, which `git push` would read as an
option rather than a remote — `--receive-pack=...` names a program to run. Nor may it contain
`::`, which is how every transport helper is spelled. Nor may it carry userinfo: credentials have
their own fields, and refusing `https://user:token@host` is what keeps "a URL this accepted is
safe to print" true by construction rather than by everyone remembering. A URL migrated from the
old scalar was never checked by these rules, which is why the read strips userinfo too — § The
credential.

**A local path is the one worth naming explicitly**, because it reads as harmless and is not.
`forge.mirror` used to accept "a URL or a path", and with mirrors settable from the UI that is a
one-field write into any other repository on the node — `/var/lib/forge/repos/other.git` is a
project admin escalating into a project they are not in.

`http://` is allowed and the settings page says what it costs: the credential crosses the network
in clear. It cannot reach the filesystem or execute anything, which is the property that matters
here, and a mirror to a host on the same private network is a real deployment.

**Checked where it is set and again where it is used.** `Forge.Projects` refuses to store a URL
that fails the rules, and the hook refuses to push one — a guard must use the same model as the
operation it guards, and a config file is editable by anything that can reach the disk. At push
time git is told the same thing a third way: `--end-of-options` before the URL, `protocol.allow =
never` with `https` and `http` set to `always`, and `http.followRedirects = false` so a mirror
host cannot bounce the push somewhere else.

**The LFS endpoint is the mirror's own.** `git lfs push` is run with `lfs.url` and `lfs.pushurl`
set on the command line to the mirror URL's own `…/info/lfs` (`.git` added when the URL does not
end in it, as git-lfs derives it), so a `.lfsconfig` committed to the repository cannot send the
objects or the credential anywhere else. The credential store is keyed by host, as for the refs, so
only the mirror's host is handed it; bytes may go to a storage host the mirror's LFS server names
in its own response (GitHub's does), without the credential.

**A push takes nothing.** It receives the remote's ref advertisement and its status report,
which is inherent and unavoidable, and beyond that fetches no objects, recurses no submodules and
writes nothing from the remote into this repository.

### The credential

The URL stays printable and the secret lives beside it, in git's own credential store — a file
outside the repositories tree, mode 0600, one line per host, with the hook pushing under
`credential.helper=store --file=...` and `GIT_TERMINAL_PROMPT=0`.

This is the same shape the job side already uses (§ The job's own git): the credential reaches
git through a helper, never through argv and never through the URL. It buys three things. The
token never appears in `ps`. A URL these rules accepted carries no userinfo, so every surface
that renders a mirror — the settings page, the project page, the hook's own output, the event
log, a stored error — prints it as it stands, and leak-prevention is a property of the shape
rather than a rule five call sites have to keep. And because the store is keyed by host, a mirror
pointed at another host is handed no credential at all: git looks the host up, finds nothing, and
with prompting off simply fails.

**The exception is a migrated mirror, and it is handled in two places rather than in every
template.** The old scalar `forge.mirror` had no credential store at all, so
`https://user:token@host/x.git` was the only way an operator could authenticate one and is the
likeliest thing a node upgrading has configured — and § Hooks carries such a URL over unmodified
on purpose, so the mirror reports as failing rather than vanishing. So the guarantee above is
about what these rules *store*, not about every string the config can hold, and two defensive
reads close the difference. `Forge.Git.Hooks.list_mirrors/1` strips userinfo from every URL it
reads back, which is the one read every surface goes through; the stored value keeps it, because
the hook still has to push with it. The hook's own `redact()` is the second: a failing push
echoes the URL into `lastError`, and a migrated URL there is exactly the input it exists for.

**The file is `<credentials dir>/<project>/<mirror>.credentials`**, a directory per project
rather than a `<project>-<mirror>` filename. Both names may contain hyphens, so the flat form is
ambiguous — project `a` with mirror `b-c` and project `a-b` with mirror `c` name one file — and
since git's store matches on host rather than on who wrote the line, one project's push could be
handed another project's token. Neither name may contain `/`, so the subdirectory is unambiguous
by construction rather than by escaping.

**Both halves are optional.** No token means no entry and an anonymous push, which is what a
public mirror wants. A token with no username gets `forge`, because the store's format needs one
and a host authenticating by token ignores it.

**The hook and `Forge.Git.Credentials.path/2` derive the same file two different ways, and they
agree only for a standard repository.** The hook finds its credential file from its own working
directory; `Credentials.path/2` builds it from `Forge.Projects.repos_dir/0` and the project's
name. Those name the same file only when the project's `repo_path` is `<repos_dir>/<name>.git` —
the address `register_named/3` guarantees and the bare `register/2` does not, since
`mix forge.project.add` and `Forge.Release.register_project/4` may point a project at an
arbitrary path. `Forge.Projects.put_mirror/5` enforces the invariant rather than leaving it
implicit: it refuses `{:error, :repo_path_not_standard}` before a token is ever written for a
project whose repository is not standard, because writing it anyway would put the credential
where `Credentials.path/2` says and leave the hook looking for it somewhere else — a mirror that
always fails authentication, visible only as a `lastError` nobody would connect to the cause.

### What the mirrors say about themselves

Each attempt writes `lastStatus`, `lastAt`, a redacted and truncated `lastError`, and on success
`lastOkAt`, into that mirror's own config. The hook writes them because the hook is the only thing
present on every push path — the CGI's and the platform's own merge, which no CGI mediates.

Two timestamps rather than one, because "failed" and "last good four days ago" are different
questions and an operator needs both: one says whether it is working, the other how stale the
off-node copy is.

The settings page lists them; the project page shows a mirror that is failing, because the
settings page is not where anybody looks.

**Neither outcome reaches the event log, for any push.** The success line moved from stdout to
stderr on the theory that `Forge.Git.Http.report/3` — which already turns a hook's `forge: `
lines from its captured stderr into `git.hook.said` events — would then record it. It does not:
`git http-backend` relays a hook's stderr to the client over the smart-HTTP sideband, and that
relay is embedded in the CGI's own *stdout*, never written to the fd `report/3` reads. So
`err_path` is empty after every push, `report/3` never fires, and no `git.hook.said` event is
created — not for a mirror outcome and not for the ticket-branch rewrite notice above. This was
verified by instrumenting `report/3` directly (`platform/test/forge_web/git_http_test.exs`, the
test on the CGI-mediated push and its neighbouring comment), independently confirmed by two
reviewers. Today a mirror's outcome reaches the pushing client's terminal and the repository's
own `git config` (§ above) — never the event log. Closing that gap needs `report/3` to parse the
pkt-line/side-band-64k response body instead of the CGI's stderr capture, which is a change to
`Forge.Git.Http` that this note does not yet describe.

## Git LFS

A project whose repository keeps large files in Git LFS is hosted whole: the platform answers the
LFS batch API beside the smart-HTTP requests, with the same token.

**Storage.** An object lives in the bare repository's own LFS directory,
`<repo>/lfs/objects/<aa>/<bb>/<oid>` — the layout `git lfs` itself uses in a bare repository, so the
hooks and the mirror run stock `git lfs` on it. **It is never in `Forge.Storage`**
(`storage.md` § LFS objects are not in the store): an LFS object is source, the store is the most
replaceable thing the host holds, and the mirror runs from a hook that can push what is in the
repository's own directory with no help from the platform. LFS objects share the host's disk with
the repositories. A repository whose project uses no LFS has no `lfs/` directory, and nothing here
creates one.

**A ticket token gets no LFS.** The batch, downloads and uploads all answer `401` to a token that
reaches chosen tickets (`tokens.md` § Reach): an object id reaches across branches, so a token
bounded to some of them cannot be told which objects are its own. The later ticket that issues one
decides what it gets.

**Who may do what.** Download: any token that reads the project's git. Upload: any that may push
some branch, which is every one but *reader*. The batch request's `ref` is **not used** to decide
anything: it is a field the client fills in, so a check on it would be decorative. An object is
filed under its own hash and verified, so an upload changes what no branch points at; what limits a
job's writes is `pre-receive`, which takes only its own branch. A token with git access `none`, an
API bearer, a session and another project's token get `401`, as for the four git requests.

**Hrefs.** The batch answer's actions carry the object's URL and `header: {"Authorization": <the
request's own>}`. **No token is in any URL.** The base is `Forge.Git.Url.for_worker/1` for a token a
job holds and `Forge.Git.Url.for/1` otherwise — the address that holder was handed. An upload's href
carries the size the batch declared (`?size=<n>`), which the `PUT` checks against its
`Content-Length` and against the bytes that arrive.

**The batch.** At most 1,000 objects and 1 MiB of body per request (`413` beyond; `422` for bad
JSON). The operation is `download` or `upload`, the hash algorithm `sha256` (`409` otherwise), the
transfer `basic` (`422` for a client that offers others and not it). Per object: `422` for an oid that is not 64 lowercase hex characters or a size that
is not a non-negative integer; `422` for an upload over the limit, with a message giving the limit
and the object's size, before a byte is sent; `404` for a download of an object this repository does
not hold. An upload of an object already held gets no actions and its file's mtime is touched.

**The size limit** is 2 GiB, which GitHub's LFS accepts on its standard plans, so what forge takes a
mirror there can take. `FORGE_LFS_MAX_OBJECT_BYTES` sets another.

**An upload is verified.** The body is streamed in megabyte chunks into `lfs/forge/incoming/<random>`
on the repository's own filesystem, hashed and counted as it arrives, never held whole. It is
renamed into place only when its length equals the declared size and its sha256 equals the oid;
every other ending removes it. Two uploads of one object at once rename identical bytes over one
another and leave one correct copy.

**An oid is a path.** `Forge.Git.Lfs.path/2` refuses anything but 64 lowercase hex characters, and
the directory is built from the resolved project's repository, never from the request.

**Verification at a push.** `pre-receive`, after every ref has passed, looks at each pushed
`refs/heads/*` tip. A tip whose tree has no `.gitattributes` line naming `filter=lfs`
(`git grep -F filter=lfs -- ':(glob)**/.gitattributes'`) cannot have an LFS path, since forge sets no
attributes of its own, so it is skipped, and a project that uses no LFS never touches `lfs/`. The
skip changes no outcome — with no such line `check-attr` finds no LFS path either — and is there for
the cost: no `ls-tree` of a large tree on every push of a project that has no LFS.
Otherwise the tree is read as the smudge reads it, and **without running `git lfs` at all**:
`git ls-tree -r -z -l` lists the regular files of 100 to 1023 bytes, `git check-attr -z --source <tip>
filter` keeps those at a path whose filter is `lfs`, and a `git cat-file blob` for each blob (once per distinct blob) reads it as bytes and takes the oid
out of it if it is a pointer. **One process to a blob, not one `--batch` stream**: reading that
stream with `read -N` counts characters and drops NULs, so one ordinary binary file ahead of a
pointer threw the reader out of step and the pointer was never looked up (found in review, and
tested under `C` and `C.utf8`). A valid pointer at a path that is not an LFS path, a test
fixture, is never refused. It does not use `git lfs ls-files`, which prints a path on a line of its
own and so cannot say which path is which when a name holds a newline; `-z` is what keeps a path
whole, and `ls-tree --format` is not used because, on git 2.55, it quotes the path again when the format has
anything beside `%(path)`, whatever `-z` says. The
pointer is recognised by its `version` line (one of the three URLs git-lfs knows) and an
`oid sha256:` line, which is looser than git-lfs's decoder in one direction only: a file the decoder
would not treat as a pointer, but which looks like one, is held to the rule. Under a shared lock
(`flock -s lfs/forge/lock`) it tests `lfs/objects/…` for each oid and touches the ones present.
Any missing: the push is refused, writing nothing, printing at most 30 paths (ASCII control characters
stripped, cut at 120 characters) each with a 10-character oid, "and N more", and
`git lfs push --all <remote>`. **Only the tip is checked**, not the history behind it, so an import
whose old commits name an object GitHub itself lost can still be pushed; a checkout gets the tip,
and that is what has to be whole.

**Importing a repository** is the push that exists, with an admin token: `git lfs push --all <url>`
before `git push`, since the guard refuses the other order.

**Locking** answers `501` after a read authorisation, which `git lfs` reads as unsupported. A stock
git-lfs (3.7.1, the client the suite drives) pushes and clones against it, as the round-trip test
does; whether that client prints a locking warning was not captured.

**Deleting an object nothing uses.** An object is *in use* while any commit reachable from any ref
names it, anywhere in its history: branches, tags, and every `refs/forge/*`. It is computed from
`git lfs ls-files --all --long`, which lists every pointer of every version of every path; that is a
superset of what the hook checks, which is the safe direction. An object is deleted **30 days after
it stopped being in use**, not after it was last written. Two clocks:

- **A** is the object file's mtime: its upload, an upload batch naming it (including one answered
  "already held"; a download batch touches nothing) and a push check.
- **B** is a record in `lfs/forge/sweep`, written only by the sweep, by rename: a header with the
  time of the last run, then one line per object, `in-use` or `unused <t>`. It lives beside the
  objects, so there is no migration.

`Forge.Git.Lfs.Sweeper` ticks hourly and sweeps a repository whose state file says the last run was
a day or more ago, so each project is swept once a day with nobody to start it. A run computes
what is in use — **deleting nothing if that fails** — then writes `in-use` for a used object,
`unused <now>` for one that was recorded `in-use` and no longer is, and keeps `t` for one already
`unused t`; an object not listed is new and counted from A. With **no state file at all** every
unused object is recorded `unused now` and nothing is deleted: the safe reading of a lost record. An
object is due when it is not in use and `now − max(B, A) ≥ 30 days`. The due ones are re-stat'd and
unlinked inside an exclusive lock on the same file the hook's shared lock holds, so a push accepted
while a run is in progress is never left pointing at an object that run deletes. Incoming temporary
files older than a day are removed. A run that deletes anything records one `git.lfs.deleted` event
for the project with the number of objects and the bytes; nothing per object, and nothing from a run
that deletes nothing. **A mirror is never touched** and the repository's own git objects are not
cleaned here.

**Not verified here:** GitHub's LFS endpoint with a real mirror, 2 GiB through a proxy, whether
git-lfs honours `http.followRedirects=false`, and a worker against a real platform's endpoint over
HTTP (the worker suite uses a bare repository's `lfs/objects` as its LFS server over `file://`).

## The merge

A merge happens entirely in the object database of the bare repository. No checkout, no temporary
worktree, no filesystem cost:

```
git merge-tree --write-tree --messages <default head> <approved sha>
git commit-tree <tree> -p <default head> -F <message file>
git push <bare repo path> <new sha>:refs/heads/<default>
```

`merge-tree` is a real three-way merge from the merge base; a non-zero exit lists the conflicted
paths, so conflict detection is free and costs nothing when there is no conflict. The commit's
author is the approving operator and its committer is forge, so *who approved* is recorded in git
itself and survives the platform — unaffected by who wrote the message text.

**The message is an agent's, used as written.** It is the `commit-message` document the workflow
declares — `presenting` in this project's own workflows, `publishing` in `release.yml`, the chat
agent's own for a conversation — read at the version the transition into the merging state named
(`workflow-grammar-v1.md` § Merging) and passed to `commit-tree` unchanged — in a file rather
than as `-m`, because Linux caps one argument at 128 KiB and a document may be eight times that,
so a long message failed with "Argument list too long". The approving operator sees it above the
approve control and does not type or edit it. Nothing generates `Ticket:`,
`Changeset:` or `Approved-by:` trailers any more but for one ticket: a pin made before the document
existed, which has no state that could write it, merges under the message 0.15.0 wrote
(`Forge.Merge.legacy_message?/1`). Any other merge with no `commit-message` version is refused and
sticks the ticket, rather than landing under a message nobody wrote
(`workflow-grammar-v1.md` § Merging).

**The merge pushes rather than calling `update-ref`.** Pushing over the local transport spawns
`receive-pack` in the bare repository, which runs both hooks — so the merge is enforced by, and
mirrored by, exactly the code path a job's push takes. `update-ref` plus an explicit mirror call
would mean the branch discipline and the mirror each had two implementations, and the demo's
"mirrored" claim would be proven by a path no job ever takes. One rule, one enforcement point.

A release's tag is pushed the way the merge is — `Forge.Git.push_internal/2`, the one place
`FORGE_INTERNAL=1` is set — so the tag discipline above and the mirror see it as they see a merge.

The new commit's only parent is the current default head, so the push is a fast-forward and needs
no force; `pre-receive` asserts that. **There is no second parent**, deliberately: a ticket lands
as one plain commit, `git log --merges` shows nothing for it, and the ticket's own run-by-run
commits are not part of the default branch's ancestry afterwards — they stay on the ticket's own
ref. This reverses what this note settled on before, and the reversal is a human's: a single tidy
commit per ticket is what the history is wanted to read like. What keeps the approved commit
itself reachable is not the branch's ancestry but `refs/forge/approved/<n>`, which every attempt
already writes for the unrelated reason in § Non-fast-forward on a ticket branch and now carries
this one too.

`perform/4` is idempotent, and reachability can no longer tell it so: a commit it has just merged
is not an ancestor of the default branch at all. **A ref records it instead.**
`refs/forge/merged/ticket/<n>` — `refs/forge/merged/chat/<id>` for a conversation — is written at
the source it merged, once the push has been accepted, and that is what "already merged" is asked
of. Unlike `refs/forge/approved/<n>`, which each attempt writes *before* it merges and which
therefore says only that an attempt was made, this one is written after and says the merge landed.

It has to be a recorded fact rather than an inference. Comparing the merge's resulting tree with
the default branch's own answers correctly only until the branch takes a change overlapping the
one that landed: `merge-tree` then conflicts, and a merged ticket reads as unmerged — reported as
such on its pages, its conversation's branch kept unpinned, and a second `perform/4` on the same
source routed to `on_conflict` for work already on `main`. A ref cannot expire that way: the
default branch is fast-forward only, so a merge that landed stays landed. The ancestry check is
kept beside it for the shape that predates this — every ticket merged as a two-parent commit — so
no migration is needed. Safe to call twice, safe to retry.

### A reopened ticket's second merge

A ticket that merged and is done may be reopened by a jump (`workflow-grammar-v1.md` § Jumping).
Its branch does not hold the default branch's commit for what it landed — the merge commit is a
single plain one with only the default head as parent — so merging again from the old base would
put the landed work through a three-way merge against itself and show a person the whole of it
again. So reopening **carries the merge**: `Forge.Merge.carry_merged/1` finds the `sha` of the
ticket's latest `ticket.merged` event, `M`; unless `M` is already an ancestor of the branch head
(and the base has moved to it),
it builds `R` in the object database — `merge-tree` of the head with `M`, `commit-tree -p head -p M`
— and the jump's transaction moves the branch to it by compare-and-swap (as `Engine.release/2`'s
refresh does) and the ticket's base becomes `M`, with a `ticket.base_moved` event saying it was a
reopening. The changeset, the diff a person approves and the next merge are then the work since `M`
only, and that merge does not conflict with its own earlier change. A conflict between the work
and `M` refuses the reopen with the paths. A ticket done without a merge is reopened with nothing
moved.

**The branch moves last in the transaction**, as `Engine.release/2`'s does, so nothing that can
refuse runs after it has moved: a branch is not rolled back with the database. What can still
leave it moved is the commit failing or the node dying after the move, which leaves the branch at
`R` with the base where it was. `carry_merged/1` recognises that — `M` is the second parent of the
branch head and the base is not `M` — and answers the same carry, which `move_branch/4` finds
already made, so the next reopening only moves the base. A branch that merely contains `M` (a
finished carry, or a rebase onto the default branch) has nothing to carry.

### Where it runs, and what a conflict does

A merge a **queue** makes (`workflow-grammar-v1.md` § The merge queue) runs in the runner's task
and not in a request, one project at a time; steps 1–4 below are the same, made on the changeset
and the commit message that were current at the approval (after an integration, the changeset it
produced and the latest message).

A git side effect cannot live inside an Ecto transaction that may roll back, and it cannot run
after the transaction either — a conflict would then leave the ticket reading `merged` while the
default branch never moved. The resolution is a **pre-flight check**, shaped like the existing
`no_live_job/1` guard:

1. Before the transaction, `Forge.Merge.check/2` runs `merge-tree` on the commit the transition
   names and nothing else. It has no side effect. On a conflict, a merging state with no
   `on_conflict` refuses the approval, nothing is recorded, and **the ticket stays in
   `review_ready`** — where the workflow does have edges out, back to `implementing`. Had the
   ticket been moved into terminal `merged` first, a stuck item there would offer no transitions
   at all, because a terminal state has none. That dead end is the reason for the pre-flight. A
   merging state *with* `on_conflict` takes that edge instead, in the same transaction the
   approval would have been recorded in (`workflow-grammar-v1.md` § Merging), and the conflict is
   recorded as `ticket.merge_conflicted` with its paths, the head it was checked against and the
   commit.
2. The transaction records the approvals, the transition and the events, as it does today, and
   the transition names the commit it was checked on.
3. After it commits, the entry action runs the merge for real, on that commit.
4. A late failure — another merge moved the default branch while this one was being written — is
   **retried once against the new head**. `Forge.Merge.perform/4` makes an attempt from the head
   it resolves; when the attempt fails and the default branch is no longer at that head, it
   resolves the branch again and makes one more attempt from there. Whatever the second attempt
   returns is final. A conflict leaves the merging state by its `on_conflict`, when it has one;
   anything else but success — and a conflict where there is no `on_conflict` — makes the entry
   action (`Forge.Engine.enter/4`) stick the ticket with its reason.

**What decides a retry is the ref, read the way the attempt read it.** What the push asserts is
that the branch is still where the attempt found it — a fast-forward of that head, checked by the
client against what `receive-pack` advertises and by `receive-pack` again under the ref's lock —
so "did the branch move?" is the one question a retry can change the answer to. A refused push
with the branch unmoved was refused for some other reason (the hook, the disk), and a conflict
with the branch unmoved is a conflict with the newest head there is; a second attempt would fail
both the same way, so neither is retried. Once, not until it works: two merges that keep crossing
each other's pushes are a sign of something other than bad luck, and a stuck ticket says so
where a loop would not.

The retry lives in `Forge.Merge`, beneath both routes into the default branch, so a
conversation's merge (`perform_chat/2`) has it as well. It is exercised against a default branch
really moved underneath the push: a test wraps the repository's `pre-receive` to move the ref
before handing over to the real hook.

**`Forge.Operator.retry_merge/2` is not built, and is no longer the plan.** It was drawn as the
verb that closes the loop after a failed retry. What a failed retry leaves is mostly what running
the same merge again cannot fix — a conflict against the new head needs new work on the branch —
and the one case a verb would close, a failure that is neither a race nor a conflict (a push
refused while the disk was full), is rare enough to be named here rather than built. The dead end
it was meant to close was a workflow question, not a git one, and the workflow now answers it for
the common case: a merging state's `on_conflict` is the way out of a terminal state that a
conflict takes (`workflow-grammar-v1.md` § Merging). What is left of the dead end is a failure
that is not a conflict, and a workflow that names no `on_conflict`. `perform/4` is idempotent, so
a retry, whenever something asks for one, is safe.

**An update step writes `ticket/<n>` by the same push** (`workflow-grammar-v1.md` § Bringing the
branch up to date): `Forge.Update` pushes the new head with `Forge.Git.push_internal/3` and
`--force-with-lease=refs/heads/ticket/<n>:<head it read>`, so `pre-receive` and the mirrors see it
as they see a merge, and a branch a developer's token moved meanwhile is refused and not
overwritten. It follows the retry rule above: when the push fails and the branch has moved, the step
decides again from the new head once, and a second move sticks the ticket. A move is always a
fast-forward of the branch by construction — a merge with the head as its first parent, or the
default branch's head the branch is already in — which the hook already admits for an internal push.

### After a merge, the other tickets

A merge moves the default branch under every other open ticket, and the one it moved into a
conflict used to find out only when somebody approved it. So after every merge — a ticket's
`ticket.merged`, and a conversation's — the project's other open tickets that have a changeset are
checked with the same `merge-tree` (`Forge.Merge.Watch`), each against the new head. One whose
latest changeset now conflicts is checked once more against the head the merge was made on top
of, its first parent: clean there, and the merge is what caused it; conflicting there too, and it
conflicted already. `ticket.conflict_found` records the paths, the head, the commit checked and
the merge that caused it, or none, and the ticket's page says so (`docs/design/ui.md` § The
details). It is recorded once per commit, so a ticket that conflicts after every merge
of a busy day is told once until it changes. Nothing is started: what to do about it is a person's
call (`workflow-grammar-v1.md` § Merging). The checks run in a task of their own beside the request,
under the platform's task supervisor, so a project with many open tickets does not make pressing
merge slow; they move no ref.

## The job's own git

A job no longer works in a local worktree of the bare repository. It clones over the same HTTP
endpoint any other client uses, with its own token, and pushes its branch back when it ends. That
is what makes the credential, the hooks and the branch discipline load-bearing today rather than
in the milestone that adds a separate worker machine — and the module that does it lives in
`forge_worker`, so the worker tier inherits it unchanged rather than replacing it.

**And it did.** Milestone 3 landed beside this one and moved the caller from the platform to the
worker's own machine without changing `ForgeWorker.Checkout` at all beyond what the volume layer
needed: a `clean: false` for a worktree snapshotted from a seed, which has nothing a dead run left
in it and does have the warm build directory the seed exists to carry
(`docs/design/worker-tier.md` § Volumes and the seed). Every `git` invocation on a worker is still
in this one module, which is what keeps the credential's handling in one place.

- Clone `--branch <ticket branch> --single-branch` on a first run; fetch and reset on a later one,
  keeping the working tree on a resume.
- **An integrating job also fetches the default branch**, into `refs/remotes/origin/<default>`,
  on every run — a job whose state is some merging state's `on_conflict` target
  (`workflow-grammar-v1.md` § Merging), told so by `default_branch` in its assignment's `git`.
  **So does a conversation**, which is the other run that merges it: its agent fetches and merges
  on its own initiative, and until it was told the branch it could not
  (`conversations.md` § Commits).
  Read-only, and not by any new grant: a job's token already reads the whole project, and its
  write scope is still exactly the one branch it was issued for — `refs/heads/ticket/<n>` for a
  job, `refs/heads/chat/<id>` for a conversation (§ The per-job token) — so `pre-receive` refuses
  a push of the default branch from it as from any job. A test for each pushes one. The squash at
  the end of the run keeps the merge (§ Non-fast-forward on a ticket branch).
- The credential never reaches argv: git runs with a `credential.helper` that prints
  `$FORGE_GIT_TOKEN`, and the variable is in the environment only.
- `user.name` and `user.email` are set on the clone. The harness runs with a private `HOME`, so
  there is no global identity and without this the agent's commits fail.
- The push is `--force`, because a job may rewrite its own branch. `pre-receive` is the guard.
- **LFS.** Every `git` the worker runs carries the LFS filters (`required=true`, so a download that
  fails fails the clone, reset or checkout), `lfs.skipdownloaderrors=false`, empty fetch include and
  exclude, and `lfs.locksverify=false`; it runs with `GIT_LFS_SKIP_SMUDGE` and `GIT_LFS_SKIP_PUSH` removed from its
  environment. When the call knows the platform's URL it also pins `lfs.url` and `lfs.pushurl` to
  that endpoint — both, because a committed `.lfsconfig`'s `lfs.pushurl` wins over a local `lfs.url`
  for uploads. The checkout is left configured the same way (`git lfs install --local`, the pins,
  and the credential helper) so the agent's own `git push` uploads its objects through the pre-push
  hook; the worker's own push runs `git lfs push origin HEAD` first and does not rely on that hook.
- **The helper answers one host.** The credential helper prints `$FORGE_GIT_TOKEN` only when the
  request's `protocol` and `host` are the platform's, so an LFS endpoint the agent configured itself
  is asked for a credential and handed none.

## What a question costs

The platform asks git by running it, and **a process is the unit of cost**: about 3 ms of CPU before
a trivial command (`rev-parse`, `show`, `config`) has done anything, and 1.3 to 1.9 ms more in the
BEAM when it is found by name. At 1cec7c8 a gate run started 89,516 git processes and a third of its
CPU went on them: 448 CPU-seconds of git and 64 of the `sh` that wraps some calls, of the 1659 the
diagnosis's run took (ticket 86 has since split the gate by tier, and its platform e2e tier is the one that
still runs as three partitions; these figures are of the whole suite as partitions, before that). The platform suite's three partitions with coverage, on the
same two-core machine, took 1724 CPU-seconds in 883 s at 1cec7c8 and 1300 in 674 s after ticket 68's
changes (the busy-wait flag of `bin/check` among them); one partition alone, without coverage, went
from 42,335 git processes, 574 CPU-seconds and 444 s to 29,750, 436 and 397 (git's trace2 `start`
events count every process git starts, its own children included). The rules that keep that down:

- **Every process goes by an absolute path, found once.** `Forge.Git.executable/1` keeps the path of
  `git` and `sh` in `:persistent_term`, and `Forge.Git.spawn_cmd/3` and `Forge.Git.Reader` are the
  places the platform starts them: `System.cmd/3` given a bare name splits the whole `PATH` and stats
  directories on every call. `Forge.Git.run/3`, the `cat-file` batches that feed from a file,
  `Forge.Git.Http` and the branch-name check go through `spawn_cmd/3`; the one `cat-file --batch`
  port of a reader is opened by the reader. (`flock` for LFS and the `local_vm.ex` tools are left:
  a handful per operator action.)
- **Every spawn is announced** as the telemetry event `[:forge, :git, :spawn]`, metadata `%{executable,
  args}`, so a test can count them. `Forge.GitSpawnTest` is that test, and the regression check for
  the cost: a limit on the number of processes an operation starts does not move with the machine,
  where a limit on time would. Admitting a ticket is at most 5 (10 before), listing the ticket types
  3 (8), registering a repository that has its branch 4 (7), and a new one 8 (12).
- **Many files at a commit are one process.** `Forge.Git.Reader` runs one `git cat-file --batch` for
  the length of an operation and is asked for each path in turn; `Forge.Tickets` reads a workflow
  and every prompt, script and library it names through one. A path that is a directory exists but is
  not read as text. `Forge.Git.ls_paths/3` lists `.forge/workflow.yml` and `.forge/workflows/` in one
  `ls-tree`.
- **Not reduced, on purpose:** the hooks, which are bash spawning git by design (§ Git LFS records
  why `pre-receive` reads blobs one process each, and the production push rate does not make that
  matter), and the `diff` and `log` calls of the Changes and work screens, which are a rendering
  matter with their own risk.
- **Tests that are not about transport do not use it.** `Forge.GitFixtures.commit_file_on_branch/5`
  and `commit_to/4` make a commit on a branch by git's plumbing in the bare repository — 6 processes
  each — where a clone, a commit and a push over HTTP with both hooks was 39 and `commit_to/4`'s
  clone and push 18 (counted by git's trace2 `start` events). A test
  of the token, the branch discipline, a hook or the endpoint pushes for itself.

## Not built, and named so the absence is a decision

- **Tags made by anyone but the platform**, signed tags, and a tag moved or deleted. A job, a
  token or a conversation cannot create one, and the platform makes only a release's, once, at the
  version it was renamed to; a name already taken is reported on the release record and left alone.

- **SSH.** Cut, not pending. `deploy.md` described the operator pushing over SSH to the host, and
  that could never have worked: `nix/module.nix` gives `forge` no shell and no authorised keys, and
  even with both, `pre-receive` refuses a push carrying no authority over the default branch. sshd
  does not forward the environment, and accepting a client-supplied `FORGE_INTERNAL` would hand the
  network the one thing the hook exists to withhold. The default-branch token above replaces it, so
  every route into a repository is now the platform's own endpoint with a token it minted. An SSH
  front end with the same token model is still not in the PoC.

  **And no ssh client either.** The mirror was the last caller, and it speaks https now, so
  `openssh` is gone from the image and from the NixOS module's service path. A deployment that
  mirrored over `git@host:` stops mirroring on upgrade and says so in the mirror's own status,
  which is the point of that status existing.
- **LFS file locking** (`501`), **LFS over SSH** and **transfer adapters other than `basic`**
  (resumable or multipart uploads). **Reconciling a mirror's LFS store**: an object a mirror lacks
  is not sent again until a later push names it. **A pointer scan of a worker's checkout** before a
  run: forge installs and uses LFS and a failed download fails the checkout, and a project that
  wants more writes it into its own commands.
- **Sideband progress on a clone** — see the CGI limit above.
- **`Forge.Operator.retry_merge/2`.** Cut, where it was pending. The automatic retry against a
  moved head is built; a verb that repeats the merge by hand is not, because what the retry
  leaves is mostly a conflict, which repeating cannot fix — § Where it runs, and what a conflict
  does. A conflict now leaves terminal `merged` by its `on_conflict`; a ticket stuck there for
  any other reason, or in a workflow that names none, is still a dead end.
- **Reconciling a mirror** is still cut: a mirror that was unreachable is not retried and is not
  caught up, it is simply reported as failing until the next push to a matching ref succeeds.
  What is no longer cut is knowing — § What the mirrors say about themselves.

## Issuing a token

`mix forge.git.token` was the only way to get one, which made the product's own instructions —
clone this, push a workflow — unfollowable without a terminal. `/projects/:name/settings` issues
them too, over `Forge.Git.Tokens.issue/2`, which is the same call the task makes.

### One project token, two doors

> **Superseded by `docs/design/tokens.md`** (ticket 96). There is now one kind of token with an
> owner (a person or a project), a reach and seven API areas; the *API access* choice below is
> gone (`api_access` was dropped, its old values converted to areas), a lifetime may be *never*,
> and a person's own token opens git too. What is still true and is not restated there: a token is
> a `git_tokens` row, one secret opens git and the API, the five git choices and what each writes,
> the name, who issued it, last use, a job's token being no part of it, and sweeping. A person's
> token's git access is applied per project and never beyond the person's role there
> (`tokens.md` § Git).

What of the old section still holds (`tokens.md` has the rest):

- A token is a `git_tokens` row and one secret opens git (Basic password at `/git`) and the API
  (bearer at `/api/v1`); there is no second table and no second secret.
- **Git access** is *none*, *reader* (clone and fetch), *one ticket's branch*, *developer*
  (additionally the branch of **any open ticket** — status active or stuck — and never the default
  branch, a done or cancelled ticket's branch, or a conversation's) or *admin* (developer, and
  additionally fast-forwards the default branch, which replaces the default-branch-only shape below).
- **Name**, required, at most 60 characters: the "who" in every audit line. A token that allows
  nothing is refused (`tokens.md` § The model).
- **Who issued it** is recorded (`issued_by_id`, nilified when the user goes). **Last used**, and
  through which door (`last_used_via`: `git`, `api`, `mcp` or `pages` on a job's token; `archive` on a row from before ticket 109).
- **A job's token is not one of these.** It has a `job_id`, git access *reader* or *one ticket's
  branch* and no area, and the changeset refuses one that opens the API **by its own row**. Since
  ticket 109 `Forge.Git.Tokens.authenticate/2` accepts the token of an agent job or a conversation
  and lets the guard decide what it may do (`tokens.md` § A job's access); a command job's is still
  refused there, by the job's kind, and neither check is the only thing between a command and the API.
- **Sweeping** deletes only a job's expired tokens. A hand-minted row is an audit record and the
  author of what it wrote.
- It cannot mint a job-scoped token, and revocation from the UI is refused for a token a job holds:
  revoking it mid-run fails that job, and nothing would record why.

The default-branch-only shape (`git_access: admin` replaces it) is no longer minted from the page;
rows already issued keep working until they expire.

### The default-branch token, and what it costs

The default-branch-only shape exists for one case that has no other route: **importing a repository that already
exists**. A registered project holds a single empty commit (`Forge.Git.ensure_initial_commit/2`),
and putting a project's history into it is not a ticket, not a conversation and not a merge — there
is no branch to review, and the thing being imported is the base every branch would be cut from.
`deploy.md` used to answer this with SSH to the host, and § Not built says why that was never an
answer.

Changing a `.forge/workflow.yml` afterwards is *not* that case: `ForgeWeb.ProjectNewLive` already
routes it through a conversation on its own branch, merged like everything else, and that stays the
way to do it. The token makes it possible to do by hand; it does not become the recommended path,
and no page offers it as one.

It is a real weakening and worth stating as one. The property used to be *no credential that
reaches the network can move the default branch*. It is now *no credential a job holds can move
it, unless a project admin granted that job git *admin*, and one minted for it can, fast-forward
only* (ticket 109, which reversed the earlier *no credential a job holds*; the person chose it
knowingly). What keeps the change bounded:

- **A job's own mint is never a widening.** `Tokens.issue_for_job/3` mints a ticket's branch or a
  conversation's and nothing else, so the credential a job is issued still cannot reach the default
  branch, and a leaked one with no grant cannot either. **What a job may do beyond its branch is a
  grant, not its token** (`tokens.md` § A job's access): git *admin* is granted by a person, applies
  **only where that person is a project admin** (elsewhere it is *developer*, as a person's token's
  *admin* is), is checked against the granter on every push, and is gone when the job ends or a
  person withdraws it.
- **A grant's push is recorded as the granter via the job**, and fast-forward only in the hook as
  any other (the clause is shared with the platform's own merge).
- **Fast-forward only, in the hook.** The clause is shared with the platform's own merge, so a
  token cannot rewrite history the merge could not.
- **The same TTL and the same audit as every other token.** It expires, it is revocable from the
  page that minted it, and the row records what it could do and when it was last used.
- **Minting it is a deliberate choice.** The settings page offers it as git access *admin*, the last of five choice rows, named after the branch and carrying its warning when picked; the mix task's `--default` and `Forge.Release` still mint the older default-branch-only shape.

What it does not defend against is an operator's own token, taken while live, fast-forwarding the
default branch — which is the same authority the operator has by pressing merge, bounded by the
token's lifetime rather than the session's.
