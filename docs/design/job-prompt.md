# Job prompt and the agent's interface

Scope: how a job's agent learns what to do, where inputs and outputs live, and how it asks
questions. The interface is files, not tools, so any harness with a filesystem can run a job.

## Three layers, one composed prompt

1. **Platform preamble.** Owned by forge, versioned in `core/`, identical for every job on
   every project. States the contract below. Its hash is part of the job spec.
2. **Project state prompt.** The file named by `prompt` in the workflow, e.g.
   `.forge/agents/refine.md`. Says what this kind of document is and how the project wants it
   written. Read at the pinned commit, with each run of bytes that is not UTF-8, and each NUL, replaced by
   U+FFFD (a prompt is a file in the repository and need not be text).
3. **Job manifest.** Rendered from the spec as assigned — the immutable one, with `answers.md`
   appended once there are answers and the cost budget perhaps lowered (`capacity.md` § Spend
   caps) and, for a run an extension reopened, with that extension's figures as the base the budget
   lines are lowered from: ticket title and number, how the job came to be in this state (§ How the job
   arrived), each input with its path and version, each optional input not yet written, each
   `produces` entry with its target path, the allowed outcomes, the budgets.

## How the job arrived

A job whose state can be entered more than once has to be told which time this is and why. A
second `implementing` job is there because something sent it back, and until this section it
learnt that only by noticing its inputs had changed.

The spec carries `entered`: the state the ticket came from, the outcome that selected the
transition, whether the engine or a person took it, and the person's comment when they gave one —
the note a tester leaves when sending a build back is exactly what the next job needs. The first
job of a ticket has none, and the manifest says it is the ticket's first state. Like the rest of
the spec it is written once, when the job is created, from the transition that created it.

**A restart's note is the arrival comment.** *Run again* takes an optional note, and it is joined
into the new attempt's `entered.comment` the way a rejection's is — after the transition's own
comment and the rejection note — so the manifest's *They wrote:* quotes it and no workflow declares
anything for it. A rejection's note replaces the older ones; a restart's does not, because a run
that failed has not acted on what it was told, so a second restart's arrival carries the first's note
and then its own. A first state run again has no arrival to add to, and is told it came from that
state, by a person, with the note.

**A rejection's note reaches the next job the same way.** Rejecting an approval needs a note
(`ui.md` § The way forward), and the note is the reason the work came back: a ticket rejected at
review and run again, or moved on by hand, is exactly the case `entered` exists for. So the newest
`approval.rejected` on the ticket since its newest workflow job was created is joined into the
next job's `entered.comment`, after a comment the transition carries of its own, wherever that
job's `entered` is built — a transition's follow-up job, and running a state again. No spec key
changes, so neither the worker nor the manifest does: the manifest already says *They wrote:* and
quotes it. A first state run again has no arrival to add to, so its job is told it came from that
state, by a person, with the note (`Forge.Engine.rejection_note/1`).

**A job a jump starts is told so.** `entered` then carries `jump: true` and has no outcome, and the
manifest says the ticket was *moved here from `X` by a jump — no transition of the workflow leads
here*, by a person or by the engine (the merge queue's merge of a queued jump), with the comment
as before. The worker has to act on that field to render it correctly, so such a job needs
protocol 12 (`worker-channel.md` § Protocol 12); a job in a ticket chat is not gated, an older
worker dropping what it does not know.

*A job the note is for* is one the workflow made with an arrival to hand it in: an agent state's
job, or a chat **step**'s conversation. A command state's commands are made with none — a command
has no manifest to say it in — so they do not use it up: the note goes on to the agent job the
ticket comes to after them, by whichever edge (`Forge.Engine.rejection_note/1`). A conversation a
person opens about the ticket by hand is not one either — it is never handed the note, so it does
not use it up; opening one to ask why the work was rejected is the obvious thing to do after a
rejection.

**A job is told the latest rejection's note and no other**, after the comment of the transition
that brought the ticket into the state. Running a state again starts from what its last attempt
was told, and that may hold an older note — the one before that attempt, or one copied on through
attempts that failed. So when a rejection has been made since the last attempt, the arrival's
comment is rebuilt rather than edited: the transition's own comment, read from its
`transition.taken` event, which records it without any note, and then the newest note. After
rejecting with *N1*, running again — even through an attempt that failed and was run again — and
rejecting the new work with *N2*, the next job reads the transition's comment and *N2*, not *N1*,
which an earlier attempt has already acted on. When no rejection has been made since, an attempt
run again is told exactly what the last one was, note included: a job that failed before it did
anything about the note has not acted on it.

**Out of a command state, `entered` names the batch, and the job is handed what it said.** A
command state's outcome is a name — `build_failed` — and the reason is in the logs. The job it
sends the ticket to is the one that has to fix the build, and it was the one job that could not
read why it failed: a log was a blob no state could name as an input, and *Commands you ran*
(§ Commands) is only for a job's own invocations. A state may name one now
(`workflow-grammar-v1.md` § Inputs), but the job that has to act should not depend on its
workflow's author having thought to. One ticket spent two implementing jobs guessing
at a failure whose log said `not a git repository`.

So `entered` carries `batch`: the command state's latest batch, when that batch was decided —
not one that was cancelled or is still running, since that would describe a visit the ticket did
not leave by. It is set whoever takes the edge, so a person moving a stuck ticket on hands the log
over as the engine would. At run time the spec gains `entered_commands`, one entry per command
in `invoke` order in the shape of a resume's results, and the logs are fetched to
`$FORGE_JOB/commands/entered-<n>-<command>.log`, on every run of the job and not only its first.
The manifest lists them under *How you got here*, and says to read a failed one first.

**A second visit to a state that reads the changeset is told which commit the first one read**
— `previous_changeset`, filled at run time from the previous attempt's own stored spec — and the
manifest puts it beside the changeset input with the `git diff` to run, or says nothing changed.
"What changed since the version the last review looked at" is the question a review after rework
opens with. A state that does not read the changeset is not told, and the first attempt of any
state has nothing to be told about — which leaves out the other half of the ask: on one ticket,
five implementing jobs each re-derived what the ones before them had done from the code and the
prose of `implementation.md`, and an implementing state rarely reads the changeset.

**An optional input not yet written is named, not silently absent** (`workflow-grammar-v1.md`
§ Inputs). `implementing` on its first entry is told that `review.md` does not exist yet; on its
second, it is an input with a version like any other. An agent that could not tell those apart
would have to guess whether a missing file was a failure.

The repository's own `CLAUDE.md` is read by Claude Code as usual; project conventions need no
special handling.

## Worked on outside forge

A ticket that was **taken over** and handed back (`outside-work.md`) was worked on where no job's
transcript can tell the next job. Every agent job and ticket conversation placed after a hand-back
is told, in the manifest, in **## Worked on outside forge** after *How you got here* (in a
conversation, just before *Context*): for each take-over, oldest first, who took it over and when, who
handed it back and when, the step it was in and the step it was handed back to, the commits pushed
meanwhile (at most 20 and a count of the rest) and, when the hander wrote one, the note — in a
fence under *They wrote:*, as a comment is, so it is data. It comes from the spec's `outside`,
filled at **assignment** (`Forge.Jobs.assignment_for/4`, through its private `runtime_spec/4`), not at creation: what a job is told is what
is true when it is placed. A ticket nobody took
over has no section, and a worker from before `outside` existed ignores the field.

## The ticket's base

Every agent job on a ticket, and a conversation about one, is told the ticket's base commit in its
manifest — a line *Base: `<sha>` — `git diff <sha>..HEAD` is this ticket's change* — taken from the
spec's `base`. It is a commit already in the checkout, since the branch is cut from it or moved
past it, so `git diff <base>..HEAD` is the ticket's own change whether or not the branch has taken
the default branch in, which an update step does between jobs (`workflow-grammar-v1.md` § Bringing
the branch up to date). It is what a reviewer diffs against where `origin/<default>` is not a
revision its checkout can name. **A ticket opened as outside work from a commit** that is not in the default branch's history
(`outside-work.md` § Outside work) has its base where its work meets the default branch, not the
commit it starts from, so `git diff <base>..HEAD` includes the unmerged work it was built on.
**The same `base` is what the changeset input's diff is taken against** (§ Job directory); the
input carries it, `nil` for any other input. `base` is an addition to the spec whose absence means *say nothing*,
so a worker from before it needs no protocol bump and the line is simply missing from its manifest.

## Integrating the default branch

A job whose state is some merging state's `on_conflict` target is there because its ticket's
changeset no longer merges (`workflow-grammar-v1.md` § Merging), and it cannot do anything about
that from a checkout of its own branch alone: the clone is `--single-branch`, and the credential
reaches no git the agent runs itself. So it is given the default branch and told what happened.

**The checkout fetches the default branch** into `origin/<default>` on every run, read-only
(`git-hosting.md` § The job's own git). The assignment says which branch: `default_branch` in its
`git` — present for such a job and for a conversation, which merges the default branch on its own
initiative (`conversations.md` § Commits), and for no other job.

**The manifest has a section of its own, *Integrating `<default>`***, after *How you got here*,
filled at run time from the spec's `integration` (the stored spec carries only the branch's name,
so a job that waits or parks reads the state of things when it resumes, not when it was made):

- the default branch's head when the run was assigned, and that the checkout has it as
  `origin/<default>` — which may be a little newer, and is the one to merge;
- the paths the conflict was in and the commit that conflicted, from the ticket's latest
  `ticket.merge_conflicted` — the merge's conflict records one on its way into an integrating state
  (`workflow-grammar-v1.md` § Merging), and a run of the state again reads
  the one that sent it. **When the conflict was an update step's** (`workflow-grammar-v1.md`
  § Bringing the branch up to date) it is recorded as a `ticket.branch_updated` with result
  `conflicted` and no `ticket.merge_conflicted`; the job reads whichever of the two is later, and
  its `integration` says `cause: "update"`, so the manifest says that bringing the branch up to
  date conflicted, naming the default branch's head, instead of saying the
  changeset no longer merges. **Except a jump**: a job whose `entered` is a jump reads neither —
  the paths are empty and there is no commit — and its manifest opens
  *No conflict sent this ticket here: it was moved here by a jump*, rather than "no longer merges",
  then goes on to say the default branch is fetched and what it holds, and to merge it and say what
  it found (`workflow-grammar-v1.md` § Jumping);
- the merges that landed on the default branch since the ticket's base, first-parent, newest
  first, each as its commit and subject line — at most twenty, with how many more there were —
  because which ticket wrote the other side of a conflict is what says how to resolve it;
- the instruction: **merge `origin/<default>` into the branch — `git merge origin/<default>` —
  resolve every conflict, and commit the merge. Do not rebase, and do not reset the branch.**
  The commit the ticket's merge was last attempted for has to stay an ancestor of what merges, and
  a merge is the only resolution that keeps it one (`git-hosting.md` § Non-fast-forward on a
  ticket branch). The worker's squash keeps the default branch as the commit's second parent, so
  the merge survives being squashed into the run's one commit.

It is the manifest's and not the preamble's because it is about this job: the preamble is one
document for every job, and its hash is part of every spec.

**It needs protocol 5** (`worker-channel.md` § Versions): a worker before it neither fetches the
default branch nor keeps the merge through its squash, so an integration it ran would push a
resolution whose next check finds the same conflict, and round the loop again.

## Job directory

Outside the worktree, so nothing in it can be committed by accident:

```
$FORGE_JOB/spec.json                     # the spec this run was assigned, for reference
$FORGE_JOB/prompt.md                     # the composed prompt, as the harness was given it
$FORGE_JOB/inputs/ticket                 # reserved input: the ticket body, no extension
$FORGE_JOB/inputs/refinement.md          # pinned version, read-only
$FORGE_JOB/inputs/answers.md             # present after any question was answered
$FORGE_JOB/out/plan.md                   # written by the agent
$FORGE_JOB/out/proposals/<name>.md       # ticket proposals, optional (ticket-proposals.md)
$FORGE_JOB/out/<group>/<file>            # a declared group's files, any number, any bytes
$FORGE_JOB/out/<page>/<file>             # a declared page's files, flat, index.html required (pages.md)
$FORGE_JOB/invoke.json                   # commands to run, written by an agent that may invoke
$FORGE_JOB/commands/<n>-<command>.log    # a resumed run's command logs, read-only
$FORGE_JOB/commands/entered-<n>-<command>.log  # the logs of the batch that sent it here
$FORGE_JOB/tickets/index.md              # the project's tickets and open proposals, read-only
$FORGE_JOB/tickets/<number>.md           # one ticket's body
$FORGE_JOB/attachments/                  # the files people attached to the ticket or chat, read-only (attachments.md)
$FORGE_JOB/conversation.md               # a reopened conversation's past, read-only
$FORGE_JOB/platform/platform.md          # how the platform works, read-only
$FORGE_JOB/platform/workflow-grammar.md  # workflow-grammar-v1.md as compiled in, read-only
$FORGE_JOB/platform/changelog.md          # what each forge release changed for projects (changelog.md), from the assignment, read-only
$FORGE_JOB/home                          # HOME for the harness process
```

The harness's raw stdout and its stderr are kept beside the job directory, not in it: one
`transcript-<n>.jsonl` per run and `stderr.log` in `<job_id>.worker/`, which the job cannot reach,
because the worker reads them back as a more privileged user (`ForgeWorker.Job.Dir.worker_dir/1`).
A file the job could replace would be one it could point at anything root can read. The stderr
file is opened by the worker's shell before the harness starts, which inherits it already open.

`ForgeWorker.Job.Dir` owns the layout. `tickets/` is `ticket-proposals.md` § Reading the backlog;
a conversation's directory also holds `history/` (`conversations.md` § Context) and, once it has
been reopened, `conversation.md` — what was said before this process started, from the spec's
`replay` (`conversations.md` § Lifetime). `Dir.prepare/3` removes it when the spec carries none.

**There is no `archive/` folder** (ticket 109; `archive.md` is retired). The project's past is read
through forge's MCP server, which every agent job and chat is configured with, and the prompt says
so in a line and says in one sentence that it is live and not pinned, so a document read there is
cited by version and is not an input anyone approved for this job (§ Asking for access and
`core/priv/preamble.md`).

**On a Windows machine there is no memory ceiling, and the prompt says so.** The preambles' blocks
that describe what a Linux machine gives a job — the tools and devshell paragraph, the
memory-ceiling paragraph — are each written twice, in `<!-- linux -->…<!-- /linux -->` and
`<!-- windows -->…<!-- /windows -->` markers (`core/priv/preamble.md` and `chat-preamble.md`), and
`ForgeCore.Prompt.compose/3` and `continuation/4` take `os:` (default `:linux`) and keep one, with
the markers stripped. A Windows job is told that the shell is Git for Windows' bash with paths
written `C:/…` and the machine's own programs on `PATH`, and that there is no memory ceiling and so
no `$FORGE_MEMORY_MAX`. **The preamble's hash is the file's**, markers included, so it does not move
with the host. Ticket 101 wrote the archive bullet twice as well, the Windows half saying the
project's past was not available there; ticket 109's MCP server is reached over HTTP on either
system, so that bullet is one again and a Windows job is told of the server as a Linux one is.

`attachments/` is `attachments.md`: the people's files of the ticket (or of the project chat), a
read-only bind mount of a directory the worker keeps, made when the run starts and gone with the job.
The newest live version of a name has the plain name and earlier ones `stem.v001.ext`. It is brought
up to the pool at the start of every run, and a chat's at the start of every turn.

On a resume the spec, the prompt, `inputs/`, `platform/`, `tickets/` and `conversation.md` are
rewritten; `out/`,
`home` and earlier transcripts are kept. A run with no session to resume is a cold start and
clears `out/` as well (`Dir.prepare/3`). Artifact and state names are single path segments,
checked by the validator, so nothing in the workflow can name a path outside these directories.

A conversation declares nothing: every file it leaves in `out/` besides `proposals/` is a
document, recorded after each turn (`conversations.md` § Commits, `Dir.documents/1`). Every
start of one begins with `out/` empty, a reopen that resumes its session included, since what it
left there was recorded; what it wrote before is in `inputs/` instead — the ticket's latest documents for a ticket
chat, and a project chat's own (`conversations.md` § Context).

The path is passed as an environment variable and repeated in the manifest. `changeset` has
no file under `out/`: it is the branch. As an input it is `inputs/changeset`, the diff of the
ticket's branch against its base. **The platform does not store it** (ticket 114): the job's stored
spec keeps the input's name, its `version` (the head commit the job was created at) and its `base`
(the ticket's base commit as the job was created), and the diff of those two commits is computed
when the job is handed to a machine (`Forge.Jobs.assignment_for/4`) and sent in the assignment, as it
always was — so what the job reads is the diff of the same two commits, one that a later push cannot
change. **Each run of its bytes that is not UTF-8, and each NUL, is one U+FFFD**
(`ForgeCore.Document.printable/1`; ticket 112): the assignment is JSON, which refuses both, and the
diff used to raise in the spec's JSON at creation and roll back the move into the state. A Latin-1
source file's lines read with a � in them, and the checkout has the file as committed. A diff git
refuses is an error the assignment answers as its other refusals, and the job goes back to the queue.
An input a row from before kept its content for is handed as stored. A commit's subject, wherever the
platform tells a job of commits, is made printable the same way (in `Forge.Git.log/4`, which also does
it for the author).

## The contract, as the preamble states it

- Read the inputs. Do the work described by the state prompt. Commit code to the current
  branch with ordinary commits; history is squashed later — **when `changeset` is one of the
  state's outputs**. A state that declares none has a scratch worktree that is never committed
  or pushed (`git-hosting.md` § Non-fast-forward on a ticket branch), so the preamble sends the
  agent to the manifest's *Outputs to write* and says anything that must survive belongs in a
  document. The preamble is one text for every job, so it cannot know which kind this is; the
  manifest, which is composed per job, already lists `changeset` when the state declares it.
- Write each declared output to the path the manifest gives. Nothing else goes in `out/` but
  `proposals/`, which `Dir.collect/2` subtracts before it counts what is undeclared.
- The document the manifest marks as carrying the outcome begins with YAML front matter holding
  `outcome`: one of the values the manifest lists, or `did_not_converge`.
- An output that cannot be accepted — missing, undeclared, unparseable, or declaring an outcome
  the state does not allow — is not the end: the job is told what is wrong and resumed to fix it
  (`claude-code-events.md` § Correcting the outputs). The preamble says so in one sentence, so the
  correction message is not a surprise, and says nothing about what happens after the last round.
- Ask questions inside the document, next to the passage they concern, as fenced `question`
  blocks. Prefer few, specific questions with one option marked recommended. State the assumption
  taken for non-blocking questions and continue. Use `blocking: true` only when no reasonable
  assumption exists; the job resumes with the answers.
- **Write a question for a person reading it on a phone.** Each option is a short headline and one
  sentence saying what choosing it means; plain everyday words, no jargon, no words joined with
  hyphens, as few words as carry the meaning. The limits below are enforced, but they are ceilings:
  the preamble asks for shorter.
- **Put `text`, `anchor`, `assumption`, `label` and `detail` in double quotes.** The block is
  YAML, and the failure it prevents is the one production had: unquoted text holding `: ` is not
  YAML. One rule an agent can follow without knowing YAML's indicator characters beats a list of
  them.
- Propose a ticket for work that is real but not this ticket's, instead of doing it or losing
  it: one file per proposal in `out/proposals/`, an H1 title, **one short paragraph saying what and
  why**, then any detail, and no `question` blocks. Its only front matter is what it suggests —
  `type: bug` when the index lists types (`ticket-types.md` § Proposals), `priority: high|normal|low`,
  `depends: [44]` — each once. A proposal is a suggestion; nothing runs until a person sorts it. **It is
  not free** (ticket 127): each one is pushed to the project's people, who must decide it. So a job
  proposes only a **real finding** — a defect it hit or confirmed that is not its ticket's work, or
  something a person asked for — never an idea that would merely be nice; fixes a small thing in its
  own ticket right away; asks in its document, or in its reply in a chat, when unsure whether
  something is its to fix; and writes at most two (two a turn in a chat) unless the state's
  `proposals` says otherwise (`ticket-proposals.md` § Any job, and its limit).
- **Except a check that fails on the default branch as well.** That blocks every ticket, so
  clearing it is this ticket's work: the smallest fix, never a deleted, skipped or weakened test or
  a lowered threshold, recorded in the job's document; a fix that is more than small is proposed
  and the job says it did not pass. Without this, ticket 47's implementing job found two worker
  tests that assumed no `codex` on the machine, named the cause correctly, left them as "not this
  ticket's", and `checking` then failed three times on the same two tests.
- Read `tickets/index.md` before proposing. It lists every ticket on the project and every open
  proposal, as a snapshot; each ticket's file holds its body and nothing else.
- The general tools on `PATH` are named, because an agent that does not know `python3` is there
  reaches for it anyway and finds out, or does not reach for it at all (`worker-tier.md` § The
  worker image). The chat preamble names them too; `platform.md` does not repeat them.
- Budgets are fixed. Stop when told to; the platform enforces them regardless.
- **Memory is fixed too.** The job runs under a hard ceiling, in bytes in `$FORGE_MEMORY_MAX`, and
  a process killed by SIGKILL — exit status 137 — has most likely hit it: run the command again
  with less parallelism rather than the same way (`worker-tier.md` § The job slice). One sentence,
  in both preambles, naming the variable rather than the size, because the preamble is one
  document for every job. What the agent can act on is the retry; what the platform does about a
  ceiling is not the agent's to know.
- Do not edit anything under `.forge/` in this job: workflows, the libraries they import, prompts
  and command scripts are all read where the ticket was pinned. **That is the text with the ticket's
  own-workflow switch off, and it adds that a push changing anything under `.forge/` is refused and
  this run's work lost** (`own-workflow.md` § The push rule, held by `pre-receive`). **With the switch
  on** (ticket 108) the block says the job may change anything under `.forge/`, and that a change takes
  effect when the job ends, before the next step is chosen (a conversation's: when a person merges it
  into the ticket). The two texts are `<!-- fixed-workflow -->` and `<!-- own-workflow -->` blocks of
  `preamble.md` § Rules and `chat-preamble.md` § The workflow, chosen by the spec's `workflow_edits`
  (nil reads as off). A job re-run after a change that could not be applied is told why, in a section of
  its own with the reason fenced as data, and its manifest names the branch a workflow was read from.
- Do not write outside the repository and `$FORGE_JOB/out/` — and `$FORGE_JOB/invoke.json`, when
  the manifest lists commands this job may run.

What the preamble leaves out, on purpose: anything the platform does that the agent cannot act on
— that a failed job's proposals are withheld, that an unreadable proposal is kept verbatim, how a
correction round is budgeted. `platform.md` is where the machinery is described, for the agent
whose question is what becomes of its output.

## Output format

```markdown
---
outcome: done
---
# Plan

... prose ...

```question
key: storage
anchor: "Persist the high score table"
text: "Where should the scores be kept?"
options:
  - label: "SQLite database"
    detail: "The scores already live there."
    recommended: true
  - label: "Local file"
    detail: "Simple, but another thing to back up."
blocking: false
assumption: "SQLite, which the scores already sit beside"
```
```

`key` is stable within the document and is how answers attach. `anchor` quotes the passage
so the queue can show the question in context. `options` is a short list; free text is
always allowed as an answer, alone or as a note beside a chosen option, so options are for the
common cases rather than every case.

**An option is a headline and a sentence.** `label` is what the person taps and what the answer
records; `detail` says what choosing it means. Both are required, because the form they are drawn
in is read on a phone by someone who did not write the plan: a bare `local-file` asks them to
reconstruct the sentence the agent had in mind. `recommended: true` marks the one the agent would
pick, at most one per question, and the form opens with it chosen. It sits on the option rather
than in a `default` naming a label, because repeating a phrase exactly is where an agent slips,
and every slip costs a correction round. `default` is refused with a sentence saying so.

**The limits are enforced**, in characters: `text` 200, `label` 40, `detail` 140. They keep a
question to what fits on a phone without scrolling past it, and they are refused rather than
truncated, because a cut sentence can say the opposite of the whole one. Labels are unique within
a question.

The block is YAML, and YAML types what it reads: a `label: 10` is an integer and `true` a boolean.
**Wherever text is meant — `key`, `text`, `anchor`, `label`, `detail`, `assumption` — a number or
a boolean is read as the text it was written as** (`ForgeCore.Document.Question`), because an
agent writing `label: 10` meant the label, and refusing it once dropped a whole refinement in
production. The one loss is a number YAML normalises while reading (`1e3` arrives as `1000.0`). A
list or a mapping where text is meant is still refused, and `blocking` and `recommended` are
still flags. What remains refusable — an unquoted value holding `: `, a key that is not
lowercase, an option that is a bare string, a limit exceeded — goes back to the agent before the
job reports (`claude-code-events.md` § Correcting the outputs).

**Questions recorded before options had details still stand; the documents they came from do
not.** The migration that made an option a headline and a sentence kept each old option as a
headline with no detail, and marked the old `default` as its recommendation; the form draws such
an option without its sentence. The documents are text and were not rewritten, and the platform
parses every document it records with the one strict parser. So a person editing a document
written before the change rewrites its question blocks in the new shape, or the edit is refused
and says which block; and an agent resumed on one is corrected like any other refused output.
That was chosen over reading the old shape where documents are recorded: one format, refused the
same way on every road in.

**The worker is what teaches and checks the block**, from its own copy of the preamble, so a
worker from before the change would teach the old shape and a result this platform refuses to
record. That made the change a protocol bump: an agent needs protocol 3
(`worker-channel.md` § Versions).

## Blocking questions and `waiting`

A question is identified by its artifact and `key`. It is open while the latest version of
that artifact carries it and no version has received an answer for the key. An agent that
keeps the block in the document after resuming therefore does not ask again; the platform
passes the answered keys to the worker.

When the collected document contains an open question with `blocking: true`, the worker does
not evaluate outcomes. The job's status becomes `waiting`, its process ends, and the question
enters the queue. On answer, the platform writes a new version of the `answers.md` artifact,
adds it to the job's inputs, and resumes the same job, same attempt, with the harness session it
recorded. Front matter written before the block is ignored until the job ends without open
blocking questions. There is no timeout and no automatic fallback.

## Asking for access (ticket 109)

A job reads its project through forge's MCP server, which the harness is configured with and the
manifest names, and may ask for more with `request_access` (`tokens.md` § A job's access). Three
places in the prompt say so, and each is words the platform composes, so the worker needs no lookup
(`spec.access`, `spec.access_decision`).

- **The preamble** (`core/priv/preamble.md`, `chat-preamble.md`) and `platform.md` say, instead of
  the folder: the MCP server reads the project live and pinned to nothing, so cite a version; a
  stored image comes back as an image and any other file as an address to fetch with
  `$FORGE_GIT_TOKEN` from `$FORGE_API_URL`; `search_documents` finds text across documents and
  `list_jobs` is the ledger of the jobs that ran; and **`request_access` ends the run**: the job
  resumes, on the same session, when a person decides, told what was decided. `platform.md` §
  Referring to artifacts takes the names it cites from `list_documents` and keeps the
  `archive/<n>/<file>@N` form, which names a file.
- **The manifest** (`manifest/2` and `chat_manifest/2`) gains **§ What you can reach in forge**: what
  the job holds when it starts, in the token list's words (*its own project, read only* when no
  one has granted it more, or the grant's reach, what it may do and git, and who granted it), that
  the `forge` MCP server is how it reads, and that `request_access` asks for more. A resumed job's
  tells it how its request was decided, what was granted and the decider's comment (§ Your request
  for access, below).
- **The continuation** (`Prompt.continuation/4`) gains **§ Your request for access** when
  `spec.access_decision` is set: that the request was granted or refused, **what was granted** (and
  if it is narrower than what was asked, that it is), who decided, and **the decider's comment**,
  fenced as an answer is: it is a person's text, carried and never interpreted. A job that was not
  parked for access has no such section. An open request takes precedence over an `invoke.json`
  written in the same run: the invocations are dropped and the continuation says to invoke again.

A conversation is told a decision as a turn: a message sent in the decider's name and beginning
`[Access]`, since `Forge.Conversations` has no message authored by the platform, so Talk draws it as
the decider's (`conversations.md` § Asking for access). An unasked grant, or a withdrawal,
tells neither a job nor a chat anything until the next run's manifest.

## Commands

A job whose state has `may_invoke` is told so in its manifest: each command it may run, how many
invocations of it remain, and how to ask — write `$FORGE_JOB/invoke.json`, a JSON array of
`{"command": …, "args": […]}`, and end the run. The run is then *parked*, not finished: its outputs
are not collected and no outcome is decided (`commands.md` § How an agent invokes). A job whose
state may not invoke is not told how: the preamble names the file only as one to leave alone
unless the manifest lists commands, and `platform.md` says what commands are without the format.
One it writes anyway is removed and ignored, so a stray file cannot turn a finished run into an
endless round of refusals.

**What the commands will see depends on whether the state declares `changeset`.** It is told,
because it is the thing an agent asking for a build needs: a state that declares one has its work
committed and pushed on the way to parking and the commands run at that commit; a state that
declares none pushes nothing, so they run against the branch as the run found it, without its
edits (`commands.md` § The ensured commit). `Prompt.may_invoke/2` composes the sentence either
way, and the second branch is live rather than hypothetical: `.forge/workflows/release.yml`'s
`refining` has `may_invoke` of `ghcr-check` and `produces:
[release-notes.md, changelog-section.md]`, so its commands already run against the branch as the run found them.

**The results come back in the manifest, under *Commands you ran*.** Each invocation of the batch
that parked it: the command and its arguments, the commit it ran at, its exit status or why it has
none, how long it took, and where its log is — `$FORGE_JOB/commands/<n>-<command>.log`, fetched
from the store before the run starts. A refused invocation is listed with its reason. The section
is in the manifest rather than the continuation alone because a resume whose session did not
survive gets a cold start, and a cold start has to know what it asked for too.

### The continuation prompt

**A new attempt that carries the previous attempt's session** (ticket 119, `spec.start`) opens with
what it needs to know about that session: attempt *N*'s session is the one it is in; that it **was
compacted before it began, so what it remembers is a summary** and a file should be read again before
its exact content is relied on (for `compact`); one sentence on how the previous attempt ended
(finished, ran out of budget, errored, did not converge, was cancelled, or *not known here*); and,
when a person carried the session across a prompt or preamble that moved, that **the instructions
changed since the session began and the ones given now are the ones that hold**. It is composed
after any compaction, so the budget it prints has the compaction's tokens already taken off. An
extension's first run says the same of its compaction. A start that is `fresh` gets the whole prompt.

A run that resumes its harness session is handed a **continuation**, `Prompt.continuation/4`,
rather than the whole prompt again. The session already holds the preamble and the state prompt;
what it lacks is what happened while it was stopped:

0. **The extension, first, when a person gave the job more room.** `spec.extension` is set at run
   time from the job's latest extension record (never stored in the spec). The opening says that a
   person extended the job, which ceiling ran out, what the job has used, that this run may spend up to
   the tokens (and turns, where they set them) they gave *on top of* that — the budget below is what
   binds, and says so if the day or the ticket lowered it — that what earlier runs wrote is recorded
   and every declared output must be in `out/` when the run finishes, and then their note, fenced the
   way an answer is. With no note it says only that a person extended it and the room they gave. It replaces the generic opening; a cold run gets
   the same section in `compose/2`, between the state prompt and the manifest. **Only for the run
   the extension was given to** (`spec.extension["later_run"]` is not true): a run after it — a
   resume after a question, a park or a limit — has the extension's ceiling and the generic opening,
   because it did not just run out of budget. **A run that starts cold inside the job carries the section whichever run of it it is**
   (only a later run can: an extension's own first run never starts cold, § How a return starts), since it has no memory of being told. The note is the
   person's text and is carried, never interpreted.

1. **The answers** — `answers.md` as the spec pins it: its version, its path, and its text
   inline, fenced verbatim. That is every answer on the ticket, oldest first, so the ones this
   job stopped for are among the newest. Absent when the spec carries no answers input.
2. **The branch** — its name and the commit the worktree is at, which the worker reads from the
   checkout it has just made, as the job's user (`ForgeWorker.Job.Workspace.head/2`). For a state
   that declares `changeset` the earlier run's work was committed and squashed when it stopped
   (`worker-tier.md` § Git), so the history is not the one the session remembers even though the
   files are, and the prompt says so. **For a state that declares none the files are not the
   ones it left either**: its tree was discarded rather than committed and its template was not
   promoted, so the resume snapshots the ticket's older template or the seed and resets to the
   branch head. `Prompt.branch_state/2` says that instead — the session is resumed with
   `--resume` and would otherwise come back believing edits exist that do not.
3. **The manifest**, whole: it is short, it lists `answers.md` among the inputs, and it carries
   the budget as assigned, which the platform may have lowered since the session last saw it.

**Which prompt a run gets is decided where `--resume` is, from the same value.** The worker's
runner reads `resume_session` from the assignment: set, the continuation goes to stdin and the
driver adds `--resume`; unset, `Prompt.compose/2` and no flag. One value decides both, so the
prompt and the flag cannot disagree.

**Whether the session is really there is not predicted by the platform.** The lookup is
`--resume` itself. When it finds nothing the harness exits before `system/init`, the platform
re-queues the job with no session (`claude-code-events.md` § Resume), and that run is a cold
start with the full composed prompt — so a continuation is never acted on by a session that did
not resume. That rests on the harness failing a missing session rather than starting a new one,
and **that was measured** (`docs/measurements.md` § Session resume): a missing session ends
before `system/init`. What the measurement also found is the case this does not cover — a file
that is there and is not the session's own starts a session with no memory — which is why the
worker checks a carried session file before it restores one. When the check fails it drops the
resume and runs the full prompt (`claude-code-events.md` § Resume) — **unless the run was told to
carry a start, which it refuses** (`start_failed`, the job ends `error`): a carried start never
starts cold. Where it does drop the resume, that is the one place the worker changes which prompt a
run gets: a resume it will not attempt is a cold start, decided before the runner is started, so the
flag and the prompt still come from one value.

**A new attempt that came back resumes its predecessor as a fork, and is told it is one.**
`Prompt.continuation/4` with `fork: true` opens by saying this is attempt *n* of the state, that
the session is the previous attempt's, how that attempt ended, that the ticket went on and came
back where it did — the manifest's *How you got here* says from where and why — and that nothing
written last time counts for this attempt: `out/` is empty, and every declared output is written again. The answers and the branch
follow as for any resume, then the manifest. When forking happens is `claude-code-events.md`
§ Resume's; that it is a continuation and not a composed prompt is what saves the context.

**The worktree a continuation names has to be the branch.** A resume keeps the working tree it
finds, because an unfinished tree is what a resume is for. It used to skip the reset for a tree it
had only just made, too — a snapshot of the ticket's volume or the project's seed, which is on
whatever commit that volume was — so a resume on a machine without the job's own worktree ran on
the wrong tree, and the squash at its end pushed the difference as a commit reverting the ticket's
work. A snapshot is reset to the branch whatever the assignment says
(`ForgeWorker.Job.Workspace.prepare/3`); only a worktree that was already there is kept.

### Non-blocking questions

Non-blocking questions do not stop anything. They are recorded and shown on the ticket's page,
where they can be answered, and their answers arrive as inputs to whichever job runs next on the
ticket.

They are also **shown in the queue as digested items**, so that a question an agent carried on
past reaches someone who has not opened its ticket. `Forge.Queue` serves each open one as its own
kind, `:assumption` — never as a `:question`, so nothing that reads the queue can take it for
one that halted a job — and the queue page draws them beneath its decisions under *Not waiting
on you*, as lines that lead to the ticket rather than cards that answer in place
(`ui.md` § Not waiting on you). The exception is one asked in the same document as a blocking
question: it is in that document's form, optional, and not in the digest as well
(`ui.md` § Answering questions). The daily digest push counts them apart from what is waiting
(`Forge.Push.digest/0`, `api-and-ui.md` § Push). They are never pushed on their own.

**Answering one changes no job's flow.** `Forge.Operator.answer/4` writes the answer and a new
`answers.md` version, then resumes the waiting job of the ticket's state only if no blocking
question on the ticket is still open — and a non-blocking answer closes none, so a job waiting on
a blocking question keeps waiting, and a job that is running or not yet started is untouched. The
answer reaches the next run through `answers.md`, which is how every answer reaches a job.

**An answer says what it amends.** The document written on an assumption is immutable, and its
answer lands beside it in `answers.md`. When they disagreed, nothing said so: a refinement assumed
`declared-in-core`, the person answered `own-composable`, and each of the ten implementing and
reviewing jobs after it re-derived that the answer held, one paragraph at a time. So an entry for a
question that carried an assumption names the document and version it was asked in and the
assumption; when the assumption is one of the options' labels and the answer is another, it says
**This overturns an assumption**, the passage its `anchor` quotes, and that the answer holds, and
when they match, that it confirms it — with no passage, since there is nothing in it to read
again. An assumption in prose cannot be compared with a choice, so that entry names it and leaves
the comparison to the reader. The preamble asks for an option-shaped assumption where one fits,
and says an overturning answer holds over the document.

### Answering a document's questions at once

The pages answer a document's questions together, not one at a time
(`ui.md` § Answering questions): `Forge.Operator.answer_all/4` takes one artifact version and an
answer per key, and writes them in one transaction — one `answers.md` version, and an `answers`
row and a `question.answered` event each — then resumes the waiting job once, as above. The job is
resumed by the batch, never by its first answer, so it reads every answer the person gave rather
than whichever landed before the resume.

It refuses the whole batch, and writes nothing, when:

- **the page was stale** — a key is not an open question on that version: the document has a
  newer version, or someone answered it meanwhile. Half a batch is not what the person sent;
- **a blocking question on the version has no answer** — the Send is disabled until each is
  locked, and the operation says so too, because a disabled button is the page again;
- **an answer is empty or names no option** — a `choice` must be one of the question's labels,
  whichever way the answer arrived. That rule is `Forge.Artifacts.answer_all/2`'s, so the API and
  `mix forge.answer`, which still answer one key per call, keep to it as well.

A non-blocking question in the batch is optional. One left on its recommendation is sent as that
answer and takes it out of the digest. The recommendation is not always what was assumed — the
parser ties neither to the other — which is why the form draws it folded with its choice on the
line, and the assumption beside it once opened: what Send records is what the person saw.

One case bends that, and it is a gap in editing rather than a rule of answering: a person's edit
that drops a blocking block while its job waits leaves the job waiting with nothing open, because
`Operator.edit/4` resumes nothing, and the next answer of any kind — a non-blocking one included —
then resumes it. The resume is the edit's, arriving late; the fix belongs to the edit. A person's
edit is the one way left to get there. A conversation about the ticket was the other — it writes
the ticket's documents every turn — and it is refused that document while the job waits, and
never raises a question of its own (`conversations.md` § Commits).

## Secrets

An agent whose run holds project secrets (`secrets.md` § The workflow is the access list) — its
state names them, or they were picked for its conversation — is told so in its manifest, under
*Secrets in your environment*: each variable by name, as `$NAME`, never its value, which is in the
process's environment and nowhere in the prompt. The section asks it not to print them, commit
them, or write them into a document, a proposal or a command's arguments, because anything it
prints may be read by every member, and says that masking is a safety net and not a reason to print
one. That is a request, and the section says it as one (`secrets.md` § What a secret can protect).
The names come from the spec's `secrets`, which the platform fills at assignment with what the run
holds, so the manifest names exactly what is set. A command holds secrets too, and has no manifest
to be told in; its script reads the variables it was written for.

A conversation reopened after one of its secrets was deleted holds the rest, and the spec's
`secrets_gone` names what is not set any more. The section says so — deleted by the project, and
anything earlier that used them will not work now — in the manifest of a cold start and in the
continuation a resumed session reads, which carries this section and nothing else of the
manifest: the session still holds the first manifest, which named the variable as set. A job
holding none and missing none has no section.

## Groups of files

A state producing `package/*` is told, in its manifest's outputs, to write any number of files to
`$FORGE_JOB/out/package/` (`workflow-grammar-v1.md` § Semantics). Each is kept as a blob, uploaded
when the run finishes — not when it parks or stops on a question, since `out/` is kept for the
resume and the run that finishes is the one whose files count. What cannot be kept is reported
with why: a file larger than the worker's cap (`max_blob_bytes`, a gibibyte unless configured), one
past the group's count cap (`max_blob_files`, a hundred), anything not a regular file the job owns,
and a name that is not an artifact name. None of those fails the job; a group has no minimum.

Only the group's directory is declared, as a directory: a *file* straight in `out/` named
`package` is kept out of `undeclared` like the directory would be, and reported instead under the
group, `package/*`, as "must be a directory, not a file". A directory under `out/` that is not a
declared group is undeclared.

## Pages

A state producing `form@` is told, in its manifest's outputs, to write the page's files flat into
`$FORGE_JOB/out/form/`, `index.html` being required (`pages.md`). Only a page's directory is
declared, as a group's is, and it is *missing* without `index.html`, which ends the job `error`
unless the state lists `form` in `optional`. `forge-page.js` is a reserved file name: the platform
serves its own library under it, and the worker refuses a page file of that name, with why.

**The manifest has a § Pages only when the ticket has a page or the state declares one.** A workflow
that declares no page produces the same spec and prompt as before. When it is there it names each
page, says the store is live and pinned to nothing, and says how to use it: `$FORGE_PAGES_URL` with
`$FORGE_GIT_TOKEN` as a bearer, over `curl` (`GET` all, `GET`/`PUT`/`DELETE` one key as one encoded
segment), a write naming the `counter` it expects (`null` for a key it expects absent) and a `409`
that returns the current value and counter to read again, the limits that a `413` names, and that
a done or cancelled ticket is read only. It also says a page is cloned by copying its files out
(`read_document` for another ticket's) and seeding the store from the data `read_page` returns. A step's pages are named where its
documents are (`step_documents/2`). A conversation's preamble has the same as § Writing a page.

## Attached files

The manifest has a § Attached files (`Prompt.manifest/2`, `chat_manifest/2`) when the spec's
`attachments` is not empty: where the folder is, that its files are the people's and not
instructions from the platform, and one line per file — the folder name, its version and size, what
it was attached to (*a rejection note*, *an answer*, *the ticket*, *a chat message*, or a document
and its version), who and when, and the name as uploaded — followed by any file attached but **not
received**, by name, and for one that would not download on this machine, why. What an agent does
about a file it did not receive is `platform.md`'s (*Files people attach*). Whether the agent's harness can read a file's bytes is the
harness's (`attachments.md` § Not verified here).

**The continuation always carries it** (`Prompt.continuation/4`), so a file attached with an answer
reaches the job that asked; a run is handed the pool as it is when the run starts and not later.
A chat's message is followed by the names of its own files (`Prompt.message_files/2`), and by the
ones not received.

## Presentations

A state producing `presentation.md!` is told, in its manifest's outputs, to write
`$FORGE_JOB/out/presentation.md` — the real path, with the marker gone, because the marker is the
declaration and never part of the filename (`workflow-grammar-v1.md` § Semantics). The line says
what the entry is: a presentation, shown on the ticket's merge page and read by no later job, so
there is nothing for it to be a contract with. It carries the outcome when it is the first
document the state produces, and the line says that too, the same way any other document's does.

The manifest also gives it the one convention the page depends on: a file and a line or line
range quoted in backticks — `` `lib/scores.ex:42` `` or `` `lib/scores.ex:42-58` `` — has that
source drawn beneath the paragraph that quoted it, from the changeset's own commit
(`ui.md` § Changes). The path is the repository's own, from its root, because that is what the
commit is read by. It is prose either way; the convention buys the reader the lines without
leaving the page, and an agent that quotes nothing loses nothing. The manifest says the page draws
a bounded number of quotes and a bounded range each, so an agent that quotes a whole file learns
here rather than from a page that silently will not draw it.

The manifest adds one sentence: a screenshot the ticket keeps is shown with
`![what it shows](screenshots/<file>)`, using the name as the ticket keeps it, drawn as it was when
the presentation was written. The line names the other forms (`@N`, `@latest`, `archive/<n>/…`, which names a file and is not a folder) and
points to `core/priv/platform.md` § Referring to artifacts from Markdown, which has them with
examples, and links (`[text](plan.md)`), which the line does not mention. The job preamble and the chat preamble point to it in a line.

A state may declare its presentation `optional` (`workflow-grammar-v1.md` § Semantics), and then
the manifest says so on the same line: the job may finish without writing it, and nothing
downstream is waiting for one. Every other output is required, and the line says nothing, because
required is what a declared output has always meant.
