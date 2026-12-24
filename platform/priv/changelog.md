# What each forge release changed for the projects it hosts

This is written for a project hosted on forge: what its `.forge/` workflows, prompts and command
scripts may say, and what its jobs, conversations and members can use. It is not about running a
node. One section per release, newest first; the newest is the release this platform runs. 0.1.1,
the first release, is the baseline and has no section.

Each entry is marked **must change** (a project that uses the thing breaks or behaves differently
until it changes) or **may adopt** (new and optional). A project records the release it was last
brought up to in `.forge/forge-release`; `platform.md` § Upgrading to a newer forge says how an
upgrade goes.

## 0.37.0

- **must change** — a job's push that changes anything under `.forge/` is now refused by the platform, and the run's work is lost with it, unless a person has switched on the ticket's own-workflow switch (below). Before, the rule was only a line in the job's prompt. A command script or agent prompt that commits to `.forge/` from a job (a version file, a generated library) must stop, or a person must turn the switch on for that ticket. Changing `.forge/` stays a conversation's work, merged by a person. (`platform.md` § Upgrading to a newer forge)
- **may adopt** — a person may let one ticket change its own workflow. The switch is on the ticket's details, on the new-ticket form and over the API (`POST /tickets/:project/:number/workflow-edits` with `{"on": true}`, or `workflow_edits: true` when admitting; a person's token with Tickets *write* only, never a job's or a project's, and there is no MCP tool for it). While it is on, a job's push, a hand-back or a chat's merge into the ticket may change `.forge/` on `ticket/<n>`, and the ticket runs on it from its next step. A change that does not validate, leaves no state the ticket is in, or names a project secret the ticket's workflow did not already name is not applied and stops the ticket. A ticket pinned to a workflow from its own branch never merges into the default branch without a person's approval, whatever its workflow says, and that holds after the switch is turned off until it is re-pinned from the default branch. While it is on, a Re-pin and an update step read the ticket's own branch. A scheduled ticket and an accepted proposal start with it off. The ticket from the API shows `workflow_edits` and `workflow_from`. (the job and chat preambles; `workflow-grammar.md` § Pinning, § Merging, § Bringing the branch up to date; the API route is in forge's repository, `docs/design/own-workflow.md`)
- **must change** — only a project that relied on a hand-back, jump, edge, decision or *Run again* being accepted when a later job needs a document nothing has written: it is now refused, naming each document and the steps that read it. Before, the engine accepted the move and then stuck. A person or a chat writes the missing documents first, in the same turn or an earlier one; the pickers, the API's `steps[].missing` and a chat's `jumps[].missing` list the same documents. An input the workflow marks optional is never missing. (`workflow-grammar.md` § Jumping, *Required inputs*; the chat preamble)
- **may adopt** — usage is weighed by the model that spent it. A run keeps its tokens per model and each model's tokens are weighed by its class (Fable, Mythos, Opus, Sonnet or Haiku); any other model takes the common weights, and the job page and settings flag it. No written budget is rescaled, so the same budget now allows more work on Opus, Sonnet and Haiku and may allow less on Fable and Mythos; a project may adjust its budgets. Past closed runs are restated once. (`platform.md` § Tickets, states and jobs)
- **may adopt** — an upload with an oversized or over-long set of multipart part headers answers 413, and a part header with a line break answers 400, where a script that uploads attachments or files may meet them. (forge's repository, `docs/design/api-and-ui.md`)

## 0.36.0

- **may adopt** — a workflow can say how the next attempt of an agent state begins. `on_return` on a state or under `defaults`, and `start` on a transition, take `auto`, `resume`, `fresh`, `compact`, or `{ resume_below: <tokens>, otherwise: fresh | compact }`, nearest first (transition, then state, then `defaults`). Nothing writes it today, so every workflow runs on `auto`: the previous attempt's session is carried on only if it ended `converged` or `budget_exhausted`, kept a session, and was given the same instructions, and it resumes below 150k tokens of context and compacts at or above it. After an `error`, `did_not_converge` or `cancelled` it starts fresh. Before: `implementing:` with nothing. After: `implementing: { on_return: { resume_below: 150k, otherwise: compact } }`, or `{ from: reviewing, to: implementing, when: changes_requested, max: 3, start: fresh }`. A transition's `start` is refused when its target is not an agent job state, and `on_return` on a state that runs no agent or on a chat step. (`workflow-grammar.md` § How a return starts)
- **must change** — only a project that relied on an extension's run starting cold: Extend (more room for a job that ran out of budget) now carries the job's own session by *Carry on*, *Compact* or *Auto*, never *Fresh*, and a session that cannot be reopened, or a compaction that fails, ends the job `error` with `start_failed` instead of running cold on the full prompt. A script or note that expects a cold run after an extension should expect the error and have a person run the state again, which opens on *Fresh*. The same holds for any carried start. (`workflow-grammar.md` § Extending a job, § How a return starts)
- **may adopt** — a person's Run again, Extend, move, jump and hand-back each offer the choice of start, over the page, the JSON API (`start` on the act; 409 `start_nothing_to_carry`, 422 `invalid_start`) and MCP. Run again opens on *Fresh*, Extend on *Carry on*. A job's start, who chose it and why are on its page, in the ticket's Steps, in `jobs[].start` and in the ledger. A job that began on a carried start is told in its continuation prompt how the last attempt ended, and that its session was compacted when it was. (`workflow-grammar.md` § How a return starts)
- **may adopt** — a project can use the `scout`, `worker` and `checker` subagents forge's own project defines in `.claude/agents/` (a cheap locator and digester, a one-piece editor and a checker, with the model and effort fixed in their frontmatter) to keep a job's spend down, and can refuse forked subagents, which copy the job's whole context into the child, with a `PreToolUse` hook. These are forge's own files; a project copies them if it wants them. (in forge's repository: `.claude/agents/`, `.claude/hooks/no-fork.sh`)
- **may adopt** — a Claude Code run's output tokens, and so its spend against a cap or a credential's window, are now counted from each result and not from placeholders on the stream, so they are higher than before for every run since 0.20.0, and past closed runs are restated. A budget set in tokens against old figures may now stop a job sooner. (`platform.md` § Tickets, states and jobs)

## 0.35.0

- **must change** — a job and a conversation no longer have `$FORGE_JOB/archive/`; forge's MCP server, `forge`, replaces it. A prompt, command script or note that reads `archive/index.md`, `archive/jobs.tsv` or `archive/<n>/<file>` must use the server's tools instead: `list_documents` and `read_document` for a ticket's documents and files in every version, `read_page` for a ticket page's data (it replaces `archive/<n>/<name>@data.json`), `list_jobs` for the ledger and `search_documents` for text across documents. Before: `cat $FORGE_JOB/archive/34/plan.md`. After: `read_document` for ticket 34's `plan.md`. A document that links another ticket's file still writes `archive/<n>/<name>@<version>`; that is a way of naming a file in Markdown, not a folder. Every agent job and conversation is handed the server (`$FORGE_MCP_URL`) with a read-only token for its own project, and a Windows job is handed it too. (`platform.md` § Referring to artifacts from Markdown)
- **may adopt** — an agent can ask for more than its own project, read only, with the `request_access` tool and a reason. Asking ends the run, which resumes on the same session once a person has decided, and is told what they said. A person may also grant more unasked, and a project admin may grant git admin so a job can move the default branch. A grant is the granter's own authority lent to that one job and ends with it. The manifest says what a job holds. (the job and chat preambles; `platform.md` § Ticket proposals for the server)
- **may adopt** — the files of a ticket done or cancelled 30 days ago (or of a project chat that has ended) are packed, and its binary files and builds removed. A read of a packed file answers 409 `packed` and of a removed one 410 `removed`; a person, the API or the MCP server's unpack puts the text back for seven days. A script that reads an old ticket's files should expect both answers. A done release ticket keeps its release files.
- **may adopt** — text the platform hands a job from the repository (the `changeset` diff, commit subjects, a state's prompt) shows each run of bytes that is not UTF-8, and each NUL, as U+FFFD. The files in the checkout are as committed. (`workflow-grammar.md` § Semantics, `platform.md` § Tickets, states and jobs)

## 0.34.0

- **may adopt** — a job or command can name the operating system it needs. `os` is `linux` or `windows`, valid on a job state, a command and under `defaults`, and resolves nearest first (the command's, then the invoking state's, then `defaults`). Nothing names it today, so every existing workflow stays `linux`. Before and after: `build-vb: { run: .forge/commands/build-vb.sh }` becomes `build-vb: { run: .forge/commands/build-vb.ps1, os: windows }`, or `os: windows` on an agent state. A Windows job runs only on a permanent Windows worker the project has been given; with none, the job is not placed on a Linux machine and the platform states the reason. Three refusals are made when the workflow is read: a value other than `linux` or `windows`, an `env` on anything that resolves to Windows (there is no Nix there), and `harness: codex` on a state that resolves to Windows (Claude Code only). A script is started by its extension, a Windows job has no memory ceiling and no `archive/`, and its preamble says so. (`workflow-grammar.md` § Operating system)

## 0.33.0

Nothing for projects in this release.

## 0.32.0

Nothing for projects in this release.

## 0.31.1

Nothing for projects in this release.

## 0.31.0

Nothing for projects in this release.

## 0.30.0

- **may adopt** — tokens are now one kind, owned by a person or by a project, with a reach (every project, chosen projects, the one project, or chosen tickets), seven API areas each *none*, *read* or *write* (Tickets, Decisions, Documents, Pages, Build copies, Milestones, Schedules), a git access level, a name and an optional expiry. A token is never changed after issue: to change what it may do, revoke it and issue another. A project's admins issue a project's tokens on project settings; a person issues their own. Anything that moves a ticket to another step (`transition`, or a hand-back to a step other than where the ticket rests) needs Decisions *write*, so a script that files tickets can be kept from approving. A request outside a token's reach answers 404, and one lacking an area answers 403. A token held before this release was converted and keeps what it could do, so nothing needs changing; a script that wants less may use a narrower new token. No token reaches settings, members, secrets, mirrors, credentials, workers, conversations or other tokens. A job's own token is not one of these and never opens the API. (The routes are in forge's repository, `docs/design/tokens.md`; `platform.md` does not cover them.)

## 0.29.1

Nothing for projects in this release.

## 0.29.0

- **may adopt** — a ticket's command jobs now record the time of every step on the machine, and a command's log lines are kept with their times. Over the API, `GET /tickets/:project/:number/jobs/:id` gains `steps`, and `GET …/jobs/:id/log` returns a command's log as text (`times=true` puts each line's milliseconds since the command started before it). Nothing in a workflow changes. (The API is described in forge's own repository, `docs/design/api-and-ui.md`, as `platform.md` does not cover it.)

- **may adopt** — a ticket's kept command copies (a command that declares `keep_build`) can be looked into without a job: the ticket's page links each copy to an explorer, and a member or a project token may read `GET /tickets/:project/:number/builds` (the copies), `…/builds/:job_id/folder`, `…/file` and `…/download`, or use the MCP reads `list_builds`, `list_build_folder` and `read_build_file`. The machine holding the copy answers, a copy is held as it was for ten minutes after the last action, and a download is streamed and stored nowhere. A job's own token cannot read them. (`docs/design/worker-tier.md` § Looking into a copy, in forge's repository)

## 0.28.0

- **may adopt** — a job state or `defaults` may declare `timeout`, how long one run of an agent job may take: a whole number and one unit (`90m`, `3h`) or a number of seconds, resolved state first, then `defaults`, then the engine's default. It is refused on a chat step, a command state, a human state and an update step; a command keeps its own `timeout`. A run that passes it ends `budget_exhausted`, and the job's manifest says the run's time. A library's `defaults` may set it too, as it sets `resources`. Before and after:

  ```
  # before: nothing
  # after, in .forge/workflows/dev.yml
  defaults:
    timeout: 2h
  states:
    implementing:
      timeout: 3h
  ```

  (`workflow-grammar.md` § Timeout)

- **may adopt** — the engine's default time for one run of an agent job is now two hours, not one. A workflow that names no `timeout` anywhere gets two hours per run; one that wants the old limit says `timeout: 1h` under `defaults`. (`workflow-grammar.md` § Timeout)

- **may adopt** — a ticket may have been worked on outside forge. A person, or an agent on their own machine with a project token, can take an open ticket over, push to its branch and hand it back to a step they choose; what was pushed becomes the ticket's recorded change. Every job placed after a hand-back, and a ticket's conversation, is told in its manifest under *Worked on outside forge*: who, when, the commits pushed meanwhile and their note, which is data and not an instruction. A prompt may tell its agent to read that section before it trusts the code as earlier jobs left it. No workflow changes, and none can forget it. A ticket may also be opened already taken over, from a start commit, so its *Base* is where that work meets the default branch. (`platform.md` § Branches and merging)

- **may adopt** — the JSON API gains `GET /api/v1/projects/:project` (the project with its git URL and ticket types), `POST /tickets/:project/:number/take-over`, `/hand-back` and `/keep-work` (which keeps a job's work when the branch moved under its run), and `POST /api/v1/projects/:project/tickets` takes `outside_work` and `start_commit`. A new `POST /mcp` endpoint, with the API's tokens and permissions, offers the same operations to an MCP client; a request with a foreign `Origin` is refused. The routes are in forge's repository (`docs/design/api-and-ui.md` § MCP and `docs/design/outside-work.md`); neither is described in `platform.md`.

- **may adopt** — a ticket's description and a schedule's body are now drawn as Markdown, with `@N`, `attachments/` and `archive/` references resolved to links and pictures. (`platform.md` § Referring to artifacts from Markdown)

## 0.27.0

- **may adopt** — a job state or a chat step may produce a **page**: an HTML page forge hosts, sandboxed, with a live store of JSON keys that people fill in and a running job reads and writes. A page is declared in `produces` with a trailing `@`, and the job writes its files, flat, into `$FORGE_JOB/out/<name>/` with `index.html` as the entry. A declared page the job did not write ends the job `error`, which `optional: [form]` excuses. A page is never an input and is never approved, and a command produces none. Before and after:

  ```
  # before: nothing
  # after, in a job state of .forge/workflows/dev.yml
  produces: [form@]
  optional: [form]        # only if the job may finish without it
  ```

  (`workflow-grammar.md` § Semantics, § Validation; `platform.md` § Pages)

- **may adopt** — a human state may say `opens: form`, naming one page: while the ticket rests there its queue item and page lead with a link to open it. The page must be produced by some state; `opens` is refused on any other kind of state. (`workflow-grammar.md` § Semantics)

- **may adopt** — a chat writes a page the same way, as an undeclared directory in `out/` holding `index.html`; a chat step may also declare pages. The chat preamble says how, including the store a chat reads and writes live with `$FORGE_PAGES_URL` and `$FORGE_GIT_TOKEN`. A page's script reaches nothing outside forge, and nothing in a page or its store is masked for secrets. (`platform.md` § Pages)

- **may adopt** — a command may declare `keep_build` (a non-empty list of exit statuses, written as numbers from 0 to 255) and `warm_start` (`true` or `false`, `true` when absent). A command that exits on its own with a listed status leaves its tree as a copy of its own on that machine, and the ticket's next command starts from it instead of a cold checkout; `warm_start: false` opts a command out. The copy is never shared with another ticket, an agent job or a conversation, and a person can clear it from the ticket page or over the API. Neither key is accepted on a state or under `defaults`. Before and after:

  ```
  # before
  commands:
    build:
      run: .forge/commands/build.sh
      timeout: 20m
  # after
  commands:
    build:
      run: .forge/commands/build.sh
      timeout: 20m
      keep_build: [0, 1]
  ```

  (`workflow-grammar.md` § Commands)

## 0.26.0

- **may adopt** — in a chat, a message sent while the agent is working now always waits for the turn to end; sending is never an interrupt. The oldest queued message carries an **Interrupt** button, which stops the turn, keeps the partial reply and then sends everything queued. If the agent has already taken that message, the tap stops nothing. Messages queued together reach the agent as one message, their texts joined by a blank line, so a prompt need not expect several turns. A **Stop** keeps what is queued and sends it next. Nothing in a workflow changes. (`platform.md` § Conversations)

- **may adopt** — a chat message, or a chat's opening, may be files alone. The agent's copy of such a message is only the line naming the files, with no words before it, so a prompt that reads a chat's messages should not expect text beside each file. (`platform.md` § Files people attach)

## 0.25.0

- **may adopt** — a workflow file may declare `schedules:`, a list of tickets of its own type admitted on a clock. Each entry has `name`, `cron` (five fields, read in UTC; no `@weekly`), `title` and `body`, all required. A schedule is off until a project admin switches it on from the project page, and then admits an ordinary ticket in that admin's name; one ticket however many times were missed. It is refused in the release type's file and in a library. Before and after:

  ```
  # before: nothing
  # after, in .forge/workflows/dev.yml
  schedules:
    - name: weekly-cleanup
      cron: "0 6 * * MON"
      title: Weekly cleanup
      body: Tidy what the last week left behind.
  ```

  Also over the API: `GET /api/v1/projects/:project/schedules`, and `POST …/schedules/on`, `…/off` (a project admin's) and `…/dismiss`. (`workflow-grammar.md` § Schedules; `platform.md` § Proposing a ticket)

- **must change** — `attachments`, and every name beginning `attachments/`, is now reserved. A workflow that produces, consumes as an input or names as a group an artifact called `attachments` or `attachments/…` is refused when the file is read. Rename it, for example `attachments` to `evidence`. A job does not declare the pool as an input: it is handed anyway. (`workflow-grammar.md` § Semantics, Inputs; `platform.md` § Files people attach)

- **may adopt** — people can attach files (screenshots, recordings, anything) to a ticket, a chat message, an answer or a note. Every run on the ticket, and each turn of a chat, finds them read-only in `$FORGE_JOB/attachments/`, the newest version of a name under the plain name and earlier ones as `shot.v001.png`. The manifest says which file came with which words. A document may show one with `![x](attachments/shot.png)`. A file may be listed as attached but not received, or withdrawn later; say so and ask again rather than guess. Prompts that read a ticket's evidence may now point at the folder. (`platform.md` § Files people attach)

- **may adopt** — hosted repositories now accept Git LFS, with the same tokens as git. Large files can be kept in LFS in a project's repository, and the worker checks out and pushes with it. A pushed branch that names an LFS object forge does not hold is refused, so push the objects with the branch. Nothing in a workflow changes.

- **may adopt** — a held ticket's questions, approvals and stuck flags no longer count in the queue or push to a phone; they sit in a quiet *On hold* group until the ticket is released. Nothing in a workflow changes.

## 0.24.0

- **may adopt** — a workflow state may declare `on_enter: update`, a step the platform runs itself with no job: it merges the default branch into the ticket's branch (or moves it forward, or leaves it when already current), re-pins the ticket's workflow at the commit it brought the code up to, moves the ticket's base, and takes the state's one edge out. `on_conflict` names the state a conflict goes to, a job or a human state. Before and after:

  ```
  # before
  transitions:
    - { from: implementing, to: checking }
  # after
  states:
    refresh:
      on_enter: update
      on_conflict: resolving
  transitions:
    - { from: implementing, to: refresh }
    - { from: refresh, to: checking }
  ```

  The step has no prompt, no `produces`, and exactly one edge out with no `when` or `approve`. An edge out of it into a merging state needs an approval of the changeset on record. Nothing is required of a project that does not use it. (`workflow-grammar.md` § Bringing the branch up to date)

- **must change** — where a workflow routes a merge conflict to a job state that rebases and then goes straight on to a merging state (an edge out of an integrating state, with no `approve`), that edge now always waits for a person to approve the changeset, whether or not the workflow lists it. A rebase no longer merges a ticket nobody approved. A workflow that relied on the old behaviour has to expect a decision at that point; the edge itself needs no change. (`workflow-grammar.md` § Merging)

- **may adopt** — a person may move a ticket to any state of its workflow, by a jump, from the ticket page, over the API (`POST /tickets/:project/:number/transition`) or through a ticket chat's `transition.json`. A target that a declared edge reaches is still taken by that edge with its approvals and `max`. Any other target is a jump: it records no approval (except the changeset's, into a merging state), counts against no `max`, and is refused when the target's job would start without a required input. A done ticket may be reopened by one. A chat that repairs a ticket may therefore name any state, not only those a transition reaches. (`workflow-grammar.md` § Jumping; the chat preamble § Moving the ticket)

- **may adopt** — a person may extend an agent job that ran out of tokens or turns (`budget_exhausted`), on the same job and session with more room and a note the run reads first, or run its state again with a note, and may raise the ticket's cap in the same step. Over the API: `POST /tickets/:project/:number/jobs/:job_id/extend`, and `retry` takes an optional note. No workflow edge is involved and no `max` counts either. (`workflow-grammar.md` § Extending a job)

- **may adopt** — a job's manifest names the ticket's *Base*, and a branch may hold a merge of the default branch the platform wrote. `git diff <base>..HEAD` is the ticket's own change. A job that diffed against the default branch, or assumed every commit on the branch was an agent's, should diff against the base. (`platform.md` § Branches and merging)

- **may adopt** — a read of `$FORGE_JOB/archive/` now waits out a busy platform for up to 30 seconds instead of failing: *Connection timed out* means it already waited, and *Input/output error* means the file arrived damaged, so a retry may not help. A prompt or script that retried on the old error can drop it. (the job preamble § Where things are)

## 0.23.0

- **may adopt** — a member may put an open ticket on hold, of any type, and release it later. While it is held the platform takes no step on it by itself: no job or command goes to a machine, no transition is taken on the engine's own authority, and no chat step opens a conversation. A person's own moves still work. A run already going finishes and its transition waits for the release. A ticket that never started is re-pinned to the default branch's head on release, and the release is refused whole when its workflow file is gone, does not parse, or has no state of the ticket's name. No job or conversation can hold, release or stop a ticket, so nothing in `.forge/` changes. (workflow-grammar.md § Holding a ticket)

- **may adopt** — tickets can be grouped into ordered milestones, one of them current, and ordered within the list. A milestone is created on the project page's Milestones view or over the API, and a ticket is put in one on admission or afterwards. Nothing in a workflow names them. The project's API gains `/projects/:project/milestones` and, per ticket, `hold`, `release`, `stop`, `title`, `milestone` and `move`. (the project page's Milestones view; the routes are in forge's repository, `docs/design/api-and-ui.md`)

- **must change** — admitting a ticket, and accepting a proposal, must now say whether the ticket starts or is held. A project that admits tickets over the API, a script, or `mix forge.admit` has to name one, or the request is refused. Before and after:

  ```
  # before
  POST /projects/:name/tickets  {"title": "…", "body": "…"}
  mix forge.admit PROJECT TITLE
  # after
  POST /projects/:name/tickets  {"title": "…", "body": "…", "on_hold": false}
  mix forge.admit PROJECT TITLE --start      # or --hold
  ```

  `on_hold` is `true` or `false`, and a request naming neither is refused with 422 `start_or_hold`. A project that only admits tickets from the pages is not affected. `milestone_id` is optional. (forge's repository, `docs/design/api-and-ui.md`)

- **may adopt** — a conversation that lost its machine is carried on by sending it the next message, with its session kept. The separate reopen action is gone. A step's conversation can no longer be ended by hand: it ends with Accept or when the step is cancelled. A ticket returning to a chat step over a backward edge still opens a new conversation, and that is the only new visit. (workflow-grammar.md § Chat steps)

- **may adopt** — a stuck ticket's transition that approves or merges is no longer taken from the queue: it is taken on the ticket's page, where what it approves is on screen, and the queue links to it. Any other declared transition is still picked from the queue. (workflow-grammar.md § Transitions)

- **may adopt** — a Codex job on a worker whose Codex install is missing its tool host is no longer handed out, and a Codex turn that warns tool use is unavailable ends as an error rather than a finished turn. A project running states with `harness: codex` should expect such a job to wait for a healthy worker. (workflow-grammar.md § Semantics, Harness)

## 0.22.0

- **may adopt** — a job whose check also fails on the project's default branch now treats fixing it as its own ticket's work, rather than proposing it and stopping: the smallest fix, never a deleted, skipped or weakened test or a lowered threshold, and recorded in the job's document. A fix that is more than small is proposed, and the job says the check did not pass. A project whose own prompts forbid touching code outside the ticket's change should say whether that rule gives way here. (the job preamble, which is the prompt a job is given, § Proposing a ticket)

## 0.21.0

Nothing for projects in this release.

## 0.20.0

- **must change** — budgets are counted in weighted tokens, not dollars. Replace `cost:` in every `budget` with `tokens:` and `limits.ticket_cost` with `limits.ticket_tokens`. A figure is an integer or a number with `k` or `M` (`800k`, `4M`, `84.2M`); the old dollar figures convert at 200k tokens a dollar, so `cost: 4.00` was `tokens: 800k`. Admitting a ticket on a workflow that still names either old key is refused, naming the replacement; a ticket already admitted keeps running on the converted figure. Giving both keys at once is an error. Before and after:

  ```yaml
  # before
  budget: { turns: 80, cost: 4.00 }
  limits:
    ticket_cost: 25.00
  # after
  budget: { turns: 80, tokens: 800k }
  limits:
    ticket_tokens: 5M
  ```

  (workflow-grammar.md § Semantics, Budget)

- **may adopt** — run a state on Codex CLI with `harness: codex` on it (`claude_code` is the other value and the default). A job's harness is its state's, else the project's setting, else Claude Code, so a workflow naming none behaves as before. `model` and `effort` apply to the job's harness, and a project holds a model and an effort for each harness. `turns` bounds a Claude Code run and not a Codex run; `tokens` bounds both. A conversation can also be opened on Codex. Codex needs a Codex credential in the project's pool (a ChatGPT login, a Codex access token or an API key). Nothing of the Codex side has yet run against OpenAI. (workflow-grammar.md § Semantics, Harness)

- **may adopt** — every job and conversation is handed this changelog as `$FORGE_JOB/platform/changelog.md`, and a project records the release it was last brought up to in `.forge/forge-release`, a version and a newline (`0.20.0`). The project page reads that file and says whether the project is current, behind, newer or not recorded; with no file it counts as 0.1.1. Ask a conversation to bring the project up to the latest forge release and it works through the sections after the recorded one. (platform.md § Upgrading to a newer forge)

- **may adopt** — a release workflow (`release: true`) gets a record and a tag when a release ticket ends `done`: the platform keeps a record, and tags the merge's commit `v<version>` when the release has a version. The record lists the files of the groups named in `release_files: [name/*, ...]`, the text of the document named in `release_notes: <document>` (also the tag's message), and the `links:` (`[{label, url}]`) in the front matter of the documents the release's jobs wrote. The project has a Releases page listing them. Both keys are refused without `release: true`; `release_files` entries must be groups some state or command produces, and `release_notes` a plain document a non-chat job state produces. (workflow-grammar.md § Release keys, platform.md § Releases)

## 0.19.0

- **may adopt** — Markdown a job or conversation writes can show and link the ticket's artifacts by relative path: `![the queue](screenshots/queue.png)` draws a raster image (`.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.avif`; never `.svg`) and `[the plan](plan.md)` links a document. A bare name is the version current when the text was written, `name@N` is exactly version N, `name@latest` follows the newest, and another ticket's artifacts are `archive/<n>/name`. The names must match exactly; one that does not resolve is drawn as a muted note and never fetched. It works in presentations, documents and conversation messages (a project chat links its own documents but draws no pictures), so a presenting prompt can show the screenshots a ticket produced. (platform.md § Referring to artifacts from Markdown)

## 0.18.0

Nothing for projects in this release.

## 0.17.0

- **may adopt** — make a state a conversation with `chat: true`. Entering it opens a conversation on the ticket and the ticket waits for a person; the person's Accept ends the step, and when the edge Accept takes has `approve`, Accept is that approval, pinned to the version they were shown. A chat step takes `prompt`, `inputs`, `produces` (documents only), `outcomes`, `env`, `model`, `effort`, `resources`, `secrets`, and is refused with `budget`, `may_invoke`, `exit`, `changeset`, `commit-message`, a group of files, or an `optional` naming its outcome. Its spend is added to the ticket's cost and counted by `limits.ticket_cost` for later jobs but never stops it, so raise the cap by the allowance you give the conversation. Edges on engine outcomes from a chat step never fire, so drop them. forge's `refining` went from a one-shot job to a conversation that grills the person, on opus. Before and after:

  ```yaml
  # before
  refining:
    prompt: agents/refine.md
    env: default
    model: sonnet
    effort: high
    inputs: [ticket]
    produces: [refinement.md]
    budget: { turns: 60, cost: 3.00 }
  # transitions
  - { from: refining, to: planning,  approve: [refinement.md] }
  - { from: refining, to: refining,  when: budget_exhausted, max: 1 }
  - { from: refining, to: refining,  when: did_not_converge, max: 1 }

  # after
  refining:
    chat: true
    prompt: agents/refine.md
    env: default
    model: opus
    effort: high
    inputs: [ticket]
    produces: [refinement.md]
  # transitions
  - { from: refining, to: planning,  approve: [refinement.md] }
  ```

  The prompt has to be written for a person present (ask, one question at a time, keep `refinement.md` current as you go) rather than for a job that restates the ticket. (workflow-grammar.md § Chat steps)

- **may adopt** — put approved merges through the merge queue by adding `queue: true` to every edge into a merging state (one with `on_enter: merge`). Approving such an edge records the approval and queues the ticket; a per-project runner then merges one ticket at a time, checks the front against the default branch, and sends a conflict down `on_conflict` while keeping its place. While a ticket is queued no other transition may be taken. A workflow with no `queue` key merges at once as before. `queue` on an edge to a state that does not merge, or on an edge out of a chat step, is refused. `approve` is optional on a queueing edge. Before and after:

  ```yaml
  # before
  - { from: review_ready, to: merged, approve: [changeset] }
  # after
  - { from: review_ready, to: merged, approve: [changeset], queue: true }
  ```

  (workflow-grammar.md § The merge queue)

- **may adopt** — give the `on_conflict` state two outcomes so that a mechanical conflict resolution goes back into the queue and anything else gets a fresh review. forge renamed its `integrating` state `rebasing` (the name is yours: nothing in the platform reads it; a ticket pinned earlier keeps the old name) and made it end on `done` or `needs_review`. `done` goes straight to the merging state with `queue: true` and merges with no second approval; `needs_review` goes back through `checking`, review and presentation to a fresh approval. Because the state now runs the gate itself, give it `may_invoke: { check: ... }`; and because the review and presentation of a rebased ticket read what the rebase did, add the new optional document to their `inputs`. A `done` edge skips a person, so the prompt must say when `done` is allowed (forge: only when the engine sent the ticket there, every resolution is mechanical, the gate passes and nothing else changed); the platform does not enforce it. Before and after:

  ```yaml
  # before
  merged: { on_enter: merge, on_conflict: integrating }
  integrating:
    prompt: agents/integrate.md
    produces: [integration.md, changeset]
  # transitions
  - { from: integrating, to: checking }

  # after
  merged: { on_enter: merge, on_conflict: rebasing }
  rebasing:
    prompt: agents/rebase.md
    may_invoke:
      check: { max: 3 }
    produces: [rebase.md, changeset]
    outcomes: [done, needs_review]
  # transitions
  - { from: rebasing, to: merged,   queue: true }
  - { from: rebasing, to: checking, when: needs_review }
  # and in reviewing and presenting
  inputs: [refinement.md, plan.md, implementation.md, report.md, rebase.md, changeset]
  ```

  The platform bounds the engine's conflict loop at three rebases in a row, so account for three of them in `limits.ticket_cost`. (workflow-grammar.md § The merge queue)

- **may adopt** — declare a workflow the project's release with a top-level `release: true` in one file under `.forge/workflows/`. A project admin then starts a release from the project page with an optional note (its `ticket` input), the type is left out of the new-ticket form, the ticket is titled "Release in progress" until a document of the ticket whose front matter carries `version: X.Y.Z` renames it, and it concludes by itself when its last edge has no `approve`. `release: true` is refused in `.forge/workflow.yml` and in a library; two type files setting it means the project has no release. forge's release workflow approves `release-notes.md` once, merges a good publish through the queue with no second approval, and sends a half-done publish to a human state through an outcome the workflow declares itself:

  ```yaml
  release: true
  # publishing
  outcomes: [done, snapshot_failed]
  # transitions
  - { from: refining,   to: publishing, approve: [release-notes.md] }
  - { from: publishing, to: merged,        queue: true }
  - { from: publishing, to: release_ready, when: snapshot_failed }
  - { from: release_ready, to: merged,     approve: [changeset], queue: true }
  ```

  (workflow-grammar.md § Location; platform.md § Releases)

- **may adopt** — every job and conversation has a read-only archive of the project's past at `$FORGE_JOB/archive/`: `index.md` with a line per ticket, `jobs.tsv` with one per job that ran, and each ticket's folder holding every version of every document and file (`plan.md` is the latest, `plan.v001.md` the first). It is fetched when opened and is live, not pinned: cite a version. The backlog's numbered files hold only a ticket's body, so a prompt that wants earlier tickets' documents should point at the archive; forge's refinement uses it to find earlier related work. (platform.md § Ticket proposals; the archive is described in preamble.md and chat-preamble.md)

- **may adopt** — a project can mint per-project tokens (named, with an API access level and a git access level) for the REST API under `/api/v1`: list and read tickets, events, reviews, jobs and artifacts, create tickets, edit a document, answer, approve, transition, retry, cancel, restore and decide proposals. Tokens are issued on project settings. A token a job holds is refused by the API. This is not described in `workflow-grammar.md` or `platform.md`; the detail is in `docs/design/api-and-ui.md` in forge's repository.

## 0.16.0

- **must change** — a workflow with a state that merges (`on_enter: merge`) must now have a job state that produces a plain document `commit-message`, the text of the merge commit, used exactly as written. Without one the file is refused, and a ticket reaching the merge without a version of it sticks in the merging state. It may not be `optional`, `commit-message/*` or `commit-message!`, a transition's `approve` may not name it, and in a state with outcomes other than `done` it may not come first in `produces` (the outcome document must). The text is a summary line, a blank line, then a body; no front matter and no trailers; the state's prompt has to ask for it.
  ```yaml
  # before
  presenting:
    produces: [presentation.md!]
  # after
  presenting:
    produces: [presentation.md!, commit-message]
  ```
  A conversation with a branch likewise writes its own `commit-message` document, or its page offers no merge. (`workflow-grammar.md` § Merging and § Validation; `platform.md`)
- **may adopt** — a job state may declare `effort` (for Claude Code `low`, `medium`, `high`, `xhigh` or `max`) beside `model`: `effort: high`. It falls back to the project's setting, then the machine's; the value is any non-empty string, not checked by the platform. It is refused on command and human states, as `model` is. (`workflow-grammar.md` § Semantics, the paragraph on Effort)

## 0.15.0

Nothing for projects in this release.

## 0.14.0

- **may adopt** — a name ending `!` in a job state's `produces` is a presentation: prose composed
  for the person deciding on the merge, shown view-only with no approval. Write
  `produces: [presentation.md!]`; the job writes `presentation.md` to `$FORGE_JOB/out/`. It cannot
  be an input, cannot be approved, and only a job state may declare one. (`workflow-grammar.md` § Semantics)
- **may adopt** — a job state may declare `optional: [name, ...]`, listing produced documents it
  may finish without writing. Names are the plain artifact names (`optional: [presentation.md]`
  for `produces: [presentation.md!]`); `changeset` and groups of files cannot be optional, and a
  state that declares outcomes other than `done` may not make its outcome document optional. A
  command or human state may not carry `optional`. Without the key every produced document is still
  required and a missing one ends the job in `error`. A document so excused counts as an optional
  input downstream. (`workflow-grammar.md` § Semantics and § Validation)
- **must change** — while a transition is waiting for approval, no other transition from the state
  can be taken; the pending decision has to be approved or rejected first. A project that moved a
  ticket by an API call or a chat while a decision was pending now gets a refusal.
  (`workflow-grammar.md` § Semantics)
- **may adopt** — a conversation on a ticket can move it: it writes `$FORGE_JOB/transition.json`
  with `{"to": "<state>", "comment": "..."}` to take a transition out of the current state, or
  `{"decision": "approved"|"rejected"}` to decide the pending one. The file is read once at the end
  of the turn, and the platform reports nothing back, so the chat must say what it asked for. A
  state reached by two transitions cannot be asked for. (`chat-preamble.md` § Moving the ticket)

## 0.13.0

- **must change** — a job state that does not declare `changeset` in `produces` now has a scratch
  worktree: nothing in it is committed or pushed, whatever the job left in the tree. Before, its
  edits could reach the ticket branch. A state whose prompt tells the agent to edit files and
  commit them must add `changeset` to `produces`; a state that only writes documents needs
  nothing, but its prompt must not promise that code changes survive. A conversation is
  unaffected: it declares no outputs and commits every turn to its own branch. Commands a
  `may_invoke` state asks for run against the branch as the job found it, without its edits, unless
  the state declares `changeset`. (`platform.md` § Tickets, states and jobs and § Branches and merging)
- **may adopt** — the project's repository can be browsed read-only on the project's pages
  (`/projects/<name>/repo`, and `/projects/<name>/repo/commits/<sha>` for one commit). (forge's
  repository, `docs/design/ui.md` § The project's repository)

## 0.12.2

Nothing for projects in this release.

## 0.12.1

Nothing for projects in this release.

## 0.12.0

Nothing for projects in this release.

## 0.11.0

- **must change** — only for a project that already has `.forge/workflows/<name>.yml` files next to
  a `.forge/workflow.yml`: the two forms together are now an error and nothing is admitted until
  one is removed. Keep the single file, or move it into `.forge/workflows/<type>.yml`.
  (workflow-grammar.md § Location)
- **must change** — jobs and conversations are told not to edit anything under `.forge/` (the
  workflows, imported libraries, prompts and command scripts alike), where before only
  `workflow.yml`, `agents/` and `commands/` were named. Changes to `.forge/` belong in a
  conversation. (preamble.md)
- **may adopt** — `on_conflict: <state>` on the merging state (`on_enter: merge`) routes a merge
  conflict to a job state (an "integrating" job that also sees the default branch) or to a human
  state, instead of refusing the approval. The target must have a transition out and be the `to`
  of no transition. Every merge now merges the `changeset` version its transition named, so an
  approval never merges a later version. After an integration the workflow decides: back to an
  approval step, or straight to the merging state. (workflow-grammar.md § Merging)
  ```yaml
  states:
    merged: { on_enter: merge, on_conflict: integrating }
  ```
- **may adopt** — ticket types: one complete workflow per kind of work in
  `.forge/workflows/<type>.yml`, chosen by a person when a ticket is admitted and kept for its
  life; `description:` says what each is for. A workflow may `import` libraries (files under
  `.forge/`, outside `workflows/`) holding `commands`, `defaults` and state templates, used with
  `extends: <template>`. A proposal may suggest a type with `type: bug` front matter above its H1
  when `tickets/index.md` lists types. A single `.forge/workflow.yml` still means no types.
  (workflow-grammar.md § Location, § Imports; platform.md, on ticket types)
- **may adopt** — project secrets: a job state or a command lists the ones it receives with
  `secrets: [NAME]` (names match `^[A-Z][A-Z0-9_]{0,63}$`, none reserved); they reach the job in its
  environment, are masked in what it uploads, and a conversation's are picked by the person opening
  it. Not allowed on command states, human states or `defaults`; a job naming a secret the project
  has not set waits until an admin sets it. (workflow-grammar.md § Secrets; platform.md § Secrets)

## 0.10.0

Nothing for projects in this release.

## 0.9.1

Nothing for projects in this release.

## 0.9.0

Nothing for projects in this release.

## 0.8.1

Nothing for projects in this release.

## 0.8.0

Nothing for projects in this release.

## 0.7.0

- **must change** — a `memory` under `resources` (on a state, a command, or under `defaults`) of less than 512 MiB is now refused ("must be at least 512MiB, the least a job can run in"). Raise any smaller figure. (`workflow-grammar.md` § Resources)
- **may adopt** — a job runs under a hard memory ceiling named by `$FORGE_MEMORY_MAX`, and every agent is told that exit status 137 usually means it was hit and to rerun with less parallelism. A command script can read the variable to size its own parallelism. (the job preamble, which is the prompt a job is given)

## 0.6.0

- **must change** — the shape of a `question` block changed. Options are no longer bare strings with a sibling `default`; each is a mapping with a `label` (at most 40 characters), a `detail` (a sentence, at most 140) and optionally `recommended: true` on at most one. `text` is at most 200 characters, and `key` must be unique within a document. A block with the old shape, or with a `default` key, is sent back to the job. Update any prompt under `.forge/agents/` that shows an example. For a non-blocking question, write the `assumption` as the option's `label` exactly. (`platform.md` § Questions; the full format is in `preamble.md`, in forge's repository)
```yaml
# before
options: [local-file, sqlite]
default: sqlite
# after
options:
  - label: "SQLite database"
    detail: "The scores already live there."
    recommended: true
  - label: "Local file"
    detail: "Simple, but another thing to back up."
```
- **may adopt** — a command's log, the name in its `produces` (not a group), can be listed in the `inputs` of a later state. It is always optional and inlined cut to its two ends. The job a failed command state sends the ticket to is handed that state's statuses and logs under "How you got here" whether or not it names them. (`workflow-grammar.md` § Semantics)
- **may adopt** — command scripts now start in the checkout, which `$FORGE_CHECKOUT` also names; `$FORGE_OUT` is where groups of files go and `HOME` is empty and never kept. The script runs from a pinned copy outside the checkout, so one that finds the repository with `cd "$(dirname "$0")/../.."` leaves it: use the working directory or `$FORGE_CHECKOUT`, and keep tool caches inside the checkout, ignored by git. (`workflow-grammar.md` § Commands)
- **may adopt** — a ticket's workflow, prompts and scripts stay pinned at admission, and a member can now re-pin a ticket to the default branch's head (refused while a job is live or an approval is pending), which is how a fix to a command script reaches a ticket that is failing on it. A proposal file is named for what it proposes; the platform adds the `proposal-` prefix, so do not write it. (`workflow-grammar.md` § Pinning)

## 0.5.0

- **may adopt** — in a prompt that teaches an agent to ask questions, show `text`, `anchor` and `assumption` in double quotes (an unquoted `: ` inside ends the document with `invalid documents`). A number or boolean in `text` is now read as the text it was written as. A job whose outputs the platform cannot accept (missing, undeclared, unparseable, an outcome the state does not allow) is now resumed twice with what is wrong before it is reported as `error`. (`platform.md` § Artifacts and versions; the question format is in `preamble.md`, in forge's repository)
- **may adopt** — members can run a ticket's current state again (a job or command state with nothing live in it, after a failure or a success) and cancel a ticket. A cancelled ticket is hidden everywhere, including the backlog every job reads, and its page offers Restore, which makes it stuck in the state it was in. Neither takes a transition, so no `max` counts a retry. (`workflow-grammar.md` § Semantics)
- **may adopt** — A transition whose `approve` names a document that has no version yet is no longer offered, so a failed refinement no longer offers `planning`. Nothing to change in the file.
- **may adopt** — Every job and conversation now has `git`, `python3`, `rg`, `fd`, `jq`, `yq`, `curl` and `make` on its `PATH`; a prompt need not ask for them from the devshell. (the job preamble, which is the prompt a job is given)

## 0.4.0

- **may adopt** — commands. A top-level `commands:` map declares fixed scripts under `.forge/` (read at the ticket's pinned commit), each with `run` and `timeout` (required, at most a day, like `20m`) and optionally `env`, `produces` and `resources`. A command state has `invoke: [build]` and an `exit:` map from exit status (or `"*"`) to an outcome, and no `prompt`, `inputs`, `produces`, `outcomes`, `budget`, `model`, `env` or `may_invoke`. A job state may carry `may_invoke: { build: { max: 3 } }`; its agent then writes `$FORGE_JOB/invoke.json` and ends its run, parks, and resumes with each command's status and log. Before this release these keys were refused as unknown. (`workflow-grammar.md` § Commands)
- **may adopt** — groups of files: `name/*` in `produces`, for a job state or a command (`produces: [package.log, package/*]`). Each file the job writes into `out/name/` becomes a downloadable blob on the ticket. A group cannot be an input or be approved, and was refused before. (`workflow-grammar.md` § Semantics)
- **may adopt** — a human state may declare `produces` with documents (never `changeset`) that a person writes on the ticket's Decide tab, for example `human_testing` producing `test-report.md`. It is always an optional input to later states. (`workflow-grammar.md` § Semantics)
- **may adopt** — an input a state reads may be written only by a later state that sends work back (`implementing` reading `review.md` from `reviewing`). It is now optional: absent on the first entry and named in the manifest as not written yet, where it used to leave the ticket stuck on entry. A job's manifest also gains "How you got here" with the comment on the transition that sent it back. (`workflow-grammar.md` § Semantics)
- **may adopt** — `resources` is also accepted on a command and on a command state, falling back from the command to the state to `defaults`. (`workflow-grammar.md` § Resources)

## 0.3.0

Nothing for projects in this release.

## 0.2.1

Nothing for projects in this release.

## 0.2.0

- **must change** — `resources` on a human state (a state with no `prompt`) is now refused with "not allowed on a human state"; nothing runs there, so there is nothing to size. Delete it from any human state. (`workflow-grammar.md` § Resources)
- **must change** — a state may no longer `produces` a name beginning `transcript-` (the platform stores job transcripts under it), and the name `proposals` and the prefix `proposal-` stay reserved; the same rule now applies to inputs. Rename any such document. (`workflow-grammar.md` § Validation)
- **may adopt** — a conversation can now write documents: files it puts in `$FORGE_JOB/out/` are recorded as versions of a document of the same name, on a ticket's conversation as that ticket's documents. A name is one path segment and may not be `ticket`, `answers.md`, `changeset`, `proposals`, or begin `proposal-` or `transcript-`. A reopened conversation finds what was said before in `$FORGE_JOB/conversation.md`, and its own documents in `inputs/`. (`platform.md` § Conversations; the writing rules are in `chat-preamble.md`, which is in forge's repository)
- **may adopt** — ending a conversation now deletes its branch if it was not merged, unless it would not merge cleanly, so work a person wants from a conversation is merged first. (`platform.md`)
