# Testing

The standard for every test in `core`, `worker` and `platform`: which tier it belongs in, how it
gets what it needs without touching anything another test can see, and which checks refuse the
patterns this note rules out. Ticket 86 restructured the suites by it. `CLAUDE.md` § Testing keeps
the rules about *watching a test fail*; this note is where a test is **placed and written**.

**Read § Built and § Not built yet before trusting a sentence below.** This note was written first,
as the standard the migration works towards, and the kit does less than the standard says in the
places those two sections list: where a paragraph says what a check refuses, § Built says whether
the check exists. **A module on a project's `test/legacy_modules.txt` is exempt from every rule
here** (it is e2e, may be sync, may write global state, and is not traced); the lists are **0 core,
5 worker and 12 platform modules**, each needing something the whole VM shares: § Built, The legacy
list, gives each its reason, and each runs alone after every async module.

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
tiered `use`, a database template with `tier: :unit`, and `async: false` **unless the module is on
the project's legacy list**, which is the one thing that lets a sync module exist. `ForgeTest.Formatter` sees every test of every loaded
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
and `$ancestors` (`ForgeTest.Owner`). A legacy test is not traced. A test with a violation fails
when it ends, and the failure names the call site's stack.

| Operation | Seen as | unit | integration | e2e |
|---|---|---|---|---|
| A subprocess: a `spawn`, `spawn_executable` or `fd` port; `:os.cmd` | call on `:erlang.open_port/2` | refused | refused | allowed |
| A socket: a `tcp_inet`, `udp_inet` or `sctp_inet` port (`:socket.open` is **not** seen) | call on `:erlang.open_port/2` | refused | allowed (listeners in this BEAM; the peer is not checked) | allowed |
| A database query | `[:forge, :repo, :query]` | refused | allowed | allowed |
| The file system outside the test's own temporary directories (reads of a loaded application's `priv` excepted) | call on `:file` path functions | refused | refused | allowed |
| Reading the `:forge`, `:forge_worker` or `:forge_core` application environment | call on `:application.get_env` and kin | refused | allowed | allowed |
| Reading the system environment (`TMPDIR`, `TMP`, `TEMP` excepted) | call on `:os.getenv` | refused | allowed | allowed |
| **Writing** the application environment, the system environment, `:persistent_term`, a telemetry handler, the logger's configuration or handlers, `Mix.shell/1`, the working directory (`:file.set_cwd/1`) | call | refused | refused | refused for a module not on the legacy list |
| `Process.sleep/1`, `:timer.sleep/1` | call | refused | refused | allowed, with `# outside:` |

Paths are compared after resolving symlinks in the part that exists, because the operation follows
them. Process-level logger settings (`Logger.put_process_level`, metadata) stay allowed.

**A unit test that needs a file of the repository** (a fixture, a workflow in `.forge/`, a note)
reads it at compile time into a module attribute: that happens in the compiler, not in a
test-owned process.

**Unattributed events.** An event whose opener died before the tracer read its `$callers` belongs to
no test. The owner of a process is cached the first time an event of it is attributed, which
answers for a task that opens a port and exits; one that does nothing else first is missed. **Nothing
fails or warns for an unattributed event in a normal run** (`Guard.unattributed/0` is read only by
a probe's report): that is a limit of attributing by process, written here so nobody trusts the
guard for a process it did not follow.

## The source scan

The guard sees what happens; `ForgeTest.SourceCheck` reads every `test/**/*_test.exs` for what must
not be written at all, and one unit test per project calls it (`Forge.AsyncStateTest`,
`ForgeWorker.AsyncStateTest`, `ForgeCore.AsyncStateTest`). It refuses `async: false`, `group:` and
`use ExUnit.Case`, the write forms (`Application.put_env`, `System.put_env` and their relatives,
`:persistent_term.put`, a telemetry attach, the logger's configuration, `Mix.shell/1`),
`Process.sleep`, `:timer.sleep` and `refute_receive` in a unit or integration module (`receive … after` is **not** scanned), an e2e
module whose `@moduledoc` has no paragraph starting `**Why end to end.**`, and an e2e
`Process.sleep` without a `# outside:` comment on its line or the line before. The scan skips what is between a pair of triple quotes, and a file that holds a legacy module.
Its patterns have tests (`ForgeTest.SourceCheckTest`); only the write forms and the sync and sleep
ones are covered, not each refusal.

## No global state

A test never writes what another test reads. **Built for the application environment, in the platform and in the worker** (§ Built): what production code reads from it goes through `Forge.Config.get_env/2`, which in
`:test` asks `ForgeTest.Config` first. The worker's is `ForgeWorker.Config.get_env/2` and **its system-environment reads go through the overlay too**: `:system_env`, a map the test sets for itself (`ForgeWorker.Config`). *Not built*: the same for the platform's system environment, and for a variable a child process must inherit (the reason five worker modules still run alone).

| The overlay holds | A unit test | An integration or e2e test |
|---|---|---|
| a value this test set | that value | that value |
| nothing | the code's **default**, never the environment | the application or system environment |

A test sets a value for its own processes with `ForgeTest.Config.put(app, scope, value)` (the
worker's system environment is `:system_env`, a map; there is no `put_env/2`); the owner is found through `$callers`, so a process the
test starts sees it and no other test does. The hook is compiled with
`Application.compile_env(app, :test_overlay)`, which `config/test.exs` sets, so in a release it
compiles to nothing. The platform's case templates point the store, the jobs' data directory and the
repositories at the test's own temporary directory by default, for a module not on the legacy list
(`Forge.TestDirs`).

**The rest of this section is the standard and is not built**: the owner plug exists for git over HTTP
and the endpoint (§ Built), not for LiveView or a browser; the router and the overlay for named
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

**The database across processes the test does not start (not built).** In test only, the endpoint's owner plug
and LiveView's `on_mount` read an owner token (a header, the user-agent, or the connection's
`connect_info`) and call `Ecto.Adapters.SQL.Sandbox.allow/3` and `ForgeTest.Owner.allow/2` for the
request's process. A subprocess that calls the platform (git over smart HTTP) sends the token with
`-c http.extraHeader=…`; Chromium sends it through the session's metadata.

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

To add a seam: write the behaviour with the question's name, move today's code to its real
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

Thousands of moved tests cannot each take a commit and a run. `FORGE_MUTATE=<campaign>#<id>` makes
`test_helper.exs` read the campaign entry (`test/mutations/<area>.exs`: a `file`, an exact `find`
that must occur once, a `replace`, and the guarding test files) and recompile the module with the
mutation before any test runs. A campaign's driver is an e2e module tagged `mutation: <area>`,
excluded by default, that runs each entry as a `mix test` child and fails if one survived. **Limit:**
a mutation of a macro, or of code evaluated at compile time, needs a commit and a plain run.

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

## Patterns that are refused

| Pattern | Refused by |
|---|---|
| a module with no tier, two tiers, or an unknown one | the template (compile time), the formatter |
| `async: false` (outside the legacy list), `group:`, `use ExUnit.Case` | the template, the scan, the formatter |
| a subprocess, database or socket outside the tier's allowance | the guard, at the call |
| writing the application or system environment, `:persistent_term`, a telemetry handler, the logger's configuration | the guard, and the scan |
| reading the application or system environment in a unit test | the guard |
| `Process.sleep`, `:timer.sleep`, `refute_receive` in unit or integration | the guard (sleep) and the scan (`receive … after` is *not built*) |
| an e2e module with no `**Why end to end.**` paragraph | the scan, for a module not on the legacy list |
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
  `set_on_spawn`); tracing every process in the VM made a suite several times slower. It does not
  follow a process of a *legacy* e2e test at all. A path is resolved by asking the file system about
  the last name only, the directories being cached (`ForgeTest.Owner.resolve/1`).
- **Does not see**: `:erlang.register/2` and `:global.register_name/2`, writes through a process the
  test did not start and that has no `$callers` (the endpoint's own), and whatever is done before
  the guard starts (the application's boot).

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
- A module on the legacy list also gets the value in the application environment, and has the old one
  back when its test ends; a module off the list does not, which is what makes it async-safe.
- The worker's system environment reads `:system_env` (a map the test sets for itself) before the
  VM's, and `Exec.inherited_env/0` honours it, so a test hands a `tar` or a fake `nix` a `PATH` of
  its own. `Forge.Git.Cli.run/3` and the smart-HTTP backend add `:git_env`; an e2e test uses it to
  send its own `X-Forge-Test-Owner` on every request git makes.
- `Forge.Config.remember/2`, `remembered/2`, `forget/1` (and the worker's) are `:persistent_term` in
  a release and the test's own in `:test`. A telemetry handler is attached with `ForgeTest.Telemetry`,
  a router that calls it only for its test's events.
- A test not on the legacy list gets its own store, data and repository directories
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
  `Forge.TestServers.start_server!/2`; a legacy module gets the named one.
- `Forge.TestOwnerPlug` (the endpoint has it in `:test` only) reads `X-Forge-Test-Owner` and allows
  the request's process the test's database connection and settings. It covers git over HTTP;
  LiveView and a browser have no owner token.
- A task a server starts carries `$callers` (`ForgeWorker.Archive.Server`), and a worker
  conversation is told who started it (`Conversation.init/1` puts the link in its `$callers`).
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
- It raises `Forge.Git.Memory.Unsupported`, never guessing, for: a change set with both a deletion and
  an addition (a rename), a `.gitattributes`, a change git may place a line up or down from where
  Memory would, a path git quotes, a side that deleted a file and added another, a path that is a file
  on one side and a directory on the other, no or several merge bases, a merge commit in a history walk,
  and a change over 2,000 lines to search.
- `Forge.Git.BackendContract` is `use`d by `Forge.Git.MemoryContractTest` (unit) and
  `Forge.Git.CliContractTest` (e2e), so both backends answer the same cases.
- `Git.run/3` on a repository in memory raises. Its callers outside `Forge.Git.Cli` are the release
  tags (`Forge.ReleaseRecords.Tag`), `Forge.Git.Lfs.in_use/1` and the hooks' `head/2`.

### One test of a lower module may be e2e

`@tag tier: :e2e` on a test, with a comment above it starting `# Why end to end:`, makes the guard
judge that test as e2e and `--include tier:e2e` select it. The formatter allows the tag only for
`:e2e`, and the scan refuses it with no comment. Many carry "the real git command line, or a wait the
guard sees; to be converted or kept", which is a debt and not a reason.

### Waits still to be converted

`# to be converted: …` on or above a wait marks it. The scan accepts and counts such a line
(`ForgeTest.SourceCheck.debt/1`) and refuses an unmarked `Process.sleep`, `:timer.sleep` or
`refute_receive` in a unit or integration test. The guard still refuses a sleep a test makes in its
own process whatever the comment says, so a test that sleeps carries the e2e tag as well. Sleeps in
e2e helpers say what they wait for (`# outside:`).

### The legacy list

`test/legacy_modules.txt` in each project: **core 0, worker 5, platform 12** modules, each run alone
after every async module, exempt from the rules above, and each needing something the whole VM shares.

- Platform: `Forge.CredentialsLogTest` and `ForgeWeb.HealthLogTest` (the logger's level);
  `Forge.Look.WatchTest` (global telemetry and logger handlers); `Forge.Look.BrowserTest`,
  `InstalledAppTest` and `SandboxPagesBrowserTest` (Chromium and the real endpoint need the suite's
  shared database connection: no owner token travels with a browser); `Forge.Look.GuardTest` (sets the
  look token in application environment the whole endpoint reads); `ForgeWeb.GitHttpTest`,
  `GitLfsHookTest` and `GitLfsMirrorTest` (they set `LC_ALL`, `PATH` or the platform's environment, and
  a mirror push made by a hook ends in a 500 under async: the owner token did not reach it through
  `git_env`, and the cause was not found); `Forge.MergeTest` and `Forge.DemoTest` (one test each pushes
  to a mirror by that hook).
- Worker: `ForgeWorker.ArchiveTest`, `Archive.MountTest`, `Job.CommandTest`, `Job.RunnerTest` and
  `Job.WorkspaceLfsTest` (one or two tests each set the worker's real process environment, which a
  child must inherit).

### Placement and tools

`docs/design/testing/` holds the scripts that placed the modules (`tiers_from_probe.py`, `lower.py`,
`demote.py`, `why_e2e.py`, `mkinvoke.py`) and `inventory-86.tsv`, one row per test as of the first
placement. They are history, not a standard; the tiers a module declares are the record.

## Not built yet

- **The 12 and 5 legacy modules above**, each a cause named there: an owner token for a browser and for
  a hook's mirror push, the logger without a global level, and the worker's process environment through
  a child. Deleting the legacy mechanism needs them gone.
- **The worker's seams** (the job's process, the checkout, `Volume`): the worker's e2e tier is still
  about 900 tests.
- **Time**: the marked waits, the `refute_receive` calls and the sleeps in tests
  (`rg 'to be converted'`, `rg refute_receive`, `rg 'Process.sleep'` count them).
- **The Chromium journeys** (§ When an e2e test is justified): the Chromium tests still start a browser each.
- **The mutation runner** (§ Mutation runner) and its campaigns. The moved tests were not
  mutation-checked as a population.
- **`ForgeTest.Case.project_app/0`** returning nil has no test of its own, and `Forge.Server.resolve/1`
  reads `Forge.Config.get_env(module, module)`.

## Not verified here

How the trace session behaves on a machine other than the command pool's; whether the unit and
integration tiers stay as quick as they are with the guard on a busy machine; `ForgeTest.Guard` on a
test that starts a process through `Task.Supervisor` with no `$callers` (the platform's
`Git.Tokens.touch` is one) — such a process is not attributed.
