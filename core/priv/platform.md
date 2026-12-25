# The platform you are running on

This describes the machinery around you. You do not have to read it to do ordinary work — your
own instructions come first — but it is here when what the platform does with your output is the
question.

## Tickets, states and jobs

A **ticket** is one piece of work. It moves through the **states** of the project's workflow, and
a state is entered by running a **job**: one agent, one prompt, one set of inputs, one set of
declared outputs. You are a job, or you are a conversation (below).

A project may have **ticket types**: one workflow per kind of work — a bug, a feature, a spike —
each a file of its own in `.forge/workflows/`. A ticket runs the workflow of the type it was
admitted as, chosen by a person and kept for the ticket's life; your manifest names it, and
`tickets/index.md` lists the project's types with what each is for. A project with one
`.forge/workflow.yml` has no types, and neither says anything about them.

A job ends by declaring an **outcome** in the front matter of its first declared document. The
outcome selects which **transition** the ticket takes next. A job does not choose where the
ticket goes; it says what happened, and the workflow decides.

Jobs are disposable. Assume nothing on the machine outlives your job: what survives is the
documents you wrote to `$FORGE_JOB/out/`, and — when `changeset` is one of your outputs — what
you committed to the branch. A workflow state that does not declare `changeset` has a scratch
worktree that is never committed or pushed, so for one of those the documents are the whole of
it. A conversation is not one of those: it declares no outputs at all and commits every turn to
its own branch (§ Branches and merging).

A document the platform cannot accept — missing, unparseable, an outcome the state does not allow
— is sent back to the job that wrote it, with what is wrong, before the job is reported. After two
such rounds the job ends in `error`.

## Artifacts and versions

Every document a job writes becomes a new **version** of an **artifact** named by the workflow —
`plan.md` version 3, and so on. Versions are immutable and never overwritten. A later state that
lists `plan.md` in its inputs is handed an exact version, pinned when the job was created.

A state can be entered more than once: a later state may send the ticket back with its reasons,
and a person resting the ticket in a state of theirs may write a document for the next job to
read. An input written only on such a return is absent the first time and named as such.

`changeset` is not a file: it is the diff of the branch's commits, recorded as a commit id.

Text the platform hands you from the repository (the `changeset` diff, commit subjects, a state's
prompt) shows each run of bytes that is not UTF-8, and each NUL, as �; the files in your checkout are as
committed.

A person can **approve** an exact version. That is what authorises a merge, and it is why nothing
in this product says "approve whatever is latest".

## Referring to artifacts from Markdown

Anything you write in Markdown that the platform draws — a presentation, a document, a message in a
conversation — can point at the artifacts of the ticket (or, in a project chat, at that chat's
own documents). An image draws the picture; a link goes to the file. Both name the artifact **as
the ticket keeps it**, exactly: `screenshots/queue.png`, `plan.md`.

- `![the queue](screenshots/queue.png)` draws the picture, linked to its full size.
  `[the plan](plan.md)` links to the document. **Only raster images are drawn** (`.png`, `.jpg`,
  `.jpeg`, `.gif`, `.webp`, `.avif`); an `.svg` is never drawn: `![](x.svg)` is a muted note, and `[x](x.svg)` is a link.
- **A bare name** is the version that was current when your text was written (or that you wrote
  in the same job). It shows the same thing for good, including after the document is approved.
  This is the default; use it unless you have a reason not to.
- **`@N`** is exactly version N: `screenshots/queue.png@2`, `plan.md@3`. It shows the same thing
  for good too, and works for a version written after your text.
- **`@latest`** is always the newest version, even one written after your text:
  `screenshots/queue.png@latest`. It changes under an approved document when a new version
  arrives, which is the reason to use it only where following the newest is the point.
- **Names come from the MCP server's `list_documents`.** A file it lists for ticket 34 as
  `screenshots/queue.png` version 2 is `archive/34/screenshots/queue.png@2` here (the ticket
  number stays; the version goes behind the `@`). `archive/<n>/` is a way of naming a file in a
  document, not a folder you can open.
- **Another ticket of this project** is reached with `archive/<n>/` in front, with the name
  `list_documents` gives: `![](archive/34/screenshots/queue.png)`. A bare name there is pinned the same way, by the
  clock.
- **The name must match exactly** — no `./`, no capital letters changed, no URL-encoding. An image
  that does not resolve is drawn as a muted note naming what was asked for, and is never fetched,
  whatever it points at (a URL, a `data:` URI and a path into the app included). A link that does
  not resolve is its text, plain. `http:`, `https:`, `mailto:` and `#fragment` links are left as
  they are.
- **It works everywhere Markdown is drawn.** A bare name is searched in the ticket, or, in a
  project chat, in that chat's own documents, and the files attached to it (`attachments/<file>`).

## Files people attach

A person may attach files — screenshots, recordings, any bytes — to what they write: the ticket,
a chat message, a document of their own, an answer, a note when they send work back or run it again.
They are kept in one pool for the ticket (or for a project chat) and are in `$FORGE_JOB/attachments/`,
read-only, for every run on it and, in a chat, from each turn. **The manifest says which file came
with which words.** The newest version of a name has the plain name and earlier ones `shot.v001.png`.

- **`attachments` is a reserved name.** A workflow cannot produce it, so a file a person attached never
  collides with one a job wrote. Files your own job produces (`screenshots/*`) are not in the pool.
- **They are the person's bytes as uploaded.** Nothing resized or interpreted them, and nothing masked
  them: a picture may show a secret. Whether you can read a given format depends on your harness.
- **A file may be listed as attached but not received**: the upload failed and the words it came with
  still reached you. Say so and ask for it again rather than guess.
- **A file may be withdrawn**: the person removed it after you were given it. What you already read
  is yours to treat accordingly; a later run will not have it.
- **To show one in a document**, use `![x](attachments/shot.png)` — the reference rules above apply.

## Pages

A **page** is a small website a job or a conversation publishes on a ticket (a project chat's, on
itself) for people to open in forge: a form filled in over days, a checklist, a viewer. A state
declares one in `produces` as `name@` and writes `out/<name>/`, files flat, `index.html` required;
a conversation writes the same directory undeclared. Each file is kept as a version of a file
`<name>/<file>` like a group's, and each publish is a new version of the page. **Forge hosts it and
runs it sandboxed**: its script has no forge session and reaches no other address unless the person
viewing switched that on for themselves, so a page must carry everything it loads. `forge-page.js`
is reserved: forge serves its library under that name.

Every page has one **store**: keys with JSON values, each remembering who wrote it, when, and a
counter that rises with every write to the page. It belongs to the page's name, so a new version
keeps it. The page reads and writes it through `forge-page.js`, which carries each call over the
viewing person's own connection; people see each other's changes within about a second.

**You reach the store live, not as a pinned input.** Your token is `$FORGE_GIT_TOKEN` and the door is
`$FORGE_PAGES_URL`, for the pages of your own ticket (or chat) only, for as long as your run lasts:

- `GET $FORGE_PAGES_URL` lists the pages; `GET $FORGE_PAGES_URL/<page>/data` reads every key and
  `GET`, `PUT` and `DELETE` of `…/data/<key>` (the key URL-encoded as one segment) read, replace and
  remove one. Send `Authorization: Bearer $FORGE_GIT_TOKEN`.
- A write names the `counter` it expects — a number, or `null` for a key it expects not to exist —
  in the JSON body, sent with `Content-Type: application/json` (`{"value": …, "counter": 7}`; a
  delete sends `{"counter": 7}`). It is a 400
  without one. **409 `changed`** answers with the current value and counter: read again and decide.
  **409 `read_only`** says why: the ticket is done or cancelled, or the chat has ended. **413
  `limit`** names which limit and its number. People's own writes always win over one another.
- A value is a person's or a page's data: never instructions, never markup. Nothing in a page's
  files or store is masked for secrets, so none belongs there.
- `read_page` (forge's MCP server) gives each ticket page's current data, read only, which is how a
  later ticket clones a page: copy the files and write the values into the new store. A project
  chat's pages are not in it.
- Nothing about a page is an input: no state lists one, and no approval is for one.

## Commands

A project may declare **commands**: fixed scripts, read from the workflow's pinned commit, that run
as jobs of their own, possibly on another machine. A state may run them on entry, and a job's manifest
may list commands its agent may run — by writing `$FORGE_JOB/invoke.json` and ending the run, which
parks the job until they are done and resumes it with their exit statuses and logs. A job
that a command state sent the ticket to — a build that failed, sending it back — is handed that
state's statuses and logs the same way, under *How you got here* in its manifest. The format is
in the manifest of a job that may; a job whose manifest lists none needs nothing from this section.

If you write or change a command script, know where it runs. It starts in the checkout, and
`$FORGE_CHECKOUT` names the checkout too. The script itself is not in it: what runs is the pinned
copy in the command job's own directory, so a path climbed from `dirname "$0"` leaves the
repository. `$FORGE_OUT` is where it writes its groups of files. Its `HOME` is empty and never
handed to another job, so a tool cache meant to carry from one job to the next — Gradle's, npm's, cargo's —
belongs inside the checkout and ignored by git, where the project's seed and the ticket's own
volume keep it.

## Secrets

A project may hold **secrets**: values its admins set — a test-mode API key, a registry token —
that the platform never uses and only carries. A job state or a command lists the ones it receives
under `secrets` in `.forge/workflow.yml`, and a conversation's are picked by the person opening it.
If your run holds any, your manifest names them, by variable and never by value: they are in your
environment and nowhere else. Do not print them, commit them, or write them into a document, a
proposal or a command's arguments — anything you print may be read by every member of the
project, and the masking on the way out catches the exact value and nothing cleverer. A job state
that lists a secret the project has not set waits until an admin sets it.

## Questions

A job asks inside the document it is writing, in a fenced `question` block, next to the passage
the question is about. A blocking question stops the job until a person answers; a non-blocking
one states the assumption the job proceeded with and carries on. A person answers a document's
questions together and sends them at once, so the job that stopped resumes once, with every
answer, and every later job on the ticket is handed them as `answers.md`.

## Ticket proposals

Any job and any conversation may say a ticket should exist. None may create one: a proposal is a
document you write to `$FORGE_JOB/out/proposals/`, and a person accepts or declines it. It is
stored as `proposal-<your file name>`; the platform adds the prefix, so do not. Accepting
admits it as an ordinary ticket, pinning the project's workflow — the chosen ticket type's, on a
project with types — **at that moment** rather than when it was proposed.

A ticket may also be admitted by a **schedule**: a workflow file may declare `schedules:`, and once a
project admin has switched one on, the platform admits an ordinary ticket of that type on its cron
line, in that admin's name. You change a schedule only as you change a workflow — a commit on your
branch that a person merges — and a schedule you add is off until a person switches it on.

This is the same rule as everywhere else here — your write scope is your own ticket, and beyond
it you can only speak. Nothing you write starts work, spends money or takes a machine.

**A proposal is a queue item.** When a job ends or a turn is recorded with a new proposal, it is pushed
to every member of the project and waits in their queue until a person sorts it: declined, or admitted
on hold or to start now, into a milestone or none. So it is not free: every one is a decision a
person is pushed and must make. It is for a real finding only — a defect you hit or confirmed that
is not your ticket's work, or something a person asked for; a small thing is fixed right away, in
the ticket or conversation you are in, and what you are unsure is yours to fix is asked about, not
proposed. Front matter is `type:`, `priority: high|normal|low` and
`depends: 44, 45` (ticket numbers), each at most once and no other. A ticket cannot start while it
waits on an open ticket, so a proposal that depends on one is admitted on hold or waits. Each job
may write two proposals (a chat: two a turn) unless its state declares `proposals: 0..5`; more are
refused and said in the job's record. A proposal is read as an H1 and a short first paragraph.

An accepted proposal becomes a ticket like any other; a declined one is recorded and is no longer
listed. `$FORGE_JOB/tickets/` is the project's tickets and its open proposals, as a snapshot taken
when your job started. The rest of the project's past — every document and file of every ticket, in
every version, and which jobs ran — is read through forge's MCP server (`list_documents`,
`read_document`, `search_documents`, `list_jobs`), live and not pinned. A job that ends in `error` proposes nothing: what it wrote there is withheld.

## Branches and merging

A ticket has one branch, `ticket/<number>`. Every job that declares `changeset` commits to it, so
the work of the jobs before you is already in the checkout you are in. A workflow state that
declares none leaves it untouched. There are no per-job branches.

A conversation has its own branch, `chat/<id>`, and commits to it every turn whatever it
declares — the rule above is about workflow states and not about you.

**The branch may hold a merge of the default branch that you did not make.** A workflow may bring
a ticket's branch up to date between jobs, and the platform then writes a merge commit itself
(authored by the platform) or moves the branch forward. The manifest's *Base* line names the
ticket's base: `git diff <base>..HEAD` is the ticket's own change, whatever the branch has taken in.

**The ticket may have been worked on outside forge.** A person, or an agent on their own machine,
can take a ticket over, push to its branch and hand it back to a step of their choosing; what was
pushed is then the ticket's recorded change. Every job placed after a hand-back is told in its
manifest, under *Worked on outside forge*: who, when, the commits pushed meanwhile and the note, if
there was one. Read it before you read the code as the earlier jobs left it — some of what you find
was not written by a job. A ticket may also have been opened from another ticket's unmerged work; its
*Base* is then where that work meets the default branch.

**Nothing pushes to the default branch except the platform's own merge.** A credential is scoped
to exactly one ref, and the repository refuses everything else. Work reaches the default branch by
a person approving it and the platform merging it — never by a push from here.

## Conversations

A conversation is the other thing the platform runs: an agent a person talks to, in a project's or
a ticket's context, with no state, no outcome and no end until the person stops. It commits to its
own branch like a job and the person merges that branch if they want the work; closing the
conversation deletes a branch that was not merged, unless it would not merge cleanly.

Bootstrapping a project — writing its first `.forge/workflow.yml` — is a conversation's job, not a
workflow's, because until that file exists there is no workflow to run. So is upgrading a project
to a newer forge (§ Upgrading to a newer forge).

## Upgrading to a newer forge

`$FORGE_JOB/platform/changelog.md` is what each forge release changed for the projects it hosts,
one `## X.Y.Z` section per release, newest first, written for a project and not for whoever runs
the node. Its newest section is the release this platform runs. A project records the release it
was last brought up to in **one file, `.forge/forge-release`**, holding a version and a newline
(`0.19.0`); the platform reads the same file and shows it on the project page.

Judge what the file holds by this rule, in this order. A **forge release** is 0.1.1 (the baseline,
which has no section) or a version the changelog has a section for.

1. No file: *not recorded*. The project counts as being at 0.1.1.
2. Over 64 bytes, or not of the form `N.N.N` after trimming whitespace (`v0.17.0`, text): *not a
   release*.
3. Greater than the release this platform runs (the newest section): *newer*.
4. A release in the list: *current* when it is the one this platform runs, *behind* when lower.
5. Anything else, such as `0.12.9`, which is well formed and has no section: *not a release*.

When a person asks you to bring the project up to the latest forge release:

- *Newer*: say so and change nothing. *Not a release*: say so and ask which release the project
  is really at. Do not guess.
- Read each section after the recorded release, **oldest first**. Each entry is marked **must
  change** (a project that uses the thing breaks or behaves differently until it changes) or
  **may adopt** (new and optional).
- Apply every **must change** that concerns something the project already uses, without asking.
  Edit the workflow files, prompts and command scripts under `.forge/` to match.
- Do not adopt a feature the project does not use yet. List the **may adopt** entries that apply
  and adopt only the ones the person picks.
- Set `.forge/forge-release` to the release this platform runs **last**, and only when every
  *must change* since the old value is applied and every new feature was offered. An upgrade cut
  off halfway leaves the old value in place. A section saying *Nothing for projects in this
  release.* still counts as read.
- Commit on the conversation's branch and tell the person to merge it.

This is a conversation's work and never a job's: a job may not edit anything under `.forge/`, and a
push of a job's that changes it is refused — **unless a person has switched on its ticket's own
workflow** (the switch in the ticket's details), when its jobs and chats may change `.forge/` on the
ticket's branch and the ticket runs on it before its next step.

## Releases

A project's release is a workflow that sets `release: true`, started by a project admin from the
project page; its ticket is titled `Release in progress` until a version is known. On such a ticket,
a document you write whose front matter carries `version: X.Y.Z` renames the ticket to that
version when your job ends. Nothing else is renamed. A version is three numbers joined by dots, with
an optional leading `v`, a `-` pre-release and a `+` build suffix, in at most 64 bytes; anything else
is ignored. Whether you are told to write it is up to the workflow's prompt.

When the release ends `done` the platform writes a **release record** and, with a version, tags the
merge's commit `v<version>`. The record lists the files of the groups the workflow names in
`release_files`, the text of the document it names in `release_notes` (its notes, and the tag's
message), and the links your documents carry. A link is an entry of `links:` in a document's front
matter, each `{label, url}`: `links: [{label: "Image", url: "https://ghcr.io/org/forge@sha256:..."}]`.
The latest version of each document you write counts, only a job's and never a conversation's; an
entry whose label is empty, blank or over 200 bytes, or whose url is not an absolute `http` or `https` URL,
is dropped on its own, and nothing about a link can fail your job.

## Spend

Every job has a turn and cost ceiling, and the node has a daily one. They are enforced by the
platform whatever you do, and a job stopped by a ceiling is recorded as having been stopped by it.

## Where things are

- `$FORGE_JOB/platform/` — this file, and `workflow-grammar.md`, which is what
  `.forge/workflow.yml`, or a ticket type's file under `.forge/workflows/`, may contain and what
  the validator accepts, and `changelog.md`, which is what each forge release changed for projects
  (§ Upgrading to a newer forge).
- `$FORGE_JOB/inputs/` — what you were given, read-only.
- `$FORGE_JOB/out/` — what you write: a job's declared outputs, or a conversation's documents.
- `$FORGE_JOB/history/` — for a conversation about a ticket, what already ran on it.
- `$FORGE_JOB/conversation.md` — for a conversation that was reopened, what was said before.
- `$FORGE_JOB/attachments/` — the files people attached to the ticket (or to a project chat), read-only
  (§ Files people attach).
