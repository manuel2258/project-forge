# Storage

Scope: the behaviour that holds bytes the database does not — artifact blobs and worker seeds —
and its one PoC implementation, a directory on the platform host served over HTTP by the
platform. A second, S3-compatible implementation would go behind the same behaviour; nothing
above the behaviour may learn which one is installed, and § What would move this to S3 says why
writing one is not scheduled. `docs/decisions.md` settles this much; what follows is the shape.

Two things force a behaviour now rather than later. The worker stops sharing a filesystem with
the platform in milestone 3, so `file:///…/transcript-1.jsonl` stops being a thing the platform
can read. And the seed — after M1, a maintained warm build directory rather than a reproducible
Nix artefact (`docs/measurements.md` § M1) — is hundreds of megabytes that has to reach a cold
worker from somewhere.

## The behaviour

`Forge.Storage`, selected by `config :forge, Forge.Storage, impl: …`, as
`Forge.Push.Sender` already is.

```
@callback put(key, {:file, path} | iodata, opts) :: {:ok, %{size: integer, hash: String.t()}} | {:error, term}
@callback get(key) :: {:ok, binary} | {:error, :not_found | term}
@callback fetch(key, path) :: {:ok, %{size: integer, hash: String.t()}} | {:error, :not_found | term}
@callback stat(key) :: {:ok, %{size: integer, hash: String.t()}} | {:error, :not_found}
@callback delete(key) :: :ok | {:error, term}
@callback list(prefix) :: {:ok, [%{key: String.t(), size: integer}]} | {:error, term}
```

`list/1` is what the archive uses to find what a job left under `job/<id>/` (§ Retention and
archiving). The prefix is validated by `Forge.Storage.Key.validate_prefix/1`: whole segments, then
a `/` or a partial last segment. The local implementation walks the deepest directory the prefix
names and **never returns a temporary file** (any name with `.tmp-` in it, § The local
implementation), so a write in flight is not a key.

**Both a byte form and a path form, deliberately.** A transcript is a few hundred kilobytes and
wants `get/1`; a seed is hundreds of megabytes and must never pass through a BEAM binary. `put`
takes `{:file, path}` for the same reason on the way in. An implementation that can only do one
of the two is not an implementation of this behaviour.

**No `path/1` callback, ever.** The temptation is obvious — the local implementation *has* a
path, and a caller with a path can `File.stream!` it — and it is exactly the callback that makes
the S3 implementation impossible and reintroduces the milestone-1 assumption that platform and
worker share a disk. Callers get bytes, a file they named, or a URL.

**`hash` is `sha256:<hex>`**, the form `artifact_version.content_hash` already carries
(`Forge.Storage.hash/1`). The store computes it while writing, so no caller
reads a file twice to hash it.

## Keys

A key is `<prefix>/<rest>`, lowercase, `[a-z0-9._/-]`, no `.` or `..` segment, no leading slash,
at most 512 bytes. The behaviour validates; implementations do not have to. The prefixes:

- `job/<job_id>/<name>` — per-job blobs. Transcripts land here, one per run.
- `seed/<project>/<seed_id>` — worker seeds. `<seed_id>` identifies the contents, not the time:
  see `docs/design/worker-tier.md` § Volumes and the seed.
- `artifact/<sha256>` — content-addressed blobs an artifact version points at that are not tied
  to one job.
- `upload/<id>` — a file a person attached, staged and then claimed by an act
  (`attachments.md`). **Not content-addressed**, on purpose: identical files would share bytes and
  withdrawing one would delete the other's, and the hash is unknown until the bytes have arrived
  while the key has to exist before.

A job's groups of files are under its own prefix: `job/<job_id>/out-<nonce>/<n>`, the nonce one per
assignment as a transcript's is, and `<n>` a counter rather than the file's name — the name is
the artifact's, carried in the result, and needs to be neither lowercase nor a key.

- `pack/<subject>/<n>.tar.zst` — what the archive made of a ticket's or a project chat's files
  (`Forge.Storage.Key.pack/2`; `<subject>` is the ticket's or the conversation's id, `<n>` the
  generation). **No token is ever minted for one**: `Forge.Storage.Token.sign/3` and `sign_prefix/3`
  raise `ArgumentError` for a pack key, and `verify/3` answers `{:error, :wrong_key}` for one. Only
  the platform reads a pack.

Keys are opaque above `Forge.Storage.Key`, which builds them. Nothing parses a key to recover a
job id **except one place**, `Key.owner_job/1`, which `StoreController` uses to add the bytes of a
`put` to its job's size (§ Retention and archiving); the database knows the job everywhere else.

## How an artifact version points at a blob

`artifact_version.blob_uri` gains one scheme: `store:<key>`. `git:<sha>` is unchanged.

**`file://` rows are read, never written.** `artifact_version` is append-only, enforced by a
database trigger (`platform/priv/repo/migrations/20260911201840_create_artifact_versions.exs`),
so a migration that rewrote milestone-1 rows to `store:` keys would have to drop the trigger to
do it. It is not worth it: the reader understands both schemes, `file://` means "written before
the worker moved off this host", and the set of such rows only ever shrinks. New versions are
always `store:`.

## Serving

Two doors, because there are two audiences and only one of them has a session.

**The operator** reads a blob through the existing authenticated routes. The platform reads it
from the store and serves the bytes. Not a redirect to the store, and never a provider-signed
link: `docs/decisions.md` puts blobs behind the platform so that what the operator can see stays
the platform's decision.

**The worker** has no session. It gets a short-lived token, minted by the platform and carried in
the job assignment (`docs/design/worker-channel.md`), and calls `GET`/`PUT /store/:key`.

The token is `Phoenix.Token.sign/4` over the endpoint's `secret_key_base`, with
`%{key: key, op: :get | :put}` and a `max_age` from config (default 15 minutes). **It is one of two
`Phoenix.Token`s in the codebase**; the other is the page-file path token below. The per-job git token was expected to be the second and is not:
it is 32 random bytes stored as a sha256 hash in `git_tokens`, with the mechanics of
`Forge.Accounts.UserToken`. It is revoked when its job ends and its rows are the audit trail, and a
signed token offers neither (`docs/design/git-hosting.md` § The per-job token).

Three properties this must have, and why:

- **Scoped to one key and one verb.** A token that says "you may read the store" is a token that
  reads every ticket's transcripts. A worker holding a `put` token for its own job's transcript
  cannot overwrite the seed. **The one exception is a job's groups of files**, whose names are
  not known when the token is minted: a `put` token scoped to a *prefix*, the job's own
  `job/<job_id>/out-<nonce>/`, and to nothing above or beside it. It cannot read, and it cannot
  overwrite either — a `put` to a key that exists is refused below — and the platform records a
  member only when its key is under the job's own `job/<job_id>/`, whatever the worker reports.
- **Short-lived, minted per assignment, sized to their use, and ended with their job.** The
  lifetime is signed into the token (`Forge.Storage.Token.sign/3`), so a verifier does not apply one
  number to all of them. Most live `token_max_age`, fifteen minutes. The transcript `put` is minted
  at assignment and used when the job stops, and between the two lie the job's preparation as well
  as its time limit: the worker starts the clock only once the clone and the seed are ready
  (`ForgeWorker.Link`'s `prepare_and_run/5`, and `ForgeWorker.Job.Conversation` for a chat), so a
  slow first seed fetch is time the clock never sees. So it lives the run's time limit
  (`Forge.Jobs.timeout_ms/1`), plus a preparation margin — `preparation_margin_ms` under `config
  :forge, Forge.Jobs`, an hour — plus the ordinary fifteen minutes: three hours and a quarter for a
  workflow job on the engine's two hours, twenty-five hours and a quarter for a conversation. At a
  flat fifteen minutes every transcript of a longer job was refused as `expired_token`, and at the
  clock alone so was that of any job whose preparation outran the fifteen minutes. A conversation's
  `history` tokens — a `get` for each earlier transcript on its ticket (`Conversations.history/2`)
  — are read only once the worktree is prepared, so they carry the same margin over the ordinary
  fifteen minutes; the seed's `get` is spent as preparation begins and does not. The hour is a
  generous guess rather than a measurement. M4's 35-second cold start is not the figure for it:
  most of that is booting the machine and populating its Nix store, and neither is inside the
  window — a machine is up before it is assigned anything, and the runner enters the project's
  environment after the clock has started. What is inside it is the seed fetched and unpacked, which
  M4 put at 3.3 seconds for 192 MiB over loopback, and the fetch of the branch into the snapshot,
  which it did not time. A provider's network makes the seed slower by an amount nobody has
  measured, and a project with no seed is cloned whole, which nobody has timed either. The per-job
  git token already had the same room — it outlives the clock by `git_token_ttl_minutes`, ninety
  minutes (`docs/design/git-hosting.md` § The per-job token).

  **A time limit has no maximum** (`workflow-grammar-v1.md` § Timeout), and a token as long-lived as
  a limit of a thousand hours would be a credential nothing could take back. So **a token minted
  for a job names it** (`job` in the signed payload) **and stops working when the job ends**:
  `Forge.Storage.Token.verify/3` checks the lifetime, then the key and the verb, then asks
  `Forge.Jobs.tokens_ended?/1`, and an ended job's token is refused as `expired_token` — as a lapsed
  one is, so a caller learns nothing about why. The lifetime above stays as the backstop: a token is
  refused at the earlier of its job's end and its lifetime, so none lasts longer than it did for
  the same limit. The job a token names is the job it was *handed to*, never the job whose blob it
  reads: a forked session, an earlier job's transcript and an entered command's log all belong to
  finished jobs, and naming their owner would refuse them at once. A missing job row counts as
  ended.

  **What a run uploads as it ends still arrives.** A job has ended when the platform has recorded it
  `finished`, and for every ending but one that record is the worker's own report, sent after its
  uploads — the transcript, the session, a command's log and groups of files — so none is refused.
  The exception is a **cancel**: `Forge.Engine.cancel/2` and the stop of a ticket finish the job and
  close its run before the machine has stopped, and the worker kills the harness, uploads and only
  then reports `hibernated` (`ForgeWorker.Link.finish/7`). A cancelled job's tokens therefore work
  until its `finished_at` plus `token_max_age`, fifteen minutes. A job that parks for its commands
  or stops on a question has not ended, and its tokens keep working. Tokens not minted for a job —
  the seed token `mix forge.worker.new` prints, and the page-file token below — are the lifetime
  alone.
- **Not a bearer of identity.** The token authorises an operation on a key. It says nothing about
  who the worker is; that is the channel's job, and it happened before any token was minted.

**A key that is gone because the archive took it is not a missing one.** The `Forge.Storage`
wrapper's `get`, `fetch`, `stat` and `read_range` turn a `:not_found` into `{:error, {:packed, at}}`
or `{:error, {:removed, at}}` when `Forge.Archiving.gone/1` finds the key among a ticket's archive
entries (one indexed lookup, made only on a miss, so a hit costs nothing more). The worker's door
answers a packed file **409 `packed`** and a removed one **410 `removed`**; the operator's, the API's
and MCP's say the same in words, and `pages.md` and `ui.md` say how a page and the Docs list draw
them. The store decides, so that no door learns the archive's rules by itself.

A `put` to a key that exists is refused (409). Blobs are immutable — the artifact model says so —
and the store is not the place to discover that a job ran twice. **The one exception is a person's
file withdrawn** (`attachments.md` § Withdrawing): its version's record stays and its bytes are
deleted, and the staging sweep deletes bytes no act ever claimed.

**A `get` streams.** `GET /store` fetches the blob to a temporary file and sends that, as the
operator's door does, and removes it after; it used to read a whole blob into memory, which a 500 MiB
attachment would make a cost per download. A `put`'s temporary file is removed on failure too.

**The archive was a third door, and is gone** (`archive.md`, retired by ticket 109): `/archive`,
authorised by the job's git token, is removed. What it served a job is now read through MCP and the
API's raw download, **authorised by the job's token under the guard** (`tokens.md` § A job's
access), and both read through `Forge.Artifacts.served/2` like the operator's route does, so a
large file is fetched from the store into a temporary file and sent, and removed after. A version is
named by its id and its name, never by a store key: a key never leaves the platform on this door.

**A page's files are a fourth door** (`pages.md`): `/page-files/:token/:file`, which the sandboxed
frame of a page loads its own script, images and video from. The frame's document has an opaque origin
and the session cookie is `SameSite=Lax`, so the browser sends no session on its requests; the path
carries a `Phoenix.Token` (salt `"forge page"`, 24 hours) over the viewer and the page version
instead. **This is the one token that travels in a path and not in a header** (§ The token is a
header), and the reason is that a page's relative references (`app.js`, `clip.webm`) can only
inherit a path, never a header. What keeps that safe: `PageFileController` checks the viewer's reach
to the page again on every request, so a member removed loses the files at once (the 24 hours only
bounds a leaked path); every response is `Referrer-Policy: no-referrer`, so the path never leaves in
a `Referer`; and no response sets a cookie. It reads through `Forge.Artifacts.served/2` as the
others do, and answers `Range` with `206` and `Accept-Ranges` through `Forge.Storage.read_range/3`,
a range capped at 8 MiB a response — **the only door of the platform that is seekable**.
The reserved name `forge-page.js` is served from the platform's own library and never from a blob.

**A copy's download is not served from here.** A download of a ticket's command copy passes
through the platform from the machine that holds it to the browser or the API client, as it is packed,
and **nothing of it is stored**: not in the store, not on the platform's disk (`worker-channel.md` §
Protocol 18). Like LFS objects and the repositories, it is served without passing through `Forge.Storage`.

## The local implementation

`Forge.Storage.Local`, writing under `<root>/<key>`, where the root (`Forge.Storage.Local.root/0`)
is the `:dir` of `config :forge, Forge.Storage`: `FORGE_STORE_DIR` when it is set, and otherwise
`store/` under `FORGE_DATA_DIR` (default `tmp/forge`), beside the rest of the platform's data.

- Writes are to a temporary file in the same directory, then `File.rename/2`. A crash mid-write
  leaves a temp file, never a short object that `stat` would report as whole.
- The key is validated, then the path is built from it and checked to still be under the store
  root, so a key that smuggles a traversal past validation fails twice.
- `delete/1` on a missing key is `:ok`. The caller wanted it gone.
- No fsync. This is a PoC on the operator's machine; a power cut loses the last transcript and
  the ticket's documents are in Postgres.

## LFS objects are not in the store

Git LFS objects (`git-hosting.md` § Git LFS) live in each repository's own `lfs/objects`, not here,
and nothing should move them here on the reading that "content-addressed blobs" invites. An LFS
object is source, and the store is the most replaceable thing the host holds; the mirror's
`post-receive` hook pushes what is in the repository's own directory with no help from the platform;
and the store's § Open (*deletion has no policy*) stays true of the store, where LFS objects have a
policy of their own. `§ What would move this to S3` therefore never covers them: they share the
host's disk with the repositories.

## What would move this to S3

**Durability is not it, and that is the change of mind.** This note and the plan both said the
closing step would swap in an S3 implementation "so seeds and blobs survive the platform host".
A bucket does not deliver that on its own: `artifact_version.blob_uri` is the only mapping from a
key to what it means, and § Keys makes keys opaque on purpose, so a store that outlives its
database is bytes with no names. Of the three things a host holds that must survive it — Postgres,
the bare repositories, the store — this is the most replaceable: a seed is a warm build directory
a job can rebuild, and a transcript is history rather than state the platform runs on. The
repositories have the mirror; Postgres has nothing; one backup covers all three. So the answer to
"it does not survive the host" is a backup, and `docs/decisions.md` records that.

Two things would change it, and both are measurable rather than arguable:

- **The host's disk becomes the binding constraint.** § Open says nothing deletes a transcript or
  an old seed, and seeds are hundreds of megabytes per project. Local means the ceiling is the
  host's disk, so the number to watch is the store's size against it. Retention is the cheaper
  answer first; a bucket is the answer when retention is not enough.
- **The store has to outlive the host it sits on** — a platform that is rebuilt, containerised or
  moved often enough that restoring a directory from a backup is the thing that hurts.

When one of them bites, the implementation replaces one module and a config key. It gets
`{:file, path}` for the seed and streams it, gets bytes for a transcript, computes the same hash,
and mints its own tokens — except that it does not, because tokens are the platform's
(`Forge.Storage.Token` is not a callback). A provider that can sign URLs is welcome to; the
platform still serves the operator's blobs itself.

What would break it, and therefore what this note forbids: a `path/1` callback, a caller that
`File.exists?`es a key, a key with a scheme in it, and any assumption that `put` is atomic across
two keys.

## Retention and archiving

What the platform keeps of a job's events and files, and for how long. **A ticket is archived 30 days
after it is done or cancelled** (`FORGE_ARCHIVE_DAYS`): its text files are packed into one compressed
file, its binary files and builds are removed, and the harness stream of every job it ran is swept.
A project chat is archived the same way 30 days after it ended for good. *Archived* here is the
state of a ticket or a chat, and *packed* and *removed* are what becomes of a file; it is not the
retired `archive.md` folder of a job.

The event log (`events`) is append-only and the record of what the platform did
(`docs/decisions.md`); the part of it that is the harness's stream is also the part that is most of
it, and nothing reads a finished job's stream that the transcript blob (`transcript-*`, written by
the worker when a run ends) does not hold in full.

**Kept forever, on every job:** every event whose type does not start `job.harness.` — `job.*`
lifecycle, `transition.*`, `approval.*`, `ticket.*`, `merge_queue.*`, `chat.*`, `step.*` and the
rest, which the engine reads (`Engine.rounds/1`, `rejection_note/1`) — and of the harness's own
six, each still read once its job is over:

| Kept | Read by |
|---|---|
| `job.harness.text` | the queue's and the conversation list's *last said*; a conversation's Talk |
| `job.harness.delivered` | the fold that tells which message the agent was given (`conversations.md`) |
| `job.harness.started` | the project's observed model |
| `job.harness.finished` | the end of a run, as the harness reported it |
| `job.harness.rate_limit` | each credential's windows (`capacity.md` § Engine support) |
| `job.harness.memory` | the memory warning on the job page |

**Step events are lifecycle events.** A command's `command.step` and `command.steps_unrecorded`
(ticket 84, `worker-tier.md` § Looking into a copy) are outside `job.harness.*`, so
`forge_event_swept/1` keeps them for good and its list does not change. **A line of a command's
output is not an event at all**: the page reads it live from memory, and after the command ends from
a second blob beside the log, `job/<id>/times-<attempt>-<nonce>.txt`, one decimal millisecond per line
(it is uploaded under its own key and token, and recorded as `times` on `job.finished`).

**Swept:** every other `job.harness.*` type — `tool_use`, `tool_result`, `notice`, `retry`,
`starting`, `correction`, `control`, `usage`, `unknown`, `malformed` today, and **any harness type added later**, unless
it is added to the kept list. Spend is on `job_runs` and reads no event.

**When.** The sweep is part of archiving a ticket (§ What archiving does to a ticket), not a schedule of its
own: it is made once, for every job of the ticket, in the transaction that records the archive. So
`events` holds a ticket's whole stream while the ticket is open and for 30 days after it is closed —
about *the longest ticket plus 30 days* — and **a ticket that never finishes, or a conversation that
never ends, keeps its stream**. `pending`, `running`, `waiting` and `parked` jobs are never swept,
because a ticket with one is not due. A ticket that is done again and archived again is swept again
for the jobs it ran since; the rows an earlier archive lost stay lost.

**How.** Per subject, in one transaction, `DELETE … WHERE job_id IN (the subject's jobs) AND
forge_event_swept(type)` and, for each job, a `job.swept` event (`removed`, `archived: true`, `at`,
`ended`), which the job page reads to draw its line (`ui.md` § The job page). The run's own record
is one `archive.run` event a day (§ The daily run). **The `events.swept` event is no longer
written**; the ones already in the log stay.

**The database holds the line, once.** `forge_event_swept(type)` is an immutable SQL function that
says which types may go. The `events_append_only` trigger calls it: an `UPDATE` is always refused,
a `DELETE` is refused unless the row's type is one the function says is swept, and the sweep selects
by calling the same function — so the trigger and the sweep cannot hold two lists, and a sweep that
reached a lifecycle event or a kept type would fail at the database, not only in a test. Age is the
sweep's rule alone, because a trigger cannot read configuration. Changing the kept list is a
migration that replaces the function.

**`thinking_tokens` is never recorded.** Claude Code ticks a running counter as a `system` message;
it was 38% of all rows (105k of 280k in prod, 2026-11-20) and it was only ever drawn behind the "Show N harness notices" count, which nothing else reads. The worker does
not emit it (`claude-code-events.md`) and the platform refuses a `job.harness.notice` whose subtype
is `thinking_tokens` from a worker of any release.

**The migration** that added the function deleted every existing `thinking_tokens` notice, runs the
first sweep at the retention period configured when it ran, added the indexes the pages read by
(`(ticket_id, type, seq)`, `(job_id, type, seq)` and two partial ones that pair a call with its
result), and a second migration compacts `events` (`VACUUM FULL`), so that the space every deleted
row held goes back to the disk: the table is the size of what it kept. It holds `events` for its
duration, in a deploy that is not yet serving. **Later sweeps do not compact**; the space they free
is reused by Postgres.

**A swept job's transcript.** The transcript blob holds every call and its whole result, where an
event kept the first 4 KB. A workflow job's is a version of `transcript-*` on its ticket; a
conversation's is recorded as a version when its process ends, `transcript-chat.jsonl`, served by
the conversation's artifact route to its project's members. A conversation that ended before this
was recorded has none, and says so. **A transcript is text, so archiving packs it**; it is read again
once the ticket is unpacked (§ Unpacking).

### What archiving does to a ticket

**Due.** A ticket is due when all of these hold (`Forge.Archiving.Run`):

- its status is `done` or `cancelled`, and it is not on hold (`held_at` is empty: a cancelled ticket
  still held is not archived);
- 30 days have passed (`FORGE_ARCHIVE_DAYS`, a whole number of at least 1) since the later of
  `GREATEST(COALESCE(closed_at, updated_at), MAX(jobs.finished_at))` — `tickets.closed_at` is set when
  the status becomes done or cancelled and cleared when it opens again;
- no job of it has a status other than `finished`, so a conversation that is hibernated still blocks;
- it has no archive yet, or its archive is marked `repack` **and is packed** (a repack waits for an
  unpack to run out, because settling it deletes the copies the unpack restored for their seven days), or
  its `archived_at` is before the moment it was last done: **a ticket done again is archived again**,
  whether its archive is packed or unpacked.

A **project chat** (a conversation with no ticket) is due when it is `finished`, ended for good
(`Conversations.ended_ids/1`), its latest `chat.ended` event is older than the cut-off, and it has no
archive or a packed one marked `repack`. A chat on a ticket is archived with its ticket.

**What it holds.** The candidate files are everything `Forge.Storage.list/1` finds under
`job/<id>/` of each of the subject's jobs, and every `store:` blob a version of an artifact on the
ticket or its jobs names, less: a key that already has an entry, a key a version outside the subject
names, and a key another job's recorded `session_blob` names. **A done release ticket's pinned
release files are kept untouched**: the versions of artifacts in its `release_files` groups (the
`group/` prefix) are neither packed nor removed.

**Text is packed, anything else is removed.** Each candidate is sniffed by its first 64 KiB: valid
UTF-8 (a sequence cut at the end of the sniff is allowed) with no NUL is text; anything else — an
image, a video, a build, a tarball — is removed. **A file the store holds and cannot read** (any error but *not there*) **fails the
subject**, which is counted in `failed` and left as it was: it is not taken for a binary one, because
what is removed has no copy anywhere. A removed file's row stays: its name, its size and
its date are the entry, and a door says *removed* for it and never *missing* (§ Serving).

**The pack** is one file, `pack/<subject>/<generation>.tar.zst` (`Forge.Archiving.Pack`): an
`:erl_tar` archive whose members are named by store key, compressed with OTP 28's `:zstd` at level 19, window
log 27 and long-distance matching, streamed 1 MiB at a time. It is read by hand with
`zstd -d --long=27 < pack | tar -x`. **No dependency was added.** Extraction refuses a member whose
name is not a valid store key, and decompression is capped at window log 27.

**The order, which is what makes a crash harmless:**

1. Fetch each text file to a temporary directory and check its hash against the version's
   `content_hash`. **A mismatch fails the subject** and leaves every raw file where it is.
2. Delete anything already at the next `pack_key`; build the pack, `put` it, read it back, extract
   it and check every member's hash. A mismatch deletes the new pack and fails the subject.
3. One transaction: lock the subject, check it is still due, upsert the `archives` row
   (`generation + 1`, `old_pack_key`, `settled: false`) and its `archive_entries`, delete the
   subject's swept harness stream and record `job.swept` for each job it touched (§ Retention
   and archiving), record `ticket.archived` or `chat.archived` (the generation, the packed, removed
   and kept counts and bytes, the pack's bytes, the bytes saved and the stream events removed), and
   set `blob_bytes` to the pack's bytes plus the bytes kept.
4. **Settle**, after the commit and under the archive's row lock: delete the raw bytes of every entry
   (only the removed ones while the archive is `unpacked`) and the old pack, then set `settled: true`.

A crash anywhere leaves `settled: false`, and the next run finishes it. A second pack **carries the
old pack's members** minus the ones a person withdrew, so a ticket archived again never loses what the
first archive packed.

### Sizes

`tickets.blob_bytes` and `jobs.blob_bytes` (project chats) say what a subject's files weigh, so the
page can say so without listing a store. **`NULL` means not counted yet**, which is what every ticket and chat
is that existed before the archive: adding to it leaves it `NULL`, and the daily run counts every
subject with none and no running job. A row made since starts at **0** (the column's default and the
schema's), which is true of it, so a new ticket has its `storage` fact from its first write. After
that it is kept up:
`StoreController.update` adds a `put`'s bytes to its job's (`Key.owner_job/1`), `Attachments.claim`
adds a pool's, `Attachments.withdraw` subtracts a file's, and archiving sets it to the pack plus what
was kept. The first count can be off for a subject that uploaded during its own count.

### The daily run

`Forge.Archiving.Sweeper` (off in the suite) starts the run once a day (`every_ms`), the first time
ten minutes after boot so that a deploy does not archive before it is serving. `Forge.Archiving.Run`
does, in this order: settle every unsettled archive; expire unpacked archives past their date (§
Unpacking); prune sessions (§ Sessions); count what has no `blob_bytes`; archive the due subjects,
oldest first; and record one `archive.run` event — `archived`, `failed`, `saved`, `stream_events`,
`sessions_files`, `sessions_bytes`, `settled`, `expired`, `counted`, `days`, `cutoff`, counts and
dates and never a name or a payload — even when nothing was due, so that a run that stopped is visible
as an event that stopped. One subject failing to archive is logged and counted in `failed` and never stops the
others; a failure to settle, expire or count is logged and is not in `failed`.

### Unpacking

`Forge.Archiving.unpack(subject, actor)` puts a packed subject's text files back in the store **for 7
days** (`unpack_days/0`):

- A subject with no archive answers `{:error, :not_archived}`. An already unpacked subject restores
  nothing and moves the date.
- Otherwise: one transaction marks the archive unsettled; a second, with no timeout, locks it, fetches
  and extracts the pack, skips withdrawn keys, checks each member's hash against its entry's
  `content_hash`, `put`s the members the store does not already hold, and sets `state: unpacked`,
  `unpacked_until` (now plus 7 days), `unpacked_at` and `unpacked_by`, `restored_bytes` and
  `settled: true`, and records `ticket.unpacked` or `chat.unpacked` (what was restored, the bytes and
  the date). **Removed files do not come back**: they are drawn as removed still.
- A pack that cannot be read rolls the second transaction back with `{:error, {:unreadable_pack,
  reason}}`; the partial copies are deleted at once, and by the next run if that fails.
- **The run expires it**: once `unpacked_until` has passed, the subject is closed and no job of it is
  live, the settle deletes the restored copies and the archive is `packed` again. **An open ticket is
  never expired**, so a refused restore leaves a ticket unpacked for the 7 days and no longer.

Who may unpack is `Operator`'s (`ui.md` § The details): `Operator.unpack/2` is guarded like
`restore/2`, `Operator.unpack_chat/2` is open to any member of the project and only for a project
chat, `Operator.restore/2` unpacks a packed ticket first, and `Operator.transition/4` unpacks a packed
`done` ticket first when a person moves it. The last one is asked only of a request the engine would
not refuse at the door (`Engine.check_choose/3`), and **only of someone who may unpack** (a person
with `:use`, a token with Tickets *write* as well as the Decisions *write* the transition needs): a
bearer with Decisions *write* alone is refused `:forbidden` where the ticket is packed, and a refused
request unpacks nothing. What the move meets inside its transaction (a reopening conflict) is not
asked first, so such a refusal leaves the ticket unpacked for its seven days. Opening a conversation on a packed ticket answers
`{:error, :packed}`, and so does `Conversations.sendable/2` for a chat of a packed ticket or a packed
chat: a conversation needs its files.

A person withdrawing a file (`attachments.md` § Withdrawing) that a pack holds calls
`Archiving.note_withdrawn/1`, which marks the archive `repack`: unpacking skips the key and the next
run builds a pack without it. A file already removed needs nothing. **A pack left with no member
is deleted** and the archive has no pack; a file withdrawn *while* the pack was being built has no
entry to mark, so the record that commits it marks the archive `repack` itself when any of the
pack's new members is withdrawn by then.

### Sessions

A job's session snapshots (`job/<id>/session-…`) are for resuming it; once a newer one is recorded the
older are dead weight. `Forge.Archiving.Sessions.prune/1` deletes every one except the recorded
`session_blob` key and the keys in its own folder numbered above it (`<n>.jsonl`), subtracts their
bytes, and sets `jobs.sessions_pruned` only if the row still names that key. It runs after
`Jobs.complete/2`, `Jobs.hibernate/5` and `Conversations.record_turn`, never raises, and **a job with
no recorded session loses every snapshot unless it is pending or running**. **The daily run's pass
(`prune(id, sweep: true)`) leaves a job that is running now alone**, asked again after the listing,
because each assignment uploads into a `session-<nonce>/` folder no row names until the run ends. The first daily run
prunes every job that predates it (`sessions_pruned` is false for existing job rows, true for
commands').

### Not verified here

- **The first run on a real node is long**: every closed ticket is due at once, one at a time, and
  `zstd` at level 19 is single-threaded — how long that takes is not measured.
- **Memory of a level-19 context with a 128 MiB window** on the production host is unmeasured.
- **The hash check** assumes a version's `content_hash` equals the store's hash of its bytes; the
  suite holds it for what forge writes, not for every row a node has ever had.
- No real node has archived a real project's tickets.

## Open

- **Deletion has a policy for a ticket's and a chat's files, and for nothing else.** § Retention and
  archiving packs a ticket's text and removes its binaries 30 days after it is done; the staging sweep
  deletes bytes no act ever claimed, and a person withdrawing a file (`attachments.md`) deletes
  that one. **Not under any policy:** `seed/<project>/…` (old seeds), a staged upload the
  attachments sweep has not reached, and any blob that no ticket's or chat's jobs and versions name.
  A ticket that never finishes keeps everything.
- **People's files are now the fastest way the store grows**: 500 MiB a file and 5 GiB a pool, with
  no limit per project or node beyond that. Attachers are trusted project members; a closed ticket's
  attachments are packed or removed like its other files after 30 days.
- **The seed's transport form is not settled here**, because it is the worker tier's question —
  and it has settled it: a compressed tar, not a `btrfs send` stream. See
  `docs/design/worker-tier.md` § Volumes and the seed.
- **No integrity check on read.** `stat` reports the hash the store recorded at write; nothing
  re-reads a blob to confirm it. A local disk that silently rots is out of scope.

## The token is a header

A store token goes in `Authorization: Bearer <token>`, never in the query string (a page-file path
token is the one exception, above), for the reason
`docs/design/worker-channel.md` § Authentication gives at greater length: a URL is recorded by
every proxy and access log on the path, and a request header is not.

It matters less here than it does for the channel — a store token is scoped to one key and one
verb and most expire in minutes — but the two are minted by the same platform and read by the same
worker, and having one rule instead of two is worth more than the minutes of exposure it saves.
