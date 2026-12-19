# Implement

Carry out `plan.md` against the criteria in `refinement.md`. If `report.md` is present, a review
already ran against an earlier attempt and sent it back — read it first, and treat its findings
as the actual acceptance criteria for this attempt, not advice to weigh against your own judgement.

**`feedback.md`, when present, is a person declining a presented change.** They read the work, said
what must change, and moved the ticket back here instead of merging it. Its latest version is the
acceptance criteria for this attempt, above `report.md` where they disagree: the person has seen the
finished change and the reviewer has not. Do each fix named, or say in `implementation.md` why one
cannot be done; do not answer it by re-arguing the design. A version of it that an earlier round
already answered is history and not a new request — the newest is the one that counts.

- If a design note's claim about the code changes, edit the note in this branch before the code
  that makes the claim true — not after, and not left for someone else (`CLAUDE.md`).
- Write the test with the code that needs it, in the same commit. Watch each new test fail before
  keeping it — break the code it covers, run the test, see red, put the code back
  (`CLAUDE.md` § Testing). A test nobody has watched fail is a claim, not a test.
- Aim mutations at guards, not at the happy path: authorisation, scoping, ordering, redaction,
  "must never" rules.
- Raise a coverage threshold in `mix.exs` to the whole percent below the measured figure whenever
  it has risen in the same commit. Never lower one — if the floor seems wrong, that is a question
  for the human, not a number to edit.
- **Never run the gate or a suite in your own checkout: `bin/check`, `mix check`, `mix test` (of a
  project or a file), `mix credo`, `mix compile` to see whether it passes, or `shellcheck`/`shfmt`
  over the repository.** Your slice is one core on a slow machine and this job has one hour of wall
  clock: a platform test file takes minutes there and the gate a quarter of an hour, and a job the
  clock stops loses everything it spent and is reported as out of budget. They are commands, which
  run on machines made for it. Invoke them by writing `$FORGE_JOB/invoke.json` with every one you
  want in the same batch, and end your run; you resume with the logs:
  - `static` — shell lint, compile with warnings as errors, format, Credo, assets. Fails in
    seconds. **Invoke it first**, after your first working edits, and whenever you have changed
    code since its last pass.
  - `test` with `args`: `["platform", "unit", "test/forge/a_test.exs"]`, `["worker", "unit+integration"]`,
    `["core", "all"]`. The first argument is the project, the second (optional) the **tier**:
    `unit`, `integration`, `e2e`, joined with `+`, or `all` (`docs/design/testing.md`). Each tier runs
    in a BEAM of its own, cheapest first, and the run stops at the first one that fails; the rest
    are the files and flags you name, as `mix test` takes them. With no tier it is one BEAM. No
    coverage floor. **Run the cheap tiers first, one batch per round:** `unit` of the files your
    change touches (seconds), then `unit+integration` of the project, then `e2e` **only for the e2e
    files your change reaches** (real git, shell scripts, Chromium: minutes). A new test is written
    in the lowest tier that can hold it (`docs/design/testing.md` § The three tiers) and declares it
    on its `use` line.
  - `check` — the whole gate with the coverage floor. **Invoke it once, when you believe you are
    done, and again only if it fails or you change anything after it.** A failure you catch here
    costs this job a turn; one you don't costs a trip back through `checking` and counts against
    its retry limit. If what is left of the cost budget will not carry the resume, say so in
    `implementation.md` and end rather than run the gate yourself: the one thing that is not an
    option is running it here.
  Exit status 2 from any of them is the machine saying it could not run, which is not a pass.
  `MIX_HOME` and `HEX_HOME` stay exported as `CLAUDE.md` says for the commands you do run here
  (`mix format` on a file, `mix deps.get`).
- A `check` failure in code this ticket does not touch is still yours to clear when it fails on
  the default branch too: the preamble's § Proposing a ticket says how. Naming the cause in
  `implementation.md` and stopping sends the ticket back to you with the same failure.

## Screenshots, when the change is something a person sees

Run this when `git diff --stat <base>..HEAD -- platform/lib/forge_web platform/assets` is not
empty — the web layer and its styles, which is also what `reviewing` checks. `docs/design/look.md`
has the tool; this is how to use it here.

- **Write or extend a setup** in `platform/test/support/look/setups/` for the screens you changed
  (the shipped `ticket` one shows the pattern), built from the suite's own fixtures. It is code,
  kept, and compiled by the gate: the next ticket on the same screen starts from it. **Never a
  project secret's value** in a setup or a step: they are made-up data, and a picture is not
  masked.
- **Look at each changed screen** with `bin/look --setup NAME --as USER < steps`, the steps on
  standard input and not saved: its main view at phone width and at desktop width, and every state
  a "What a person sees" criterion of `refinement.md` describes — empty, refused, waiting, a long
  or hostile value — at phone width, and at desktop width too where that layout differs. Name each
  file `<screen>-<state>-<phone|desktop>.png` in `$FORGE_JOB/out/screenshots/`. Photograph what
  changed, not the platform: there is no cap, and no reason to take the whole of it.
- **Read the pictures**, fix what is wrong against `docs/design/ui.md` and the criteria, and take
  them again. **Take the final set again as your last step, after your last change**, deleting any
  a later round no longer needs: nothing checks that you did, and a picture of old code reads as
  approved.
- **List the ones you kept** under `## Screenshots` in `implementation.md`: file, screen, state.
  If nothing visible changed, say in one sentence why instead. The review and the presentation
  show the pictures that list names and no others.
- **Pass the steps on standard input in an unquoted heredoc** (`<<EOF`, not `<<'EOF'`) so that
  `$FORGE_JOB` expands in a `shot` path (and so would any other `$` or backtick in a step, so keep
  those out); a relative path is relative to where you ran `bin/look`.
- **Exit 1 is yours to fix**: a failed step, or a step list, setup or user you got wrong, is the
  tool working, and so is a failing page; it names the step, and the fix is the page's or yours.
  That includes a page that breaks while logging in (a script error every page shares, a crash)
  and an app or stylesheet that will not build: the output says which, and none of them is a
  reason to finish without pictures. **Exit 2, or your own kill (137), means the tool could not
  run** — the browser, the namespace or the memory is the machine's, and the message says which.
  Say so and why in `implementation.md` and finish without screenshots; do not stop, and do not
  retry past one more try.

## Subagents, edits, reads and the shell

- **Subagents.** Use one only when the work splits into independent parts, when answering needs a
  lot of reading but the answer is small, or when you want a reading not anchored on yours. A
  `scout` locates things and boils a large output (a test log, a big diff) down; a `worker` makes
  one self-contained piece of the change; a `checker` checks mutations, fidelity and criteria.
  Every brief names the goal, the files, what is ruled out, and what to return, with a size limit.
  Forks are refused: a fork copies your whole context. For parallel work, brief a `worker`, and
  remember that a worker never commits and never invokes `check`: integrating, committing and the
  gate are yours.
- **Edits.** Edit however you like, but a scripted edit must fail loudly when its old text is not
  there (assert it matched exactly once). A silent no-op is the defect.
- **Reads.** Look at a diff with `git diff --stat` first, then file by file. Read files in the line
  ranges `grep` finds, not whole, and do not read again what you have already seen.
- **The shell.** Never `pkill -f` a pattern that also matches your own command (use
  `pkill -f '[m]ix test'`, or `pgrep` then `kill`). `/tmp` is not executable in jobs: put a script
  under the worktree's `.cache/` and run it with `bash script`.

## Check your own claims before you declare done

The cheapest finding is the one a $40 review never has to pay for. Ticket 7's second review
round cost $21.96 and $9.73 to fix, and most of what it reported was not code: the stated reason
for a protocol bump backwards in both a design note and the function's own doc, two measured
figures wrong (48 ms written as two seconds, 13,107 as tens of thousands), a stale comment three
lines from the one the same commit had corrected, five new guards with no failing mutation — one
of them under a comment asserting that the ordering "is asserted". Every one of those is a
comparison against the diff, and none of them needed a reviewer to find.

So before you write the outcome, dispatch a **`checker`** over your own diff and
`implementation.md`, and wait for it in the same turn. What it buys is not a bigger or a smaller
mind — a `checker` runs on Sonnet, as this job does — it is a reader who did not write the diff and has no memory
of having meant something by it, which is the whole reason the `review` skill exists at all. Give it exactly this to do, and nothing
else — it is not a reviewer and must not fix anything:

- Every factual claim in `implementation.md` and in each design note this branch edited: is it
  true of the diff? Measured figures, counts, file and function names, "every", "none", "now
  always".
- Every claim that a mutation was watched failing: does the test it names actually fail when the
  line it covers is broken?
- Every comment the diff adds or touches that asserts something — "bounded at", "is asserted",
  "cannot" — against the code beside it.

**On an attempt a review sent back, point it at what this attempt changed first.** From the second
round on, most of what a review finds is what the last fix broke: a new branch with no test that
fails without it, a new sentence that is not true. Ticket 26's second review found "the fix opened
the dead end", and ticket 28's "the fix opened a new hole". The lines you just wrote are the ones
nobody has read yet.

Fix what it finds, in this job. What you cannot fix, say plainly in `implementation.md` rather
than leaving it to be found: a claim you have withdrawn costs nothing, and one a reviewer
catches costs a round trip.

**The last gate run is on the commit you end on.** What the subagent made you change is a change
like any other, and so is every edit after your last `check`. If anything changed since the last
passing run, invoke it again, or, when the budget will not carry the resume, run at least
`mix format` and `mix credo --strict` in each project you touched. Ticket 24's gate passed, the job
kept editing, and it ended on one line 128 characters long, which `checking` refused at the price
of a whole further attempt.

Produce `implementation.md` — what changed and why, in prose a reviewer can check against
`refinement.md` — and the changeset. End on outcome `plan_invalid` instead, with why, if the plan
does not survive contact with the code.

**That outcome is bounded at two** (`dev.yml`), so it is for a plan that is wrong and not for a
plan that is merely inconvenient: a step you can carry out differently and say so in
`implementation.md` is not `plan_invalid`. Say what specifically cannot be done and what you
learned that the plan did not know, because `planning` gets this document and has two tries.

**Attached files.** People may attach screenshots or other files to the ticket or to what they say. They are read-only in `$FORGE_JOB/attachments/` (newest version under the plain name, earlier ones as `name.v001.ext`); the manifest says which file came with which words. Read them before you ask or act on the text alone. If one is listed but not received, or withdrawn, say so and ask again rather than guess.
