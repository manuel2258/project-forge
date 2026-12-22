# Testing

The standard for every test in `core`, `worker` and `platform`: which tier it belongs in, how it
gets what it needs without touching anything another test can see, and which checks refuse the
patterns this note rules out. Ticket 86 restructured the suites by it. `CLAUDE.md` § Testing keeps
the rules about *watching a test fail*; this note is where a test is **placed and written**.

**Read § Built and § Not built yet before trusting a sentence below.** This note was written first,
as the standard the migration works towards, and the kit does less than the standard says in the
places those two sections list: where a paragraph says what a check refuses, § Built says whether
the check exists. **No module is exempt from a rule here**: the list that exempted some
(`test/legacy_modules.txt`, which held 0 core, 5 worker and 12 platform modules at ticket 86) was emptied by
ticket 95 and is deleted with everything that read it (§ Built, The legacy list, says what each one needed).

## Why a pyramid

A warm `check` at 23ed7da (ticket 86's base) took 901 s on the command pool's two shared vCPUs, and
most of it was tests: core 5 s, worker 163 s (115 s of it in modules that could not run beside
others), and the platform's three partitions at 305, 366 and 374 s. Most of the platform's CPU went
on starting processes (70,324 `git` spawns in a serial run, `sh` beside them: figures measured for ticket 86's requirements), not on forge's own
code, and a module that writes the application environment keeps every other module out while it
runs. The cure is the usual one: **many tests that touch only the BEAM, some that add a database,
few that need the real world**, and all of them able to run at once.

## The three tiers

Every test module declares exactly one, and the gate refuses a module that declares none.

| Tier | May use | May not use |
|---|---|---|
| **unit** | the BEAM, and files in its own temporary directory | a database, a subprocess, a socket, the application or system environment, the real clock |
| **integration** | everything a unit test may, plus the Ecto SQL sandbox, the platform's own in-process endpoint, LiveView tests and sockets to listeners in this BEAM | a subprocess of any kind (git, git-lfs, `sh`, a hook, Chromium, `nix`, shellcheck, the worker's slice) |
| **e2e** | the real things: git, git-lfs, the hooks, shell scripts, the smart-HTTP and LFS endpoints, a worker against a platform, Chromium | writing global state (no tier may) |

Where speed and a guarantee conflict, **the guarantee wins and the test stays in the higher tier**.
A fake never stands in for the component a security test is about: a hook refusing a push,
Chromium enforcing a sandbox, git following or refusing a path are e2e.

## Declaring a tier

On the `use` line, with the case template, and nowhere else:

```elixir
use ForgeTest.Case, tier: :unit
use Forge.DataCase, tier: :integration
use ForgeWeb.ConnCase, tier: :e2e
```

The template sets `@moduletag tier: …`, defines `__forge_tier__/0`, runs the module with
`async: true`, and **refuses at compile time** `group:`, a missing or unknown `tier:`, a second
tiered `use`, a database template with `tier: :unit`, and `async: false`, which nothing lets through. `ForgeTest.Formatter` sees every test of every loaded
module, excluded ones included, and fails the run for a module with no `__forge_tier__/0`, a test
whose `tier` tag differs from its module's, or a module that is not `async?: true` with no group.
That last check is what catches a module that uses `ExUnit.Case` directly.

Selecting a tier is `--exclude test --include tier:<t>`, not `--only`, which turns a tier with no
tests among the named files into an error ("no test was executed").

## The guard: checked where the operation happens

A string check in front of an operation is decorative (`CLAUDE.md` § Rules), so the tiers are not
enforced by reading a test's source. `ForgeTest.Guard` is **one tracer per test BEAM**, started in
`test_helper.exs`, that watches the operations themselves (OTP trace sessions: call events for the
functions below, a port being a call to `:erlang.open_port/2`) **in the processes of a test and in
those it spawns**, and attributes each to the test that caused it through the process's `$callers`
and `$ancestors` (`ForgeTest.Owner`). Every test is traced. A test with a violation fails
when it ends, and the failure names the call site's stack.

| Operation | Seen as | unit | integration | e2e |
|---|---|---|---|---|
| A subprocess: a `spawn`, `spawn_executable` or `fd` port; `:os.cmd` | call on `:erlang.open_port/2` | refused | refused | allowed |
| A socket: a `tcp_inet`, `udp_inet` or `sctp_inet` port (`:socket.open` is **not** seen) | call on `:erlang.open_port/2` | refused | allowed (listeners in this BEAM; the peer is not checked) | allowed |
| A database query | `[:forge, :repo, :query]` | refused | allowed | allowed |
| The file system outside the test's own temporary directories (reads of a loaded application's `priv` excepted) | call on `:file` path functions | refused | refused | allowed |
| Reading the `:forge`, `:forge_worker` or `:forge_core` application environment | call on `:application.get_env` and kin | refused | allowed | allowed |
| Reading the system environment (`TMPDIR`, `TMP`, `TEMP` excepted) | call on `:os.getenv` | refused | allowed | allowed |
| **Writing** the application environment, the system environment, `:persistent_term`, a telemetry handler, the logger's configuration or handlers, `Mix.shell/1`, the working directory (`:file.set_cwd/1`), **a registered name** (`:erlang.register/2`, which `Process.register/2` and every `name:` option reach, and `:global.register_name/2,3`, `:global.re_register_name/2,3`) | call | refused | refused | refused |
| `Process.sleep/1`, `:timer.sleep/1` | call | refused | refused | allowed, with `# outside:` |

Paths are compared after resolving symlinks in the part that exists, because the operation follows
them. Process-level logger settings (`Logger.put_process_level`, metadata) stay allowed.

**A unit test that needs a file of the repository** (a fixture, a workflow in `.forge/`, a note)
reads it at compile time into a module attribute: that happens in the compiler, not in a
test-owned process.

**Work the application starts on a test's behalf.** A job is a child of `ForgeWorker.TaskSupervisor`
or `ForgeWorker.Job.Supervisor`, a platform task of `Forge.TaskSupervisor`: its parent is the
supervisor, not the test, so tracing the test's processes never saw it. `ForgeTest.start(follow: [names])`
(each project's `test_helper.exs`, from `ForgeWorker.Followed` and `Forge.Followed` in `test/support`)
traces each named supervisor in both sessions with `set_on_spawn`, so every child it starts later is
traced, and a child is **attributed** to its test through its `$callers` (a `Task` carries them; a
conversation is told who started it, § Built). A child with none belongs to no test and is ignored.
A unit test per project (`ForgeWorker.FollowedTest`, `Forge.FollowedTest`) walks the application's tree and fails
for a `DynamicSupervisor` or `Task.Supervisor` it names that is not on the list, so a new one cannot
be missed; a library's (Bandit's, Finch's) is not followed.

**Unattributed events.** An event whose opener died before the tracer read its `$callers` belongs to
no test. The owner of a process is cached the first time an event of it is attributed, which
answers for a task that opens a port and exits; one that does nothing else first is missed. **Nothing
fails or warns for an unattributed event in a normal run** (`Guard.unattributed/0` is read only by
a probe's report): that is a limit of attributing by process, written here so nobody trusts the
guard for a process it did not follow. The same limit reaches a name a linked helper registers (an
`Agent` with `name:`) when the tracer lags until the helper has ended with its test: the kit's own test of
it calls `ForgeTest.Guard.settle/0` while the helper lives, and a test of the guard that makes a
short-lived process should do the same (it has one caller today).

## The source scan

The guard sees what happens; `ForgeTest.SourceCheck` reads every `test/**/*_test.exs` for what must
not be written at all, and one unit test per project calls it (`Forge.AsyncStateTest`,
`ForgeWorker.AsyncStateTest`, `ForgeCore.AsyncStateTest`). It refuses `async: false`, `group:` and
`use ExUnit.Case`, the write forms (`Application.put_env`, `System.put_env` and their relatives,
`:persistent_term.put`, a telemetry attach, the logger's configuration, `Mix.shell/1`),
`Process.sleep`, `:timer.sleep`, `refute_receive` and Slipstream's `refute_push` in a unit or integration module (`receive … after` is **not** scanned), an e2e
module whose `@moduledoc` has no paragraph starting `**Why end to end.**`, and an e2e
`Process.sleep` without a `# outside:` comment on its line or the line before. The scan skips what is between a pair of triple quotes.
**A wait may be marked `# to be converted:`** (a comment, not the words in a string) where a project still
has some: the scan counts it (`ForgeTest.SourceCheck.debt/1`). Core and the worker have converted theirs and
call `scan(root, markers: :refuse)`, which refuses a marker in a unit or integration module with its file and
line and says a wait there is converted, not marked; the platform still counts its own (`markers: :count`).
Its patterns have tests (`ForgeTest.SourceCheckTest`); only the write forms and the sync and sleep
ones are covered, not each refusal.

## No global state

A test never writes what another test reads. **Built for the application environment, in the platform and in the worker** (§ Built): what production code reads from it goes through `Forge.Config.get_env/2`, which in
`:test` asks `ForgeTest.Config` first. The worker's is `ForgeWorker.Config.get_env/2` and **its system-environment reads go through the overlay too**: `:system_env`, a map the test sets for itself (`ForgeWorker.Config`). *Not built*: the same for the platform's system environment (the worker's child-process environment is `ForgeWorker.Config.spawn_env/0`, § Built).

| The overlay holds | A unit test | An integration or e2e test |
|---|---|---|
| a value this test set | that value | that value |
| nothing | the code's **default**, never the environment | the application or system environment |

A test sets a value for its own processes with `ForgeTest.Config.put(app, scope, value)` (the
worker's system environment is `:system_env`, a map; there is no `put_env/2`); the owner is found through `$callers`, so a process the
test starts sees it and no other test does. The hook is compiled with
`Application.compile_env(app, :test_overlay)`, which `config/test.exs` sets, so in a release it
compiles to nothing. The platform's case templates point the store, the jobs' data directory and the
repositories at the test's own temporary directory by default (`Forge.TestDirs`).

**The rest of this section is the standard and is partly built**: the owner plug exists for git over HTTP,
for a browser (its user agent) and for LiveView (`on_mount`, § Built, The legacy list); the router and the overlay for named
processes and `:persistent_term` exist (§ Built, The overlay).

Other global things and what a test does instead: a telemetry handler is attached through
`ForgeTest.Telemetry`, a router that delivers an event to the subscriber that owns the emitting
process; the logger's level is `Logger.put_process_level/2` **for the lines the test's own process writes** (it did
not show a request line or another process's debug line, which is why two modules still lower the whole
VM's level); the output of a Mix task is `Forge.CLI.shell/0`, which a test points at its own process
(`Process.put(:forge_shell, Mix.Shell.Process)`); a named
process the code under test calls is started by the test without the global name and found through
the overlay; `:persistent_term` is read through the overlay first. A test of code that cannot
yet be configured this way is changed in the code, not worked around in the test.

**The database across processes the test does not start (built).** In test only, the endpoint's owner plug
and LiveView's `on_mount` read an owner token (a header, the user-agent, or the connection's
`connect_info`) and call `Ecto.Adapters.SQL.Sandbox.allow/3` and `ForgeTest.Owner.allow/2` for the
request's process. A subprocess that calls the platform (git over smart HTTP) sends the token with
`-c http.extraHeader=…`; Chromium sends it in its user agent, which a header set over the DevTools protocol would not reach on a service worker's or a socket's requests.

## Seams, and stubs

A **seam** is a behaviour at the level of a question forge asks (the workflow at a commit, the
changes between two commits, a new project's repository, the branch tips, a merge), with a real
implementation and an in-memory one that tests use in its place. **A seam is never a fake of a
command line**: a fake that answers like git most of the time is the two-models trap `CLAUDE.md`
§ Rules names. A **stub** (a size function a test supplies, a `Req.Test` plug, a scripted clock) is
injected for one test and needs no contract suite; the real thing it replaces keeps an e2e test of
its own.

**Every seam has one contract suite that runs against both implementations**: the in-memory one in
the unit tier, the real one in e2e, so the fake cannot drift without a test failing. The rules for
an in-memory implementation:

- it lives in `test/support` and no release compiles it;
- **it refuses what it cannot answer faithfully**: it raises `…Memory.Unsupported` and never
  guesses, and a test that needs such a case is e2e. Each refusal class is asserted in the
  implementation's own test module (`Forge.Git.MemoryTest`), the contract suite holding what both
  answer;
- a test that needs the fake to answer more first gets a contract case, which both
  implementations must pass.

The platform's seam is git (§ Built, The git seam); the worker's are the volume, the process of a
command and the checkout (§ Built, The worker's seams). To add a seam: write the behaviour with the question's name, move today's code to its real
implementation, write the in-memory one, write the contract module (`use`d by a unit module and an
e2e module), then watch a mutation of each implementation fail the suite.

## When an e2e test is justified

Only when what it guarantees cannot be had lower: a real process's signals, a hook refusing a push,
git's own handling of a path, Chromium's sandbox, a script run by `sh`, a worker against a
platform's sockets. Each e2e module's `@moduledoc` has a paragraph starting **`**Why end to end.**`**
saying what it guarantees that no lower tier can; the scan refuses a module without one. Chromium
tests are journeys that share a browser session, not a browser per test.

## Time is not waited for

No unit or integration test sleeps or waits on a real timeout. A timing a test asserts is driven by
the test: an injected tick it sends, a clock it holds. A `refute_receive` becomes a **sync point
followed by `refute_received`**, never a window of waiting for nothing, and each conversion is
watched failing, because a careless one is a test that cannot fail. An e2e test may wait only for
something outside the BEAM, and says what in a `# outside:` comment.

## Mutation runner

Thousands of moved tests cannot each take a commit and a run. **Built** (`ForgeTest.Mutation`, ticket
95). A campaign is `test/mutations/<area>.exs`, a list of `%{id, file, find, replace, tests,
equivalent}`: `find` must occur **exactly once** in `file` (an entry that matches nothing or twice is
an error in the campaign, never a mutation that did nothing), `tests` are the files that must fail with
it applied, and `equivalent: "<why>"` says the change is invisible, which the entry must then
**survive** and `file` must say at the code (`equivalent mutant` within six lines of `find`).

`FORGE_MUTATE=<area>#<id>` makes `test_helper.exs` (its first line, `ForgeTest.Mutation.apply_from_env!/0`)
compile the mutated text over the loaded module **in that VM**, before any test runs. **Nothing is
written to disk**, so a run cut off at any point leaves `git status` as it found it (a reviewer's
hand-made mutation, left in the tree by a killed run, once became a ticket's changeset).
`ForgeTest.start/1` applies it too when `FORGE_MUTATE_ROOT` is set, for the child suites of
`ForgeTest.ChildSuiteTest`, which load the kit from the project's build.

A campaign's driver is an e2e module that `use`s `ForgeTest.Mutation.Campaign, area: "<area>"` and has
**no test unless the campaign is asked for**, decided when it compiles and not by a tag, because an
`--include tier:e2e` beats any `--exclude` and the gate must never run a campaign. It is asked for by
`FORGE_MUTATION=<area>` (or `<area>#<id>,<id>`), or by a `test/mutation.flag` holding the same, which is
how a forge command (which cannot set an environment) asks. Each entry is a test that runs
`mix test <tests>` as a child with `FORGE_MUTATE` and a `TMPDIR` in **its** environment only. The child
*killed* the mutant when it ran and reported failures, the mutant *survived* when it ran and passed,
and the entry is *invalid* when the child did not run (a compile error, no test executed, a timeout): an
error in the campaign, never counted as a kill. A survivor fails the entry unless it is marked equivalent.

**Limits.** Code evaluated when it compiles (a macro, an attribute read from a file) is not mutated by
this and needs a commit and a plain run; a process already running the old module keeps it until its next
call through the module's name; the child runs `mix test` against the project's own database, so a
campaign over the platform needs a database to itself if another run shares it (the platform's was run once, alone, on the command pool).

## The `test` command and the gate's order

```
test <core|worker|platform> [<tier>[+<tier>…]|all] [mix test args…]
```

With no tier word it is as before (the named files, in one BEAM, each held to its own tier's rules).
With tiers each runs in its own BEAM, in pyramid order, stopping at the first failing tier, and
prints each tier's time. `bin/check` runs: shell lint; caches and postgres; static for the three
projects; **unit** for core; **unit and integration together, in one BEAM**, for worker and then
platform (core has no integration test: `ForgeTest.Case.allowed_tiers/1` refuses `tier: :integration` there when the file compiles); **e2e** for core,
worker, platform; then `mix test.coverage` per project, which merges that project's exports
(`unit`, `unit+integration`, `e2e`, and the platform's partitions `1`, `2`, `3`) and holds its floor. It stops at the first failing step, so e2e never starts when a cheaper
tier failed.

An agent runs the cheap tiers first: `static`, then `test <project> unit <files touched>`, then
`unit+integration`, then e2e only for the e2e files its change reaches, and `check` once, last.

## The gate's exit status

`bin/check`'s exit status is a verdict, and `.forge/common.yml` routes it: **0** passed; **1** the change
failed and the ticket goes back to `implementing`; **2** the machine could not run, nothing else failed,
and `checking` runs again (`gate_unavailable`, bounded); a signal's status (137, 143) is the command being
killed and is kept as it is. Ticket 121 found 15 of 47 failed gates exited 2 for a real failure, because
Mix (a failing test), Credo (a *design* issue) and shellcheck (an unreadable file) each use 2 for one, and
Mix's coverage floor uses 3; a retry of those only repeated the failure until the loop's bound stuck the
ticket. And a browser that would not start exited 1, which blames the change.

**What a 2 says is what `Forge.Look.run/2` says**: it returns `{:could_not_run, reason}` for a browser that
would not start *and* for a login that did not complete, with a stalled page or a raise that is not a page
error (a login form a change removed raises in the same place). The refinement chose that on purpose, as
`bin/look` already does (`docs/design/look.md`), and `answers.md` confirmed it; the reason in the report says
which one it was. So a broken login form, with no other failure, ends the gate 2 and is retried (the
bound sticks the ticket if it keeps happening) rather than sent back to `implementing`.

- **One mapping point.** `bin/check` has an `EXIT` trap, `finish`, that turns a 2 or a 3 into 1 unless the
  script set `machine` itself, which only the platform's e2e step does. Every step's own failure
  status (2, 3 or 1) is therefore the change's, with no per-step wrapper to forget; a signal's status
  passes through.
- **`mix test --exit-status 1`** in every tier, so that Mix's own status for a failing test is never 2;
  a 2 from a test run can only come from the kit.
- **The kit's 2.** `ForgeTest.Formatter` ends a run with status 2 when every failure ExUnit counted is a
  test that failed *because* it was handed `{:could_not_run, reason}` (`ForgeTest.Machine`: an assertion
  whose actual value, the right operand, is that tuple, or a `MatchError` whose term is). One failed
  `setup_all`, one timeout, one other assertion, a tier violation, and the run is the change's. It prints
  which tests and says "This is the machine, not the change". The decision is the failure's own value,
  not log text, and a test that expects a could-not-run and then fails a later assertion is not excused.
  **The convention a test follows is `assert :ok == result`**: the actual value is the right operand, and
  no message (ExUnit drops both operands when `assert` is given one, which is how the gate found
  `code_colour_browser_test.exs`, `phone_fit_browser_test.exs` and `sim_browser_test.exs` asserting
  otherwise). A test that does not follow it is the change's: it fails the safe way.
- **Partitions.** The three e2e partitions each end 0, 1 or 2; the gate exits 2 only when none ended 1 or
  by a signal (255, a killed wrapper) and at least one ended 2. A 2 from any other step is a failure.

`core/test/check_exit_test.exs` runs `bin/check` itself against stub tools (`mix` models Mix's use of
`--exit-status` and the partitions' 2; it cannot say what the real Mix does) and
`core/test/forge_test/machine_suite_test.exs` runs the real `mix test` over a small suite for that.
**Not covered:** `.forge/commands/test.sh` passes `mix test`'s status through, and a run of it that fails
for real still exits 2 (Mix's default without the flag) — the proposal
`test-command-failure-reads-as-the-machine`. Machine faults that exit 1 today (no `zig`, a postgres that
will not start, Hex) still misroute the safe way, as a return to `implementing`.

## Patterns that are refused

| Pattern | Refused by |
|---|---|
| a module with no tier, two tiers, or an unknown one | the template (compile time), the formatter |
| `async: false`, `group:`, `use ExUnit.Case` | the template, the scan, the formatter |
| a subprocess, database or socket outside the tier's allowance | the guard, at the call |
| writing the application or system environment, `:persistent_term`, a telemetry handler, the logger's configuration | the guard, and the scan |
| reading the application or system environment in a unit test | the guard |
| `Process.sleep`, `:timer.sleep`, `refute_receive` in unit or integration | the guard (sleep) and the scan (`receive … after` is *not built*) |
| an e2e module with no `**Why end to end.**` paragraph | the scan |
| a fake of git's command line | review: the lens below |

The `review` skill's test lens checks new tests against this note: the right tier, no global state,
a contract suite for a new fake, the e2e paragraph.

## Built

Ticket 86 built the kit and put the suites on it. This section says what exists now, not how it
got there.

### The kit

`core/test/shared`, `ForgeTest.*`; worker and platform reach it through a symlink, `test/shared`,
because Mix will not compile a path outside the project.

- `Case` and `Tier`: the `tier:` option and the compile-time refusals. Core allows unit and e2e
  only (`ForgeTest.Case.allowed_tiers/1`), because `bin/check` runs core as those two.
- `Owner`: which test a process came from, through `$callers`, `$ancestors` and an explicit `allow`.
- `Guard`: the tracer. `Formatter`: a module with no tier, a test tagged otherwise, a module that is
  not async. `SourceCheck`: the scan, run at compile time by one unit test per project.
  `Config`: the overlay.
- Their own tests are in core (`ForgeTest.*Test`). `ForgeTest.ChildSuiteTest` runs a small suite in
  a child BEAM that does what each tier forbids and asserts the exit status.

### What the guard sees, and does not

- **Sees**: a program or socket started (`erlang:open_port/2`), a database query (the repository's
  telemetry event, from the process that made it), a path outside the test's own directory, a read
  of the `:forge`, `:forge_worker` or `:forge_core` application environment (one match clause per
  app: a loop that replaced the spec per app once watched only the last), a read of the system
  environment, a write to global state, and a sleep.
- **The tracer follows only the processes of a test** (`ForgeTest.Guard.watch/2`, with
  `set_on_spawn`); tracing every process in the VM made a suite several times slower. A path is resolved by asking the file system about
  the last name only, the directories being cached (`ForgeTest.Owner.resolve/1`).
- **Does not see**: writes through a process the test did not start and that has no `$callers` (the
  endpoint's own, a library's supervisor's children), and whatever is done before the guard starts
  (the application's boot). Registered names are seen since ticket 95, and so are the children of
  the supervisors a project names (§ The guard).

### The gate and the `test` command

By tier, on the files that declare it (`bin/lib/tier-files.sh`); unit and integration in one BEAM,
e2e after them. `ForgeTest.Formatter` prints each tier's count and time and how long tests waited
for the tracer.

### The overlay

`Forge.Config.get_env/2` replaces `Application.get_env(:forge, …)` at every runtime read in
`platform/lib` (the boot reads in `application.ex`, `Release`, the mail address and the push keys
are left), and `ForgeWorker.Config.get_env/2` does the same for `:forge_worker` (but for the boot
read of `:connect`). A test calls `ForgeTest.Config.put/3` where it once wrote the application
environment.

- A unit test with nothing set gets the default; an integration test gets the application's
  environment (`ForgeTest.Config.get_env/3`).
- `ForgeTest.Config.put` from a process no test owns does nothing, so an `on_exit` that restores
  "the previous value" cannot leak a test's directory into later tests.
- A test's value is its own and is never written to the application environment (a sync module used
  to get it there as well, and gave the old one back; there is no such module now).
- The worker's system environment reads `:system_env` (a map the test sets for itself) before the
  VM's, and `Exec.inherited_env/0` honours it, so a test hands a `tar` or a fake `nix` a `PATH` of
  its own. `Forge.Git.Cli.run/3` and the smart-HTTP backend add `:git_env`; an e2e test uses it to
  send its own `X-Forge-Test-Owner` on every request git makes.
- `Forge.Config.remember/2`, `remembered/2`, `forget/1` (and the worker's) are `:persistent_term` in
  a release and the test's own in `:test`. A telemetry handler is attached with `ForgeTest.Telemetry`,
  a router that calls it only for its test's events.
- A test gets its own store, data and repository directories
  (`Forge.TestDirs`). `Forge.TempFile` (root `:tmp_root`) replaces `Plug.Upload.random_file/1` and the
  system temp directory for uploads and downloads; a file goes when the process that asked for it dies.
- `mix forge.*` tasks print through `Forge.CLI.shell/0`, which is `Mix.shell/0` unless the calling
  process has its own (`Process.put(:forge_shell, Mix.Shell.Process)`).
- `config/runtime.exs` is read in a VM of its own (`Forge.RuntimeConfigRead`,
  `ForgeWorker.RuntimeConfigRead`); no variable is set in the suite's VM.
- Source scans and the version file are read when the test module compiles (`Forge.SourceTree`), not
  by the test.
- `repos_dir` is the partition's in `config/test.exs`.

### Servers, requests and processes a test starts

- `Forge.Server` (`Scheduler`, `MergeQueue.Runner`, `Push.Watch`, `Schedules.Runner`, `Push.Digest`):
  `name: nil` and `callers: [test]` make a server that belongs to its test, and `tick/0`, `kick/1`
  and `sync/0` find it through the overlay. A test starts one with
  `Forge.TestServers.start_server!/2`.
- `Forge.TestOwnerPlug` (the endpoint has it in `:test` only) reads `X-Forge-Test-Owner` and allows
  the request's process the test's database connection and settings. It covers git over HTTP and, by the
  user agent, a browser's requests and its LiveView sockets (§ The legacy list).
- A task a server starts carries `$callers` (the archive's server did, until ticket 109 removed it),
  and a worker conversation is told who started it (`Conversation.init/1` puts the link in its `$callers`).
- The worker link's name is an option (`Link.start_link(name: …)`; the module's name by default), so a
  test starts its own. A test's cleanup kills that test's jobs, filtered by `ForgeTest.Owner.owner/1`,
  not every job under the shared supervisors.
- `ForgeWeb.FrameTest` filters announcements by project and chat, since the topic is every test's.
- Migration tests have a database of their own: `Forge.Migrations.own_database/0` makes one, starts a
  repository on it for the test's process (`put_dynamic_repo`), migrates it and drops it after.
  `Forge.Migrations.back_to/1` and `up_to/1` forget and run a migration under one lock, and
  `Forge.Migrations.locked/1` is what a test calling `Forge.Release.migrate/0` on a database that is
  behind takes.

### The git seam

`Forge.Git` is a facade over a `Forge.Git.Backend` behaviour. `Forge.Git.Cli` is the only backend a
release has; `Forge.Git.Memory` (`test/support/git/`) is the in-memory one. Which answers is decided
by the repository's *path* (a path the in-memory store holds is Memory's), so a LiveView or a task no
test started reaches the same repository.

- Memory answers: the repository and its first commit, content at a commit, branch tips, history, the
  patch text of a diff (`Forge.Git.Memory.Patch`, compared byte for byte with real git on 14 changes by
  `docs/design/testing/patch_corpus.exs`), the repository's own configuration (`config_get`,
  `config_put`, `config_list`, `config_remove_section`), `install_hooks/2`, and merges (`merge_tree`,
  `commit_tree`, `^2`), including a file both sides changed (`Forge.Git.Memory.Merge3`: two changes
  conflict when they overlap or touch, unless they are the same change; a binary file conflicts).
- Memory also answers the reads a change is read by file with (ticket 117): `diff_stat/4` and
  `diff/5` with `renames: false` (a moved file is a removal and an addition, so Memory has no rename
  to refuse there), `max_bytes` on a patch, `hunks/4` (the headers of `git diff -U0` for one path)
  and `blob_lines/5` (a window of a blob's lines, with `more` and `binary`). The contract suite holds
  both backends to the same answers, including a 60,000-line blob read across the real backend's chunks.
- It raises `Forge.Git.Memory.Unsupported`, never guessing, for: a change set with both a deletion and
  an addition **read with renames on** (a rename), a `.gitattributes`, a change git may place a line up or down from where
  Memory would, a path git quotes, a side that deleted a file and added another, a path that is a file
  on one side and a directory on the other, no or several merge bases, a merge commit in a history walk,
  and a change over 2,000 lines to search.
- `Forge.Git.BackendContract` is `use`d by `Forge.Git.MemoryContractTest` (unit) and
  `Forge.Git.CliContractTest` (e2e), so both backends answer the same cases.
- `Git.run/3` on a repository in memory raises. Its callers outside `Forge.Git.Cli` are the release
  tags (`Forge.ReleaseRecords.Tag`), `Forge.Git.Lfs.in_use/1` and the hooks' `head/2`.

### The worker's seams

Each is a behaviour, the real implementation, an in-memory one in `worker/test/support` (which
only the test environment compiles), and one contract module `use`d by a unit test of the fake and an
e2e test of the real one. Each fake raises `Unsupported` for what it cannot be faithful to. **Which one
is in force**: the process and the checkout go through `ForgeWorker.Config.seam/2`, which is `get_env` in
`:test` and **compiles to its default in a release, reading nothing**; the volume is read from the
application environment (`:volume`), as the slice is, because the image sets it (`Volume.Btrfs`) and the
fake is not compiled there at all. `ForgeWorker.SeamDefaultsTest` holds each default to the real one.
The sizes' runner and temporary directory (`:disk_run`, `:tmp_root`) are application environment too,
read by `ForgeWorker.Disk`; nothing sets them outside a test.

- **`Volume`** (`ForgeWorker.Volume`: `Copy`, `Btrfs`; `Volume.Memory`). **Strict**, as btrfs is: a volume
  is a directory whose inode its register holds (it travels with a `File.rename`), a `snapshot` of a path no
  volume operation made is refused, a snapshot is itself a volume, a `create` over a path that exists is
  refused. `ForgeWorker.VolumeContract` has two blocks, *every implementation* and *strict*:
  `Volume.MemoryContractTest` (unit, both), `Volume.CopyContractTest` (e2e, the first) and
  `Volume.BtrfsContractTest` (e2e, both; skipped at compile time, with its reason, on a machine that
  cannot make a subvolume under `TMPDIR`). **It ran on the command pool's machine** (8 tests, none
  skipped, `test worker e2e` of that file), so the strict block was held against real btrfs there; on a machine
  with none it does not run, which is the one place a fake's contract is not run against the real thing in the
  gate. **The one place the fake is stricter than the real thing**: `Volume.Btrfs.delete/1` deletes a plain
  directory on purpose (its `rm -rf` fallback), which no contract case may refuse, and `Memory.delete/1`
  raises `Unsupported` for one, asserted in `Volume.MemoryTest`. `Fussy` and `RefusingVolume` are gone
  (it takes `:refuse_snapshot` and `:refuse_delete` as the latter did). **Switching to it found the
  blind spot of ticket 12 in 30 tests of `CommandCopyTest` and `WorkspaceCommandTest`**, which made their
  worktrees with `mkdir` and now make them through the volume. The seed's `recreate`, unpack and rename-to-install, and a job's snapshot of the installed seed, run on it too, with a real `tar` and git (`Job.WorkspaceSeedTest`, 8 tests).
- **The process of a command** (`ForgeWorker.Job.Proc`: `Proc.Port`, which is `Command`'s own code moved;
  `Proc.Memory`, with the programs of `ForgeWorker.Programs`: one list of steps written as an `sh` script
  and run as Elixir, so the two say the same thing). `ForgeWorker.Job.ProcContract`: output in order and
  appended to the log, the status after it, the plain environment and nothing the worker held, a secret with a
  quote, a newline, a `$` and a backslash byte for byte, the working directory, each argument as one, TERM
  and KILL. It raises `Unsupported` for `nix develop`, a start marker, a slice whose wrap is not the identity,
  and a script that is not one of `Programs`. **A harness run goes through it too**
  (`ForgeWorker.Job.Runner`, `Conversation`): a launch may ask for `stdin: :pipe` or `{:file, prompt}` and
  for `output: {:lines, max, stderr_path}`, which sends each stdout line as `{:data, {:eol | :noeol, line}}`,
  and `:eof` and the status in either order (a port gives none between the pipe closing and the process
  ending, and the runner needs both; the in-memory one sends `:eof` first); `ProcContract` has a lines-mode block that both
  implementations pass, stderr in its file for a prompt file and a pipe alike, and a write or a close to a
  closed handle (a port its owner closed, an in-memory program that ended) an `{:error, :closed}`; a real port
  whose program ended and that is still open takes the write and exits with `:epipe`, which the contract does not hold. A harness run's `:stdin` is `:pipe` or `{:file, prompt}`, never `:null`. The
  harness's stand-ins have two models: `fake_claude.sh` and `fake_codex.sh` for the end-to-end tier, and
  `ForgeWorker.FakeClaude` and `ForgeWorker.FakeCodex` (verbs in `ForgeWorker.StandIn`), which
  `Proc.Memory` runs when the script's `# forge-stand-in: <id>` line names one, and which raise
  `Unsupported` for what they cannot be faithful to (a `git` command, a process group, `/proc`).
  **`ForgeWorker.HarnessStandInParityTest`** (e2e) runs each scenario both implement and that ends by itself (`parity/0`: 26 of
  Claude's 38, 8 of Codex's 9) through the runner twice, script on a port and twin in memory, and compares what the runner
  made of each. **Every scenario is accounted for by name**: the script's names are read from its `case` arms, the twin's from
  its own clauses (`scenarios/0`, read from the module's source so a rename shows), and the two must be the same set; each is then
  compared, or named in the test with why it cannot be (Claude: 8 that wait to be stopped or need a conversation; Codex: `runaway`), or
  refused at start by the twin (Claude's 4 that run `git` or read `/proc`, asserted). `Job.CommandOutcomeTest` (unit, 16 tests) is how a command ends and what it says of it; the real wrapper's
  guarantees stay in `Job.CommandTest`.
- **The checkout** (`ForgeWorker.Checkout` is the facade; `Checkout.Git` is the code that was the module;
  `Checkout.Memory`). The remotes are a store the test owns, a worktree is plain files, the checkout's state
  one term file in `.git/`, and commit ids are SHA-1s of their content. `ForgeWorker.CheckoutContract`,
  made and read through `ForgeWorker.CheckoutFixtures` (which dispatch on the implementation, so they are
  contract-tested too): a cold `ensure`, a refresh that drops the work and the strays and keeps the ignored,
  a resume that keeps both and the lease, `squash`, `push` and the work kept aside when a branch moved,
  `adopt`, `detach`, `ignored`, `remote`, the token written nowhere. `Checkout.MemoryContractTest` (unit) and
  `Checkout.GitContractTest` (e2e). It raises `Unsupported` for Git LFS in a tree being pushed, a squash that
  keeps a merge, and a `.gitignore` beyond `dir/`, `name`, `/name` and `*.ext`. **`Workspace` runs on it**
  in `Job.WorkspaceVolumesTest` (the ticket volume's lifecycle: promote, discard, sweep, a template that
  cannot become the branch) and `Job.WorkspaceCommandTest` (where a command's tree comes from).
- **Sizes** are a stub, not a seam: `ForgeWorker.Disk.Canned` answers a figure for every `du` and is chosen
  through the overlay (`:disk_run`, `:tmp_root`); a test of the real figures keeps `du`
  (`Job.CommandCopyRealTest`, `DiskTest`).

**What moved, counted by running the worker's gate step** (`test worker all` on the command pool, one run
at the base and one at the end; the figures of different runs of a machine that is not kept still): the e2e
tier was **997 tests and 228.6 s of test time** at the base and is **452 and 152.1 s** now; unit went
**126 → 599** and integration **78 → 262** (the two tiers of the worker's `unit+integration` step, 12.2 s
and 19.6 s of test time). By the inventory's count by name
(`python3 docs/design/testing/inventory95.py --counts`), of the 995 tests it finds e2e at the base (991 of e2e modules and the 4 of an integration one,
`UpdateTest`, tagged `@tag tier: :e2e`) **403
are unit now, 185 integration, 4 were rewritten under other names and 403 are still e2e**; the rest of
today's 452 are tests this ticket added (the contract suites against the real implementations, the parity
test, tests split off to stay end to end). **Some of what moved needed no seam at all**:
a probe run of the e2e tier (`FORGE_TIER_PROBE=1` or `test/probe.flag`, which judges every test as a unit
test and prints what each did that a unit test may not) saw 35 tests do nothing and 22 read only the
application environment or a socket in this BEAM, and the Codex driver's tests asked the machine's
`codex --version` for a version that `:codex_version` now gives. **The probe does not see a file-system
access outside a test's own directory, which the guard of the lower tier does**: some of the tests
it cleared were refused there (the machine's mountinfo, the worker's source tree, the archive's socket
directory — the archive went with ticket 109 — the list file `du` is given) and went back, each with the reason (`NOTED` in `inventory95.py`
for the ones the probe saw nothing of).

**What is left, and why** (`docs/design/testing/inventory-95.tsv`, one row for each test that was e2e at the
base, with where it is now and, for one still e2e, **its own reason**: what the probe saw that test do (real
`git` 178, the machine's `du` 50, `bash` 41, a real `sh` 36, `tar` 18, `mkfifo` 14, `df` 6, a socket 21, a real
timer 21), or what the lower tier's guard refused, or, for a test of a module whose `setup` starts git for every
test (`LinkE2ETest`) and that never names `origin` or `git!`, what its own source does (a `refute` over a real
window, a `wait_until` on the link, a harness executable asked for its version): the git is the module's, not
that test's; `inventory95.py` makes the file from the sources and
`docs/design/testing/probe-95.tsv`, and `--counts` counts it). The biggest are `LinkE2ETest` (97: real
git for the job's checkout, a wait on the link's own state, a link to a file outside the job; its other 134
tests are `LinkTest`, integration, on the three in-memory seams), `Job.WorkspaceTest` (58, real git),
`SystemUpdateScriptTest` (41, `sh` with a stand-in `nix`), the explorer (44) and `Harness.CodexE2ETest`
(8, a script as the `codex` binary). **The harness run and the conversation are on the seam**:
`RunnerTest`, `RunnerStreamingTest`, `RunnerCodexTest` and `JobLinesTest` are unit tests (each with an
`...E2ETest` for what needs a real process, a real `git` or the archive's socket).

### The mutation campaigns

Three campaigns are written (`test/mutations/kit.exs`, `platform.exs`, `worker.exs`; § Mutation runner),
**9 entries on the kit, 9 on the platform and 50 on the worker**, run with `test/mutation.flag` and a
`test <project> e2e <driver>`; **every entry was killed in its last run, and none is marked equivalent**
(the worker's first 32 in one run, six for the modules moved without a seam — store, archive server,
config, stats, job dir, slice — in a later run of their own, 6 of 6 killed, the five for `Job.Workspace`'s command copy, `Job.CommandCopy` and
`Harness.ClaudeCode`, in a third, 5 of 5 killed, and one for `Proc.Memory`'s program that ignores TERM, in a fourth, 1 of 1 killed; **the whole worker campaign ran once more
at the end of ticket 95: 45 of its 50 entries killed, four named lines that had moved into `StandIn` and one had only
ever been killed by a test of the archive's mount that had since moved, so they were aimed at where the code is now and
killed in a run of their own, 5 of 5**; the flag is not committed, since the gate must never run a campaign).
What they showed while they were written: `File.cp!/2` keeps a file's mode, so the `chmod` after it in
`Volume.Memory` was redundant and is gone (the directory's is what the contract holds); a mutation of which signal a
command sends survived until `Proc.Memory.signals/1` let a test see what was sent. **What is in them** is
what ticket 95 added or moved: the kit's refusals, `Forge.Git.spawn_cmd/3`'s `:spawn_env`, the test owner
header, the three seams' guards (strictness, the lease, the strays, the job's name, the `env -i` wrapper,
each seam's default). **What is not**: the platform's and the worker's *other* tests that moved in ticket 86
were not mutated as a population, and the worker tests moved here are covered by one entry or more per module,
not per test.

### One test of a lower module may be e2e

`@tag tier: :e2e` on a test, with a comment above it starting `# Why end to end:`, makes the guard
judge that test as e2e and `--include tier:e2e` select it. The formatter allows the tag only for
`:e2e`, and the scan refuses it with no comment. Many carry "the real git command line, or a wait the
guard sees; to be converted or kept", which is a debt and not a reason.

### Waits still to be converted

**Core and the worker hold none in a unit or integration module** and the scan refuses a marker there
(`markers: :refuse`); the platform's remain (`rg 'to be converted' platform/test`).
`# to be converted: …` on or above a wait marks it. The scan accepts and counts such a line
(`ForgeTest.SourceCheck.debt/1`) and refuses an unmarked `Process.sleep`, `:timer.sleep` or
`refute_receive` in a unit or integration test. The guard still refuses a sleep a test makes in its
own process whatever the comment says, so a test that sleeps carries the e2e tag as well. Sleeps in
e2e helpers say what they wait for (`# outside:`).

### The legacy list

**There is none.** `test/legacy_modules.txt` held 0 core, 5 worker and 12 platform modules at ticket 86, each
run alone after every async module and exempt from the rules above; ticket 95 took them off, and then
deleted the file in every project and the mechanism that read it: `ForgeTest.Tier`'s `legacy` field and
`legacy?/1`, the scan's skip, the guard's untraced tests, the write-through of `ForgeTest.Config`, and the
legacy branches of `Forge.TestDirs` and `Forge.TestServers`. `ForgeTest.TierTest` shows `async: false` refused
in every module and `ChildSuiteTest` shows a sync module's run failing. What each of the 17 needed:


- **The mirror push's 500** (`ForgeWeb.GitHttpTest`, `GitLfsHookTest`, `GitLfsMirrorTest`,
  `Forge.MergeTest`, `Forge.DemoTest`). Reproduced first, in a failing test (the first test of
  `GitLfsMirrorTest` made async, with no change to the code: the destination's request, made by the hook's
  `git push`, ended in `DBConnection.OwnershipError` and a 500, for it had no owner). **Two causes**:
  (1) `git receive-pack` hands a hook `GIT_CONFIG_KEY_0` and `GIT_CONFIG_VALUE_0` and **not
  `GIT_CONFIG_COUNT`** (seen with git 2.56.1), so the header `Forge.TestOwnerPlug.git_env/2` set through
  `GIT_CONFIG_COUNT` never reached the hook's push: it now sets `GIT_CONFIG_GLOBAL`, a file in the test's
  directory holding the header, which a hook does inherit (git-lfs reads it too); (2) the fixture that
  pushes through the hooks (`GitFixtures.push_commit_to/4`) did not give its `git` the test's `:git_env`
  at all, nor did the one test that runs the hook by hand. A test that needs the platform's own
  environment (a `FORGE_INTERNAL` it must not leak, `LC_ALL`, `PATH`) sets `:spawn_env` for its own
  processes (`Forge.Git.spawn_cmd/3` puts it beneath what a call passes), where it used to write the VM's.
- **The worker's five** (`ArchiveTest`, `Archive.MountTest`, `Job.CommandTest`, `Job.RunnerTest`,
  `Job.WorkspaceLfsTest`): each set a variable in the VM's environment which a child must inherit.
  `ForgeWorker.Config.spawn_env/0` is that, for the test's own processes: the places a job's child is
  started add it to the child's `:env` (`Port.open` in `Job.Runner` and `Job.Proc.Port`, `git` in
  `Checkout.Git`), and a release compiles it to `[]`. `Archive.Mount` looks for `mount` and `umount` on the
  `PATH` the worker was given (`Config.system_env/1`), and the grant's test gives it an empty environment.
- **The logger's level** (`Forge.CredentialsLogTest`, `ForgeWeb.HealthLogTest`).
  `Logger.put_process_level/2` is not enough, which a first attempt confirmed (the capture saw no
  `[debug]` line: the primary level drops the event before the process is asked). The platform's primary
  level is `:debug` (`config/test.exs`) and **a primary filter** (`ForgeTest.Log`, installed by
  `test_helper.exs`) keeps a line at `:warning` or above and a lower one only from a process that called
  `ForgeTest.Log.watch/0` (a flag in its logger metadata). The platform's unit and integration step took
  186 s with it against 193 s before, in single runs on the command pool.
- **`Forge.Look.GuardTest`**: the guard wraps the endpoint before its owner plug, so it now asks the
  owner plug first (`Forge.TestOwnerPlug.call/2`), and the test's requests carry the header; the token
  is the test's own (`ForgeTest.Config`).

Two things a test run found on the way, in the kit: **a test's directory was named by a per-BEAM counter**
(`forge-test-<n>`), so two BEAMs on one `TMPDIR` (a suite and the child suites and campaigns a test of it
starts) each had a test 1090 and one's cleanup removed the other's files in the middle of its run; the
name carries the OS pid now. And **the registered-name refusal found every test that registered one**: a
named `Agent`, `:"link-#{n}"`, `Process.register(self(), …)`, `ForgeWorker.Update` found by name: each
started unnamed and found through the overlay.

- **The browser tests and the look's watch** (`Forge.Look.BrowserTest`, `InstalledAppTest`,
  `SandboxPagesBrowserTest`, `Forge.Look.WatchTest`). No owner token travelled with a browser, `Forge.Look`
  wrote Wallaby's application environment and read `FORGE_LOOK_CALLER_DIR`, and the watch's handlers and
  table were global. **The browser says whose it is in its user agent** (`Forge.TestOwnerPlug.user_agent/1`,
  a suffix on a headless Chromium agent string that `Forge.Look` writes, `forge-test-owner/<token>`), which is on every request it makes, a service
  worker's and a socket's included, where a header set over the DevTools protocol is on none of those:
  `Forge.TestOwnerPlug` reads it (the header first), the endpoint's `/live` socket carries `:user_agent`
  as connect info in `:test`, and every `live_session` of the router runs `Forge.TestOwnerPlug.on_mount/4` first in `:test`
  (`@owner_mount` in `router.ex`; the line is `[]` in a release) to allow its own process to its test's connection and settings. A test that
  overrides the agent (`installed_app_test.exs`'s iPhone) keeps the suffix. Wallaby is configured **once for
  the suite** (`Forge.Look.install_for_suite/1`, `test_helper.exs`) and a session is started with its own
  capabilities (`Wallaby.start_session(capabilities: …)`); the wait of a query is the suite's 5 s, not a
  test's. `Forge.Look.Watch.install/0` (also `test_helper.exs`) attaches the handlers once and **files every
  event under the test whose process it happened in**; a look listens, drains and stops for its own key.
  What a setup builds is named apart in the suite (`Forge.Look.Setups.name/1`), because two tests building
  `look-game` in transactions that stay open for a whole browser test wait on each other's rows (a deadlock
  found by the first run). The sleeps in these modules say `# outside: Chromium`.

### Placement and tools

`docs/design/testing/` holds the scripts that placed the modules (`tiers_from_probe.py`, `lower.py`,
`demote.py`, `why_e2e.py`, `mkinvoke.py`) and `inventory-86.tsv`, one row per test as of the first
placement. They are history, not a standard; the tiers a module declares are the record.

## Not built yet

- **What the worker's e2e tier still holds that a seam could take.** The inventory says per test why it is
  end to end; the ones whose reason is a real `git` (`Job.WorkspaceTest`, the link's checkout tests) wait for
  a checkout seam that the workspace itself runs on beyond the ticket volume's lifecycle and a command's
  tree, and the explorer (`ExploreTest`, `ExploreEdgesTest`) list real copies, links and a FIFO and sends real `tar`, which no
  in-memory volume reproduces. `CleanupsTest` stays one
  module because the record is the machine's one file and it runs `du`.
  **No campaign has been run per test** (below), and **no harness stand-in has been checked against a real
  Claude Code or Codex**: the parity test holds the two models to each other, not to the harness.
- **The platform's waits and its 64 `@tag tier: :e2e` overrides** that say "to be converted or kept"
  (`rg 'to be converted' platform/test`).
- **The Chromium journeys** (§ When an e2e test is justified): the Chromium tests still start a browser each.
- **A mutation campaign over the platform's moved tests**, and over the worker's per test.

## Not verified here

How the trace session behaves on a machine other than the command pool's; whether the unit and
integration tiers stay as quick as they are with the guard on a busy machine, now that the children of
the followed supervisors are traced in both sessions; **the platform's primary logger level at
`:debug`** on a machine slower than the command pool's (one run, 186 s against 193 s); **the Btrfs
contract on a machine with btrfs under `TMPDIR` other than the pool's**, and on a machine without, where it
skips and says so; and a platform campaign run on a database that is shared with another run (the child
`mix test` uses the suite's own).
