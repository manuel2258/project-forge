# The project's archive

A job, and a conversation, can read the whole of its project's past: every document every ticket
ever produced in every version, the files they uploaded, and a ledger of every job that ran. It
is a read-only folder, `$FORGE_JOB/archive/`, and **nothing in it is copied when the job starts**:
a file's bytes are fetched the first time the agent opens it.

Ticket 24 asked for it, and the person who owns the project answered the two questions that shaped
it: fetch on demand, because fetching everything at every start is not practical; and documents
*and* files, every version, with a file of the jobs that ran, so that a job can analyse the project
and not only quote from it.

## What it widens

- `docs/decisions.md` said every job is handed ticket *bodies only*. That is still true of
  `tickets/` and of `inputs/`, which stay the only **pinned** inputs. It stopped being true of what
  a job may *read*.
- `ticket-proposals.md` § A mounted filesystem, now (it was § Not a mounted filesystem) rejected a mount that fetches on open, for four
  reasons. Each is answered there, in the note, now; the cost it named was a megabyte of bodies and
  here it is every version and every blob of a project, which no job can be handed up front.

## Why it is `archive/`

`history/` is taken: a conversation already has `$FORGE_JOB/history/<state>/<attempt>/` with the
transcripts of earlier jobs (`conversations.md`). Transcripts, logs and a conversation's chat
history are **not** in the archive. The name is `ForgeCore.Workflow.archive_dir/0`, beside
`tickets_dir/0`, and the preambles state it in the same list as `tickets/`.

## Layout

The platform composes it; the worker serves it. Names are decided on the platform, and the worker checks each again (`Tree`) before it will show it.

```
archive/index.md                 # taken at <time>; one line per ticket, every status
archive/jobs.tsv                 # every job of the project: header row, `n/a` where absent
archive/<n>/jobs.tsv             # the same, that ticket only
archive/<n>/<name>               # the latest version of a document or file, its original name
archive/<n>/<stem>.v001<ext>     # each version; zero-padded to 3, wider past 999
archive/<n>/<group>/<file>       # a `name/*` member: the artifact name's `/` is a folder
archive/<n>/attachments/<file>   # a file a person attached to the ticket (attachments.md); a withdrawn version is not here
archive/<n>/<page>@data.json     # a page's store as it is now, inline (pages.md); one per page that has a version
```

- **People's files** (`attachments.md`) are blobs of the ticket like any other and are listed and
  versioned as they are (`attachments/shot.v001.png`). **A withdrawn version is neither listed nor
  served**, and the newest version not withdrawn takes the plain name. A project chat's files are not
  here, as its other artifacts are not.
- **A page's data** (`pages.md`). A page's files are blobs `<page>/<file>` and are listed as a group's
  are (`archive/<n>/<page>/index.html`). Beside them `Forge.Archive.ticket/2` appends one inline file,
  `<page>@data.json`, for each page of the ticket that has a version, holding `{page, version,
  files, keys: {key: value}}`: **the values only** — no writer, no counter, as `jobs.tsv` holds no
  identities — so a later ticket or chat can clone a page by copying its files and seeding a new store
  from it. `@` is valid in a `Tree` name and never in an artifact name, so the file cannot collide with
  an artifact. It is the page's store **live, not pinned**: it is bounded by the store's 4 MiB limit
  and a listing's 60 s TTL refreshes it, and it is read only here. A project chat's pages are not
  here, as its other artifacts are not.
- **Documents, presentations and blobs** of every ticket, of every status. **Not** the changeset
  (that is git, and the agent has the repository), **not** `proposal-*` (they stay in `tickets/`),
  not a job's transcript or raw harness output, not the artifacts of a project chat (a ticket chat's documents are the ticket's, and are here). A command's log that the
  workflow declares among what it produces is a file like any other and is here.
- `index.md` has a line per ticket — number, title, type, state, status, and what it holds
  (documents, files and versions, which counts every version of both) — and says when it was taken. A ticket still in flight shows the
  versions that exist when its folder was last listed; the ticket the job belongs to is in it.
- `jobs.tsv` columns: `ticket state attempt kind outcome status started_at finished_at turns
  usage model effort memory_max cores runs extensions extension_tokens restarted
  extension_seconds`. `runs` counts `job_runs`. The last four are appended after the others, so a
  reader by position keeps working: `extensions` counts the job's extension records,
  `extension_tokens` is what they gave in total (0 when none), `restarted` is `true` for an attempt
  a person's *Run again* started and `false` for every other job, and `extension_seconds` is the
  time they gave in total, a whole number of seconds (0 when none) — appended after `restarted`
  rather than set beside `extension_tokens`, because a column inserted there would move `restarted`
  for a reader by position. Counts and amounts only: not who, and not the note. Where the platform
  recorded nothing (an old row, a job that never started) the field is `n/a`, not omitted. **No
  credential, no machine, no owner**: the file says what ran and not who paid (the person's answer
  on ticket 24).
- **`jobs.tsv` and `index.md` are the platform's.** An artifact called `jobs.tsv` is not listed
  (and the name is logged), so the ledger cannot be shadowed by a file an agent wrote.
- **Version names.** `plan.md` is the latest; `plan.v001.md`, `plan.v002.md` … are each version. A
  name with no extension (`ticket`) becomes `ticket.v001`. If two names collide, or a file and a
  folder do, the later in sort order is dropped and logged — the tree is never ambiguous.
- **A name is one segment** (not empty, not `.` or `..`, no NUL, at most 255 bytes) or
  `group/segment`. The check is lexical and it is the whole model, which is sound for the reason
  `CLAUDE.md` asks every guard to give: **the worker never turns a name into a path on its disk.**
  The tree is in memory, a lookup is by exact key in a map, and the cache is keyed by the version's
  id.

## The door and its grant

`GET /archive`, `GET /archive/tickets/:number` and `GET /archive/tickets/:number/:ref`, served by
`ForgeWeb.ArchiveController`, with no session, beside `/store`. The first lists the root, the second
one ticket, the third is a version's bytes, exactly as `Forge.Artifacts.served/2` serves them.

- **The grant is the per-job git token** (`git-hosting.md` § The per-job token): minted per
  assignment, scoped to a project, hashed at rest, revoked when the job ends, its rows the audit
  trail. `Forge.Git.Tokens.authorise_job/1` accepts only a live token that carries a `job_id`; an
  operator's token has none and is refused here. Nothing was added to the schema.
- **The project is the token's, never the path's.** Every query is scoped by the project on the
  token row. A ref that belongs to another project, a git version or a proposal is `404`, the same
  `404` as one that does not exist; every token failure is the same `401`.
- `GET` only. There is no other verb on the path.

## The worker's side

The worker has no FUSE helper (`fusermount3` is not on the image) and no room for a daemon, but its
kernel ships `9p` and `9pnet_fd`. So **the worker serves 9P2000.L itself, over a unix socket, and
root mounts it** with the kernel's own client:

```
mount -t 9p -o trans=unix,version=9p2000.L,ro,nosuid,nodev,noexec,access=any,cache=none \
  <private dir>/s $FORGE_JOB/archive
```

`<private dir>` is `$TMPDIR/forge-archive-<16 hex digits>`, mode 0700, made with `File.mkdir/1`
(which refuses a name that exists) and removed with the server. It is not beside the job because a
unix socket's path is at most 107 bytes and the socket beside the job would be `<root>/jobs/<uuid>.worker/archive.sock`, 76 on
the image and more on any longer root. A worker killed outright leaves the directory and a dead
socket in it.

- `ForgeWorker.Archive.P9` is the codec; `Tree` the pure layout; `Client` the HTTP; `Server` the
  socket; `Mount` the one place that runs `mount` and `umount`. Only `Mount.NineP` needs a real
  machine; the rest is tested by speaking 9P to the socket from ExUnit.
- **Read-only is the server's rule as well as the mount's.** Every message that would change
  anything, and `lopen` with a write, truncate, append or create flag, is `EROFS`. A file is mode
  0444 and a folder 0555, owned by root.
- **Extended attributes: none.** `Txattrwalk` with an empty name is the client's `listxattr`, and
  is answered `Rxattrwalk` with size 0: an empty list, from any fid that is not itself an attribute fid. The new fid holds
  nothing and has no path; a `Tread` of it gives zero bytes at any offset without a `Tlopen`, a
  `Tclunk` drops it, and a walk, open, `getattr`, `readdir` or further `xattrwalk` on it is `EBADF`, so it
  never reaches the file or folder it came from. A named attribute is `ENODATA`, which is right
  for one that does not exist; creating one is `EROFS`; an unknown fid is `EBADF` whatever the
  name. Answering `ENODATA` to the list made `ls -l`, `cp -a` and `tar --xattrs` print an error
  per path, and `cp -a` exit 1. The kernel sends no `Tread` for a size of 0, only the clunk.
- **Listing and reading.** Attaching, `stat` of the root and `statfs` fetch nothing; listing the root, or walking into it,
  fetches the root listing (two small files and the ticket numbers) and no file's bytes. A ticket's
  listing is
  fetched on the first walk or `readdir` into it and again once `:archive_listing_ttl_ms` (60 s)
  has passed, so a ticket in flight shows new versions; a directory or file opened keeps the
  instance it opened, so a refresh never tears a read. A file's bytes are fetched when it is
  **opened**, streamed to a temporary file under the job's root-only worker directory, checked
  against the listed size and sha256 where one was kept, and only then renamed into the cache,
  keyed by the version's id. A second open is served from the cache; two opens at once share one
  fetch.
- **A failed read is bounded and says why.** Connecting takes at most 10 s and a transfer has to
  make progress every 30 s — no progress, not total size, so a gigabyte file is not cut short. The
  error is a plain errno: `ETIMEDOUT` (platform unreachable, or too busy for 30 s), `ENOENT`
  (gone), `EACCES` (the grant ended), `EIO` (it arrived damaged, or the platform failed with a
  status that waiting does not mend, a `500` among them). A failed fetch leaves nothing in the
  cache and the next read tries again; the file is never there half-written.
- **A busy platform is waited out.** `429`, `502`, `503` and `504` — the proxy turning a burst
  away, or a platform restarting — are not answers about the file, so the worker asks again, for a
  file and for a listing alike, for up to 30 s of waiting in all (`ForgeWorker.Archive.Client`; the last try then has the rules above, so a platform that stalls on it can take longer). A
  `Retry-After` of whole seconds is a floor: the next try is no sooner. Without one, the pause
  starts at 250 ms and doubles, and either way a random addition of up to half of it keeps the
  reads of one `grep -r`, which the proxy turned away together, from coming back together. A
  `Retry-After` that would pass the 30 s fails the read at once, and one that is not a count of
  whole seconds (a date, a fraction, a negative, text) is not obeyed: the backoff stands in. After
  30 s the read is `ETIMEDOUT`, and the worker writes one `archive.failed` warning naming the
  ticket, the file (or the listing) and the last status; a wait that ends well writes nothing.
  `401`, `403`, `404` and `500` are answers and are asked once, and a connection that cannot be
  made is `ETIMEDOUT` at once. Every try is the same URL with the same bearer header and no
  redirect. A cold `grep -r` over a large archive against a proxy that limits `/archive` is slow
  rather than broken; `docs/deploy.md` § Behind a proxy says why `/archive` is not limited.
- **Lifetime.** The server and the mount are made after the job directory is prepared and the slice
  has handed it to the job's user (its recursive `chown` must not meet the mount), and before the
  process starts. They are gone before the files are handed back: `umount -l` and closing the socket
  run in the runner's cleanup and again, idempotently, before every `Slice.leave`, so that the
  `chown -R` that takes the files back never walks a read-only mount. A resume prepares again: a new socket, an empty
  cache. The worker's start unmounts every 9p mount under the jobs root, read from
  `/proc/self/mountinfo`; `Dir.sweep/2`, which runs whenever any job ends, releases only the one
  directory it is about to remove, and only once that directory is stale — another job's archive on
  the machine is live.
- **A worker with no mount** (`FORGE_ARCHIVE` unset: a developer's machine, the test suite) puts one
  `README.md` in the folder saying so. The kernel mount is `FORGE_ARCHIVE=9p`, which the worker
  image sets as it sets `FORGE_SLICE`.
- **Protocol 9.** A worker older than it would start the job without the folder and say nothing, so
  a workflow job and a chat need protocol 9 and an older worker is given neither
  (`worker-channel.md` § Versions). A command has no folder and keeps its number.

## What is recorded

**The folder is live, not pinned.** The job's prompt says so in a sentence: later versions may
appear, the documents there were not approved for this job, cite a version and do not assume the
latest. What the job actually opened is recorded as `job.archive_read` events — ticket number,
artifact name and version — once per distinct version, written by the door on a content `GET`; a job
that opened nothing records nothing. The job page shows only the count, and the lists of events — the job's, the ticket's, the project's
— leave these out; `Forge.Events.archive_reads/1` reads them.

## Also the form of a reference

The paths in the folder are also how Markdown names another ticket's file: `archive/34/screenshots/queue.png`
in a presentation, a document or a chat message reaches that file on ticket 34 of the same project
(`ui.md` § Documents → References). The archive's version spelling is not accepted there:
`queue.v002.png` in the folder is `queue.png@2` in a reference.

## Not here

**A job on a Windows machine has no archive** (ticket 101): the worker's 9P server and the kernel mount are
Linux's, the folder is not made and the prompt says the project's past is not available on this machine
(`docs/design/worker-windows.md` § Every guarantee a Linux worker gives that this one does not).

Writing to the history. Transcripts, stderr and a chat's own history. Open proposals. Git diffs.
A search or query interface. Another project's history, for any user. An operator page to browse
it, a grammar key to turn it off, a retention rule. Credential and machine identity in `jobs.tsv`.

**A risk named, not closed.** `Archive.start/3` removes and recreates the folder as root, inside a
job directory that the slice has already handed to the job's user. That is exploitable only by a process of
that user which outlived a killed worker and plants a link where the folder goes; nothing looks for
such a process at the worker's start.

## Not verified here

The kernel mount has run since this was written: on 0.18.0 workers a job's `archive/` is such a
mount (`trans=unix`, kernel 6.18.50), files were read through it, and `ls -l`, `cp -a` and
`tar --xattrs` were run on it and showed the empty-list defect fixed under § The worker's side
(ticket 38; seen in a job's own mount, not by a check in this repository). What is not verified:

- That those tools are silent after that fix. It is checked by hand on a worker after the release,
  with `tar --xattrs -cf`, because plain `tar cf` never asks for the list and passes either way.
- The `nix/worker-health` item that mounts for a job, looks at the folder as the job's user, sees a
  write refused and a read of a file fail as `Connection timed out` (its platform is a port nothing
  listens on, so **no successful read through the kernel is checked**), and finds the mount gone
  afterwards. It needs KVM and **has not run** in the environment this was built in. Its `ls -ld`
  passes with or without the xattr defect, since that exits 0.
- The gate covers the 9P server and the door, not the kernel's client.

## `jobs.tsv` in usage (ticket 43)

The `cost_usd` column becomes `usage`, weighted tokens.
