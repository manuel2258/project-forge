# The project's archive (retired)

> **Retired by ticket 109.** There is no `$FORGE_JOB/archive/`. The worker serves no 9P and mounts
> nothing for it, its server, its mount and `FORGE_ARCHIVE` are gone, and so is the platform's
> `/archive` door, which only the worker used. A job, and a conversation, reads its project's past
> through **forge's MCP server** (`api-and-ui.md` § MCP) with a credential of its own, and asks for
> more by `request_access` (`tokens.md` § A job's access). This note is kept for what outlives the
> folder: the reference form, the ledger's columns and rules, and the record of what a job read.

Ticket 24 gave a job, and a conversation, the whole of its project's past: every document every
ticket ever produced in every version, the files they uploaded, and a ledger of every job that ran,
as a read-only folder the worker mounted and filled on open. The person who owns the project
answered the two questions that shaped it, and both answers stand: **fetch on demand**, because
fetching everything at every start is not practical; and **documents *and* files, every version,
with a ledger of the jobs that ran**, so that a job can analyse the project and not only quote from
it. Ticket 109 kept those and replaced the means: a folder needed a kernel mount, a 9P server, a
retry loop for a busy platform and a door of its own on the platform, for something forge's own MCP
endpoint (ticket 79) already served, and a folder could not be asked to give more than it gave.

## What the folder became

| the folder | now |
|---|---|
| `archive/index.md` | `list_tickets`, and `list_documents` for one ticket |
| `archive/<n>/<name>`, `.vNNN` | `list_documents` and `read_document` (a name and a version) |
| `archive/<n>/attachments/<file>` | the same: the people's files are blobs of the ticket (`attachments.md`); **a withdrawn version is never served** |
| `archive/<n>/<page>@data.json` | `read_page` |
| `archive/jobs.tsv`, `archive/<n>/jobs.tsv` | `list_jobs`, for the project and for one ticket |
| `grep -r` | `search_documents` |

Nothing the folder offered is lost, and what a job reads **by default is wider** than the folder was
(`tokens.md` § A job's access): a job's credential reads its own project on every area that offers
*read*, so proposals, timelines, the review and build copies are readable through Tickets, Documents
and Build copies *read*, which the folder never listed. It is **live, not
pinned**, as the folder was: later versions may appear, the documents read were not approved for
this job, and a job cites a version and does not assume the latest. The prompts say so
(`job-prompt.md`).

**A stored file comes back by kind** (`api-and-ui.md` § MCP): an image as an image, text as text,
and anything else as an address the job downloads with its own credential. Not a mounted
file a tool opens by path.

## Also the form of a reference

`archive/34/screenshots/queue.png` in a presentation, a document or a chat message still reaches
that file on ticket 34 of the same project (`ui.md` § Documents → References). **It is a way of
naming a file, not a folder**: nothing is mounted for it, and a version is spelt `queue.png@2`
(the folder's `queue.v002.png` was never accepted there). The platform resolves it and the
worker has no part in it.

## The ledger

`list_jobs` (Tickets *read*) returns the rows `jobs.tsv` held, as objects, with `columns` naming
them in the order the file had: `ticket state attempt kind outcome status started_at finished_at
turns usage model effort memory_max cores runs extensions extension_tokens restarted
extension_seconds` (`usage` is weighted tokens, `capacity.md` § Usage in weighted tokens). `runs`
counts `job_runs`. The last four are appended after the others, so a reader by position keeps
working: `extensions` counts the job's extension records, `extension_tokens` is what they gave in
total (0 when none), `restarted` is `true` for an attempt a person's *Run again* started and `false`
for every other job, and `extension_seconds` is the time they gave in total, a whole number of
seconds (0 when none) — after `restarted` rather than beside `extension_tokens`, so that a column
inserted there would not move `restarted` for a reader by position. Counts and amounts only: not
who, and not the note. Ticket 119 appends six more after `extension_seconds`, in this order: `start`
(`fresh`, `resume` or `compact`: how the attempt began), `start_by` (who chose it: `first`,
`transition`, `state`, `defaults`, `auto`, `person` or `engine`), `start_reason`, `start_size` (the
context it read, in tokens), `compacted_before` and `compacted_after` (the context a compaction took
the session from and to); null for a job that records none. Where the platform recorded nothing (an old row, a job that never started)
the value is null where the file said `n/a`. **No credential, no machine, no owner**: it says what
ran and not who paid (the person's answer on ticket 24), and no tool adds them. An artifact called
`jobs.tsv` is an artifact like any other now: the ledger is a tool's answer and cannot be shadowed
by a file.

## What is recorded

What a job read is still recorded as `job.archive_read` events — ticket number, artifact name and
version — **once per distinct version**, written when a job's credential reads a document or a file
through `read_document` or through the download address it is given (`GET …/artifacts/:name/:version/raw`);
a job that read nothing records nothing, and a read by a person's or a project's token records nothing. The
job page shows only the count, and the lists of events — the job's, the ticket's, the project's —
leave these out; `Forge.Events.archive_reads/1` reads them. The event keeps its name: it is the
record ticket 24 made, and events are kept for good (`storage.md` § Retention and archiving).

## Not here

**A Windows machine (ticket 101) never had the folder**: its worker has no 9P server and no kernel
mount, and until this ticket its prompt said the project's past was not available there. The MCP
server is reached over HTTP and needs neither, so a Windows job is configured with it as a Linux one
is (`worker-windows.md`), which no real Windows PC has yet shown.

Writing to the history. Transcripts, stderr and a chat's own history (`history/` in a conversation,
`conversations.md`). Open proposals. Git diffs. Another project's history, **unless a person grants a
job the reach** (`tokens.md` § A job's access). An operator page to browse the history, a grammar key
to turn reading off, a retention rule. Credential and machine identity in the ledger.
