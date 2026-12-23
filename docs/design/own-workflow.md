# A ticket that may change its own workflow

A ticket's workflow is pinned at admission, its jobs are told not to touch `.forge/`, and a change to a
command, a prompt, a state or a transition reaches a ticket only by a separate chat, a merge to the
default branch and a person's re-pin (`workflow-grammar-v1.md` § Pinning). This note is the standard
for a **switch** on the ticket that a person turns on. While it is on, the ticket's jobs and the chats
about it may change `.forge/` on the ticket's branch, and the ticket runs on what they wrote from its
next step, without the detour. The changes are ordinary commits on `ticket/<n>`, reviewed with the rest
of the change, and reach the default branch when the ticket merges.

Two rules keep that from widening what an agent may do (`vision.md`: *agents may experiment, never
widen their own envelope*):

- **A ticket running on a workflow read from its own branch never merges into the default branch
  without a person's approval**, whatever that workflow says, because an agent could otherwise edit
  away the approval in front of its own merge (§ The merge guard).
- **Such a workflow may not hand the ticket a secret it did not have**, because an agent must not grant
  itself a credential (§ Secrets: the baseline).

Nothing else a workflow can say is held back: the ticket's cap, each state's budget, a machine's
resources and a time limit may all be changed by a self-written workflow. That is deliberate, and it
amends `decisions.md` (§ Environments and experiments).

With the switch off, and for every ticket that never had it on, nothing behaves differently from
before, except one rule: **a job's push may not change `.forge/`** (§ The push rule).

## The switch

`tickets.workflow_edits`, boolean, off by default. Three columns come with it (a migration, so a
breaking change, `CLAUDE.md` § Commit messages), none backfilled — every existing row is
`default`/null:

| Column | Is |
|---|---|
| `tickets.workflow_edits` | boolean, not null, default false: the switch. |
| `tickets.workflow_from` | `default` or `branch` (`Ecto.Enum`), not null, default `default`: where the **pin** was read from. |
| `tickets.baseline_secrets` | `text[]`, null while `workflow_from` is `default` (the pin is then its own baseline); the secret names the pin used when the first pin read from the branch was made, otherwise. A check constraint holds `(workflow_from = 'branch') = (baseline_secrets IS NOT NULL)`. |

**Only a person turns the switch.** On the ticket's page any member of its project may, whoever may act
on the ticket today; over the API a token needs **Tickets *write*** on the ticket, its reach checked as
for every other Tickets write (`tokens.md` § Tickets write). `Operator.set_workflow_edits/3` and
`Operator.admit/3`, when asked to turn it on, refuse **any token with a `job_id`** (a granted one
included) and **any project token** (`Guard.person_id/1` is nil); `set_workflow_edits/3` then asks
`allow(…, {:tickets, :write})`, and `admit/3` the admission checks it always makes. The API action's need is `{:person, {:tickets, :write}}`. MCP has no door for it, and a
chat's `transition.json` has no field for it. A schedule's ticket and an accepted proposal pass nothing,
so they start with it off. Whoever may read the ticket sees whether it is on.

`Tickets.set_workflow_edits(ticket, on?, actor, via)` locks the row, refuses a done or cancelled ticket,
and logs **`ticket.workflow_edits`** `{on, via}` with who did it (*the person*, or *the person via the
token*). An admission with the switch on logs the same event. Turning it on or off never asks first, not
even while a job runs.

**Turning it off** leaves the ticket on the workflow it has. Later changes on its branch are no longer
applied, a person's Re-pin and an update step read the default branch again, and a job's push that
changes `.forge/` is refused (§ The push rule). **The merge guard stays** until the ticket is re-pinned
from the default branch: it follows the pin, not the switch (§ The merge guard).

## When a change is read

A change is read only **between** steps, never in the middle of a running job. Five places read it, all
by one reader, `Forge.OwnWorkflow`, which does git reads only and never under a row lock:

1. **A job's end, before the edge out of its state is chosen** (`Engine.after_job/3`; for a command
   batch `Commands.decide_batch/1`; for a kept job's work `record_kept/3`). The edge is then chosen on
   the new workflow, as an update step does today, so an agent may add a way out of its own state and
   take it. A command batch's outcome is mapped by the **old** state's `exit`, and the edge chosen on
   the new workflow.
2. **A hand-back** (`outside-work.md` § Hand-back), after what was pushed is recorded and before the
   move.
3. **A chat's merge into the ticket** (§ A chat merges into the ticket), at the new head.
4. **A person's Re-pin** (`Engine.repin/2`). While the switch is on it reads `ticket/<n>`, not the
   default branch: no change is `:already_pinned`, and a refusal is
   shown on the act as `{:error, {:workflow_refused, r}}`, not stuck. It is made on the switch and the
   pin it read them under: pressed as the switch is turned, or after an update step or a chat's merge
   moved the pin, it is `{:error, :stale_repin}` and writes nothing.
5. **An update step's re-pin** (`workflow-grammar-v1.md` § Bringing the branch up to date). While the
   switch is on it reads the ticket's branch after the step brought it up to date, never the default
   branch. A refusal there is today's skip: the step goes on, the reason is on `ticket.branch_updated`,
   and the next job's end meets the change and stops the ticket. The re-pin is written on the switch and
   the pin it was read under, checked under the ticket's lock as a Re-pin's is (`repin_current?/2`): a
   person's switch and Re-pin do not take the step's own lock, so the switch turned off while the step
   ran drops the re-pin, and the step's visit and edge are recorded without it.

`OwnWorkflow.prepare(ticket, opts)` returns `:none`, `{:apply, prepared}` or `{:refuse, refusal}`. The
applying act reads the switch and `workflow_commit` again under the ticket's lock; if either changed
since `prepare`, it applies nothing. A job whose ticket moved on (an orphan) applies nothing, because
the apply happens only where `put_after_job`'s first clause would match. **The edge out of the job's
state is chosen on the row read under that lock**, with a change or without one: a chat's merge or a
person's Re-pin may have written a branch pin since the ticket was read, and the edge chosen on the
older row would have had no merge guard.

**Is there a change?** `H` is the head of `ticket/<n>` (or `opts[:at]`). The paths under `.forge/` that
differ from the pin to `H` are found with `Git.changed_paths` (`renames: false`: a removal and an
addition each under its own path, not one rename under its destination), filtered by the `another_type?`
rule `Tickets.drift/2` already uses (another type's file is not this ticket's change). An empty list is
`:none` — **unless the merge of the branch would carry a change to another type's file.** That is
measured **by the merge's own model**: with `D` the default branch's head, `Git.merge_tree(D, H)` is
written in memory and its tree is diffed against `D` (`renames: false`), and a path under `.forge/` that is
another type's and appears there counts. So:

- what `main` changed since the branch left it, what an update step's merge brought in, and what a
  job's own merge of the default branch brought in carry nothing, and do not count. A job's own merge is
  squashed by the worker into a single parent unless the run was handed the default branch (an
  integrating job or a conversation keeps `main` as a second parent), so for an ordinary job the merge
  base stays at the old fork point: a comparison of `merge-base..H` with `D..H` would count `main`'s own
  change as the branch's, and a rename that one list pairs and the other does not would hide a removal.
  The merge does not care how the branch came to hold what `D` holds;
- the branch's own change to another type's file counts, whatever `main` has done to the rest of the
  file since;
- a git that cannot answer keeps the guard up: a read that fails open would end it. So does a merge
  that conflicts, **when the guard is already up** (the ticket is pinned from its branch) **or another
  type's file differs between `D` and `H`**. A merge that conflicts has no tree to diff, and a read that
  knows less than the one that raised the guard never lowers it: a ticket pinned from its branch for an
  edit the merge carries stays so while `main` conflicts with it, and is not re-read from the default
  branch. The next update step's real merge moves the merge base and ends it where the conflict was
  `main`'s own;
- a branch's edit outside `.forge/` can change another type's file: git's merge follows a rename `main`
  made into `.forge/` from outside it and applies the branch's edit of the old path to the new one, a
  change under a path no diff of `D` and `H` under `.forge/` shows. That is why the merge is made on
  every read and not only when another type's path differs. **Not covered:** that same rename on a ticket
  still pinned from the default branch when the merge conflicts (a conflicting edit to code, mostly): a
  conflicted merge leaves no tree to diff, the answer falls to the list of what differs, and that list does
  not show the rename. The merge cannot land while `main` conflicts, and the next read once it is clean
  (the update step's, or a job's end) sees it, when there is one (a change never read is the gap below); a guard raised on every conflict would raise one on every
  ticket whose code `main` has touched.

It is not measured from the pin: once
the ticket is pinned from its branch at `H` the next read diffs `H` against `H`, and a guard that looked
only there would drop at the second read while the file still merges. Nothing of this type's pin reads
that file, but it merges with the ticket all the same, so the ticket is **pinned from its
branch at `H`**, to the workflow it already had, and the merge guard follows. Every input of a pin lives under `.forge/`: the validator forces a command's `run:` there and a
prompt is read as `.forge/<prompt>`.

**Default when identical.** If the same filtered diff from the default branch's head `D` to `H` is empty
and no other type's file differs (above), the branch holds the default branch's workflow, and it is
prepared **at `D` as a `default` pin**:
identical files, no merge guard, the baseline reset. Otherwise it is `Tickets.prepare_repin(project,
ticket, at: H)` as a `branch` pin. This is the one reading the design adds to "a change on the branch
is applied": without it an update step's merge, or a job's own merge of the default branch, would
raise the merge guard on a ticket that changed nothing under `.forge/`.

Applying a change is **a re-pin of the ticket to its own type's workflow read at `H`**, by the same
validation admission and a re-pin use. It is recorded as **`ticket.repinned`**, naming who made it (the
job, or the person who merged a chat or handed back, or the engine for an update step), both commits,
and `"branch" => "ticket/<n>"` when it was read from there.

### What is pinned is what was read

A change is read **once, at one commit**. The prepared definition and the sha `H` (or `D`) are stored
together, and every prompt and script is read from that commit, never from the branch by name a second
time. A `branch` pin writes **`refs/forge/workflow/<n>`** to `H` inside the same transaction, after the ticket's row
is updated and under its lock (`OwnWorkflow.pin/2`), so that an apply skipped under the lock never moves the ref:
a job's squash rewrites `ticket/<n>`, and the pinned commit must survive `gc`.

Every pin write goes through one changeset, `Ticket.repin_changeset`, which gains `workflow_from` and
`baseline_secrets`. Admission, a Re-pin from the default branch, an update step at `D` and `refresh/3`
(a release of a never-started ticket) write `default`/nil; a branch pin writes `branch` and, the first
time, the baseline.

## A change that cannot be applied

`prepare` refuses, giving `{:refuse, %{commit: H, code, why, secret}}`, when the workflow read at `H`:

- has no file for the ticket's type;
- does not parse or validate;
- cannot be read;
- has no state the ticket is in;
- (for a `branch` pin only) names a secret outside the baseline (§ Secrets: the baseline).

The words reuse `Forge.Update.skip_words/1`.

**A refusal sticks the ticket** in the state of the job that pushed it, **on its last good workflow**:
`put_stuck(…, {:workflow_refused, facts})`, as a moved branch does. The facts are `commit`, `code`, `why`
(whole, cut at 4,000), `secret`, `stays_on`, and, from a job's end only, `job_id` and `outcome` (the
edge it deferred). `Engine.workflow_refused_stop/1` reads it as `Engine.branch_moved_stop/1` does. The ticket
reads *stuck*, in the queue too, and the reason is shown on the ticket (`ui.md` § The details). The
stick's facts are the whole record of a refusal; there is no event of its own.

**Running the state again** starts a job on the last good workflow that is told why: in `put_retry`,
when the latest stick is `workflow_refused`, `entered` gains `"workflow_refused" => %{commit, why,
stays_on}`, and the manifest renders it as its own section with the reason fenced as data
(`job-prompt.md`). That job's end tries the change again.

**Unsticking, one rule.** When a change applies to a ticket whose latest stick is `workflow_refused`:

- with an `outcome` (the stick came from a job's end), the deferred decision is taken now on the new
  workflow (`put_after_job` with that job and outcome);
- without one (a chat's merge, a hand-back), the ticket goes back to `active` when its state runs no job
  (a human state, a chat step), and otherwise stays stuck with the notice gone, offering Run again and
  its edges.

A retried job's end needs nothing extra: Run again already made the ticket active. So a stuck ticket is
unstuck by the next change that applies: a retried job's end, a chat's merge into the ticket, a
hand-back, or a person's Re-pin (which reads the ticket's branch while the switch is on).

## The merge guard

**While a ticket is pinned to a workflow read from its own branch, every transition into a merging
state needs a person's approval of the changeset version it merges**, as if the edge said `approve:
[changeset]`, whatever the pinned workflow declares on that edge. The engine never takes such a
transition by itself: no automatic edge, no update step's route into a merge, no route (b) edge.

**It follows the workflow, not the switch.** It holds for as long as `workflow_from == :branch`, whether
or not the switch is still on, and ends only when a `default` pin replaces the pin (a Re-pin from the
default branch, or an update step's or `prepare`'s `default` reading). Otherwise turning the switch off
just before the merge would let an edited workflow with its approval removed merge unread.

**It is raised by what merges, not only by what runs.** A ticket whose branch changes another type's
workflow file is pinned from its branch as well, to the workflow it already had (§ When a change is
read): that file is read by no pin of this ticket, and merges with it all the same. A Re-pin with the
switch on reads the branch again and leaves the guard up while such a change stands; a person ends it
by switching off and re-pinning, or by the change leaving the branch.

**It is a read rule, not stored.** `Tickets.parsed_workflow/1`, the single read every engine path and
screen goes through, applies `ForgeCore.Workflow.with_merge_approval/1` when `workflow_from == :branch`.
That function appends `changeset` to `approve` on every transition into a state `merges_on_enter?`
(no duplicate). Every existing approval path then behaves "as if the edge said approve":
`Core.step` answers `{:approval, _}`, `rebase_outcome` asks, a person's choose, decide, Accept and jump
record the approval, and the queue's `decision_edge?` hides it. The pinned definition is not rewritten,
so the guard ends exactly when the pin does.

**The update step is the one path that ignores `approve` today**, and needs two changes:

- `ForgeCore.Engine.after_update/4` returns `{:approval, edge}` for an edge that requires one, and
  `put_update_edge` sends it to `put_pending_approval`. For a validated file the case is unreachable,
  because the validator refuses `approve` out of an update step; it is reachable only through the guard.
- `runnable_update/2` and `recover_updates/0` skip a ticket with a `pending_transition`, so boot does
  not re-run a step that is waiting for its approval. A rejection already sticks, and a stuck step offers
  its edge out.

**What the guard is, and is not.** It is "as if the edge said approve", so it is as strong as an
approval is anywhere. A ticket chat deciding in its opener's name, or a granted job
(`tokens.md` § A job's access), approves as it does on every other edge; the guard does not make a
person out of it. The guard is also not a review of the workflow: the person approves the changeset
version, which carries the `.forge/` changes in its diff, and reads them with the rest.

## The push rule

With the switch **off**, **a job's push may not change `.forge/`**. It is a rule the platform holds at
the push, for every push made with a job's token to its ticket's branch, because only `pre-receive` sees
the pushed objects (`git-hosting.md` § `pre-receive`). A path under `.forge/` may change in such a push
only to what the default branch holds at that path (so a job's own merge of the default branch is not
refused), and only what the push itself changes is looked at: `.forge/` changes already on the branch
from a time the switch was on stay, and are not refused again.

- `Forge.Git.Http.env/7` sets two variables for a `git-receive-pack` POST with a job's token (`job_id`
  set, its own project) when that token's ticket has `workflow_edits = false`:
  `FORGE_WORKFLOW_FIXED_REF=refs/heads/ticket/<n>` and `FORGE_REFUSAL_FILE=<stem>.refused`. Both are in
  `@cleared`, so nothing on the network sets them.
- `pre-receive`, for that ref only, takes the paths changed `old→new` under `.forge` and the paths
  differing `default→new` under `.forge`, both from `diff-tree -r -z --no-renames --name-only`, with
  `old` replaced by the default branch when it is the zero id. **The intersection is refused**: the
  hook writes the paths NUL-separated to the file, prints `forge: …` with the count and up to 30
  sanitised paths (unprefixed, so they are not 30 `git.hook.said` rows) and denies.
- `report_refusal/2` reads the file and appends **`job.push_refused`** `{ref, paths (at most 30, each cut at 120
  characters), count}` with `job_id` and `ticket_id`.
- **A refused push refuses the whole run's work.** Nothing is written, the job fails as a job whose push
  was refused fails today (`Jobs.fail` ends it `error`), and its work is lost. The worker is unchanged
  and needs no protocol bump: it only sees a push that failed. The job's page and Activity say the push
  was refused because it changed `.forge/` with the switch off, naming the paths (`ui.md` § The details).
- **The switch is read at the push**, not at the job's start: a job that started with the switch on and
  pushes after it was turned off is refused like any other, whatever its preamble said. The preamble's
  warning is what stands in front of it.
- **Not checked by this rule**: a person's own push (a ticket taken over), a person's or a project's
  token, and the platform's own pushes (`push_internal`: an update step, a chat's merge into the ticket,
  keeping a job's work). Those never get the variable.

**A known consequence.** With the switch off, a job's merge of the default branch (an integrating job,
`job-prompt.md` § Integrating the default branch) that touches a `.forge/` file the ticket changed
earlier is **refused**: the file differs from the default branch before the push and the merge changes
it. A path that the merge leaves as the default branch holds it is allowed. The rule cannot tell a
job's resolution from an edit. With the switch on the rule is not applied, and an update step's merge is
the platform's own push, which is not checked either.

## A chat merges into the ticket

While the switch is on, the page of any conversation about the ticket — a chat a person opened on it, and
a step that is a chat while the step is open — offers, beside its usual merge into the default branch
(`conversations.md` § Commits), **a merge of its whole branch into the ticket's branch**, pressed by a
person. Why the whole branch: a partial merge is not something git does cleanly, and the person reads the
diff first. This reverses `conversations.md`'s rule that a chat's work never reaches the ticket's branch,
for a ticket with the switch on.

`Forge.Conversations.merge_into_ticket(chat, user)`:

- runs inside `:global.trans({:forge_update, ticket.id})`, so it never interleaves with an update step;
- checks one refusal function, `ticket_merge_refusal/2`, shared with the page (`Merge.check_chat_into_ticket/2`
  is the page's dry run, on the same plan). **Refused, with nothing moved and the reason shown**: the
  switch is off; the ticket is done or cancelled; it is in the merge queue; it is in a merging state; an
  approval is pending; an update step is running; a `:workflow` or `:command` job of the ticket is live,
  or another step chat is (this chat excluded: a step's own conversation does not count against itself);
  and when the merge conflicts, in which case the chat fetches `ticket/<n>`, merges it and commits, and
  presses again;
- does the git work with `Forge.Update.bring_in(ticket, source_sha, message)`, the update step's decide,
  merge-commit and write, generalised: a fast-forward, a merge commit `Merge chat/<id> into
  ticket/<n>`, or *already in*, pushed with a lease as an update step's is;
- prepares the own change at the new head, and then, in one transaction under the ticket's lock,
  records `Artifacts.put_changeset` as a new `changeset` version **authored by that person**, as a
  hand-back is; `Jobs.put_base`; **`chat.merged_into_ticket`** `{from, to, chat_head, kind, version_id}`; and
  applies the change or sticks the ticket.

The chat is not ended and its branch is kept. Both merges stay offered, and it may merge into the ticket
again. `Tickets.started_ids/1` counts a ticket with `chat.merged_into_ticket`, so a held, never-started
ticket is not refreshed over the merge. `Operator.merge_chat_into_ticket/2` checks `allow(chat, user,
:use)` and membership; a chat has no token door for it.

**A chat's change that cannot be applied stops the ticket too**, as a job's does: the merge lands, the
ticket sticks on its last good workflow with the reason shown, and the chat is still open to fix it. A
step chat's ticket sticks in that step. Every route follows one rule; there is no refusal before the
merge.

**A step that is a chat**, merged into the ticket mid-step, is left by Accept on the workflow the ticket
then has: its outcomes and their edges are the new workflow's (`conversations.md` § A conversation that
is a step). It is the one exception to *nothing changes the pin while something is live on the ticket*.
`Engine.accept/5` re-reads the ticket row, and refuses `:workflow_changed` if the locked pin differs from
the one it parsed, so a pin that changed between the page and the press is not accepted against.

## A hand-back applies too

When a person or token hands back a ticket they took over (`outside-work.md` § Hand-back) with the switch
on, the workflow at the handed-back head is applied as at a job's end, and a change that cannot be
applied stops the ticket the same way, in place: the move the hand-back chose is not made, and a person
repairs the workflow and moves it on. `hand_back/3` prepares after `record_push` and applies or sticks in
`close_and_move` before `move_back`, which then reads the moved struct. It skips the apply, saying so on
`ticket.handed_back`, when an approval is pending or the ticket is queued.

## What a job is told

With the switch on, a job's preamble (and a conversation's about the ticket) says it may change anything
under `.forge/`, and that a change takes effect when its job ends — for a chat, when a person merges it
into the ticket — before the next step is chosen. With it off, the preamble says what it says today
(`job-prompt.md` § The contract) and adds that **a push changing anything under `.forge/` is refused,
and this run's work with it**.

It travels in the job's spec with **no protocol bump**: `ForgeCore.Job.Spec` gains `workflow_edits` (nil,
or `%{"on", "branch"}`), filled at run time by `Jobs.runtime_spec` for workflow jobs and ticket chats.
`preamble.md` § Rules and `chat-preamble.md` § The workflow gain `<!-- own-workflow -->` and
`<!-- fixed-workflow -->` blocks, chosen by `compose/3`. Absent reads as off, which is today's text, so
an older worker only fails to grant the permission (`worker-channel.md` § What needs a bump). A
manifest also names the branch a workflow was pinned from.

## Secrets: the baseline

**A self-written workflow may not give the ticket a secret it did not have.** A change read from the
ticket's branch that names, on any state or command, a secret that no state or command of the
**baseline** names is not applied, and stops the ticket as a broken change does, naming the secret.

- **The baseline** is the workflow the ticket was last pinned to from the default branch (at admission,
  or by a re-pin or update step that read the default branch). It is stored as the secret names that pin
  used (`tickets.baseline_secrets`, set at the first pin read from the branch and kept until a `default`
  pin clears it), from `ForgeCore.Workflow.secret_names/1`, over every state and command.
  `Forge.Secrets.naming/1` walks the same two lists. The validator's private `secret_names/1` checks
  shapes and stays.
- It holds for **every route**: a job's push, a hand-back and a chat's merge alike.
- A secret is added the way it is today: through the default branch, and a re-pin (`secrets.md`).

**What it does not stop.** The rule is about names, not about where they are used.

- A name the baseline holds may be moved to any state or command: a baseline secret named by an early
  state may be named by a state or a command that did not hold it.
- A **changed command's script can use a secret an earlier state had**, when the command that holds it
  is a command whose script a ticket now writes: `build` or `test` running the agent's script holds
  what its command names, and the script is the agent's.
- Nothing is held back from the cap, a state's budget, a machine's resources or a time limit
  (`decisions.md`, amended).

So the guarantee is that a self-written workflow cannot make a secret reach a ticket that nothing in its
baseline could, not that a secret stays out of an agent's reach once the baseline gives it to one.

## What it leaves alone

- **A change made while the switch was on and never read.** The guard follows the pin, and a change
  becomes the pin only where it is read (§ When a change is read). Turned off before the next step's
  end, a job's push (accepted while it was on) is never read, and the ticket merges as its own workflow
  says, which may be no approval at all. The same holds for a person's own push, and for a refused change
  a person moves the ticket past with the switch off or an update step skips: the next read, with the
  switch on, meets it again and sticks the ticket, with it off nothing does. Raising the guard whenever
  `ticket/<n>`'s `.forge/` differs from the default branch's would close these and cost a git read at
  every decision; **it is not built, and whether it should be is a person's to decide**.
- **A chat's merge checks, then acts.** Its refusal (`Conversations.ticket_merge_refusal/2`) is read before
  `bring_in` pushes and not again under the ticket's row lock; only an update step shares the global lock
  it holds. Under the lock the apply reads again the switch and the pin, and nothing else: a job started, an
  approval requested or a move made in between is not seen, so the merge lands and its change is applied all
  the same. The worst case the review traced is a running job's push meeting a moved branch (a *branch moved*
  stop).
- **The push rule's two `diff-tree` reads fail open** (`|| true` in `pre-receive`): were the default
  branch missing the push would pass. It cannot be reached today, a hosted repository always has one.
- **The pin's ref when the transaction rolls back.** `refs/forge/workflow/<n>` is moved inside the
  transaction that writes the pin (`OwnWorkflow.pin/2`); a later step of that transaction failing rolls
  the row back and leaves the ref on the new commit, so the old pin's commit may then be reachable only
  from the default branch's history, which it is for a `default` pin and not for a `branch` one.

- **A command's kept build** (`worker-tier.md` § The command copy): a command whose script a ticket
  changes still starts from the copy an earlier script kept.
- **Applying a change in the middle of a running job**: out of scope. A change applies only between steps.
- **A project setting that forbids the switch, or limits it to admins**: out of scope; any member may
  turn it, as any member may already re-pin a ticket or jump it to any state.
- **Landing a ticket's workflow changes ahead of its code**: out of scope. They reach the default branch
  when the ticket merges.
- **A chat merging into its ticket with the switch off**: out of scope; the merge into the ticket
  exists only while it is on.
- **The switch on a schedule or on accepting a proposal**: out of scope.

## Events

| Event | By | Carries |
|---|---|---|
| `ticket.workflow_edits` | the person | `on`, `via` (the page, or the token) |
| `ticket.repinned` | the job, the person or the engine | both commits, and `branch` (`ticket/<n>`) when read from it |
| `chat.merged_into_ticket` | the person | `from`, `to`, `chat_head`, `kind` (`current`, `forwarded` or `merged`), `version_id` |
| `job.push_refused` | the platform | `ref`, `paths` (at most 30, each cut at 120), `count` |

A refused change is recorded on the ticket as the stick (`workflow_refused` facts), not as a fourth event
of its own.

## Not built

- A project setting to forbid the switch or to limit it to admins.
- A chat merging into its ticket's branch with the switch off.

## Built

Built (ticket 108): the three columns and a migration, the switch and its events, `Forge.OwnWorkflow`
with its applying routes, the merge guard as a read rule, the stick and unstick rules, the chat's merge into
the ticket, the push rule in `pre-receive`, the secrets baseline, the preamble and manifest texts, and the
screens (`ui.md` § The ticket, § The details, § A chat, § Creating things). **A migration and no worker
protocol bump**: the job's text travels in the spec, and an older worker only fails to grant the
permission.

## Not verified here

Nothing of it has run on a real project, with a real agent, a real worker, or a real client.

- **A real agent** adding a state or a command, taking it and having its change applied before its next
  step; whether the preamble's words are enough for one to know a change takes effect when its job ends.
- **The real hook with a real client**: `git push` of a real worker through a reverse proxy with the
  refusal's `forge: …` line read back by a real git, and the refusal of a whole run's work as a worker
  reports it. The suite's end-to-end test uses real git and a job's token against the real hook.
- **A real run through the guard**: a ticket on its own workflow reaching a merging state and waiting for a
  person on a real project, and boot's recovery with a real restart.
- **A chat's merge into a ticket on a real machine** with a real step chat open, and Accept after it.
- **The screens on a real phone**: the switch's tap target, the *own workflow* lead in the subline cut at
  375 px, the panel of the chat's merge row.
- **A kept build** after a ticket's change to the script that built it.
- **What a real merge conflict in `.forge/` looks like** to a job whose merge the push rule refuses.
