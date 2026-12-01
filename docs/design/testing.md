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
5 worker and 12 platform modules** at the end of ticket 86's attempt 9 (they were 5, 44 and 218 when
the kit first landed). **What is on them now is no longer "not yet migrated" but "needs something the
whole VM shares"**: § Built, attempt 8 lists each with its reason, and each runs alone after every async
module, as it always did.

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
`:test` asks `ForgeTest.Config` first. The worker's is `ForgeWorker.Config.get_env/2` (attempt 4), and **its system-environment reads go through the overlay too**: `:system_env`, a map the test sets for itself (attempt 8; `ForgeWorker.Config`). *Not built*: the same for the platform's system environment, and for a variable a child process must inherit (the reason five worker modules still run alone).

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
and the endpoint (§ Built, attempt 5 and 8), not for LiveView or a browser; the router and the overlay for named
processes and `:persistent_term` exist for what attempt 5 listed (§ Built).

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

Ticket 86 built the kit and put the suites on it. Each item below was run by the gate on the command
pool, except where it says otherwise.

- **The kit** (`core/test/shared`, `ForgeTest.*`; worker and platform reach it through a symlink,
  `test/shared`, because Mix will not compile a path outside the project): `Case` and `Tier` (the
  `tier:` option, the compile-time refusals), `Owner` (which test a process came from, through
  `$callers`, `$ancestors` and an explicit `allow`), `Guard` (the tracer), `Formatter` (a module with
  no tier, a test tagged otherwise, a module that is not async), `SourceCheck` (the scan, run at
  compile time by one unit test per project), `Config` (the overlay). Their own tests are in core
  (`ForgeTest.*Test`), and `ForgeTest.ChildSuiteTest` runs a small suite in a child BEAM that does
  what each tier forbids and asserts the exit status.
- **The guard sees**: a program or a socket started (`erlang:open_port/2`), a database query (the
  repository's telemetry event, from the process that made it), a path outside the test's own
  directory, a read of the `:forge`, `:forge_worker` or `:forge_core` application environment, a read
  of the system environment, a write to global state, and a sleep. **The tracer follows only the
  processes of a test** (`ForgeTest.Guard.watch/2`, with `set_on_spawn`): tracing every process in
  the VM made a suite several times slower. It does not follow a process of a *legacy* e2e test at
  all. Resolving a path asks the file system about the last name only, the directories being cached
  (`ForgeTest.Owner.resolve/1`): without that the platform's integration tests waited 69 s in all
  for the tracer, and 0.8 s with it.
- **Not seen by the guard** (written down because a reader will assume otherwise): `:erlang.register/2`
  and `:global.register_name/2` (not traced, so a test that starts a globally named process is not
  refused), writes through a process the test did not start and that has no `$callers` (the
  endpoint's own), and whatever is done before the guard starts (the application's boot).
- **The gate and the `test` command** by tier, on the files that declare it (`bin/lib/tier-files.sh`),
  unit and integration in one BEAM and e2e after them; `ForgeTest.Formatter` prints each tier's count
  and time, and how long the tests waited for the tracer.
- **The overlay**: `Forge.Config.get_env/2` replaces `Application.get_env(:forge, …)` at every
  runtime read in `platform/lib` (26 files; the boot reads in `application.ex`, `Release`, the mail
  address and the push keys are left), and `ForgeTest.Config.put/3` is what a test calls where it
  called `Application.put_env(:forge, …)` — 130 test files now name `ForgeTest.Config`. **A module on the
  legacy list gets the value in the application environment as well**, and has the old one back when
  its test ends, so that it behaves as it did; a module taken off the list does not, which is what
  makes it async-safe. A test not on the list also gets its own store, data and repository
  directories (`Forge.TestDirs`).
- **The placement**: every module declared `tier: :e2e` and went on its project's
  `test/legacy_modules.txt`; a probe run (`test/probe.flag`, `ForgeTest.Guard.probe?/0`) then saw what
  each did, and `docs/design/testing/tiers_from_probe.py` moved those that did nothing a lower tier
  forbids; `demote.py` returns a module a real run refused. Two lists of modules the script skips
  (modules that run migrations; `stay_e2e.txt`).
- **The inventory** (`docs/design/testing/inventory-86.tsv`, from `inventory.py`): one row per test.

## Built, attempt 4: the first seam, the worker's overlay and 56 modules lower

- **The platform's git seam, for four of the six groups.** `Forge.Git` is a facade over a
  `Forge.Git.Backend` behaviour; `Forge.Git.Cli` is today's code and the only backend a release has;
  `Forge.Git.Memory` (`test/support/git/`) is the in-memory one. Which answers is decided by the
  repository's *path* (a path the in-memory store holds is Memory's), so a LiveView or a task no test
  started reaches the same repository. Memory answers: the repository and its first commit, content
  at a commit, branch tips, history, **the patch text of a diff** (`Forge.Git.Memory.Patch`: 14 changes
  were compared byte for byte with real git before it was wired, by `docs/design/testing/patch_corpus.exs`
  (modify, append, add, delete, two hunks far apart and near, no newline at the end, binary, empty
  file, function context, a Unicode path), and the contract suite holds some of them), **the repository's own configuration** (`config_get`, `config_put`, `config_list`,
  `config_remove_section`, which the mirrors are kept in) and **a merge** (`merge_tree`,
  `commit_tree`, and `^2` for a second parent). It raises `Forge.Git.Memory.Unsupported`, never
  guessing, for: a change set with both a deletion and an addition (a rename), a `.gitattributes`,
  **a change git may place a line up or down from where Memory would**, a path git quotes, **a merge
  where both sides changed one file** (git may merge their lines), a side that deleted a file and
  added another, a path that is a file on one side and a directory on the other, no or several merge
  bases, a merge commit in a history walk. `Forge.Git.BackendContract` (one module of tests) is
  `use`d by `Forge.Git.MemoryContractTest` (unit) and `Forge.Git.CliContractTest` (e2e), and both
  passed in the gate on the command pool (the memory one in the unit and integration step, the real one in e2e).
- **`Git.run/3` on a repository in memory raises.** The callers of it left in `platform/lib` outside
  `Forge.Git.Cli` are the release tags (`Forge.ReleaseRecords.Tag`), `Forge.Git.Lfs.in_use/1`
  (`git lfs ls-files`) and the hooks' `head/2`, which only a Cli repository's creation reaches.
- **The worker's overlay**: `ForgeWorker.Config.get_env/2` replaces `Application.get_env(:forge_worker,
  …)` at every runtime read in `worker/lib` but the boot read of `:connect` in `application.ex`, and
  the system-environment reads in `ForgeWorker.Config` answer nothing for a unit test with nothing
  set. 16 test files and three support files name `ForgeTest.Config` where they wrote the application
  environment. `ForgeWorker.Fixtures.tmp_dir/1` makes its directory under the one the guard allows
  the test.
- **Placement**: core has **no module on its legacy list** (four read their repository files when
  the module compiles, and `MixCacheTest` is e2e with its paragraph); the worker has 39 and the
  platform 171. Out of e2e: 992 core tests are unit; the worker has 95 unit and 25 integration of
  1,077; the platform 391 unit and 1,112 integration of 5,739 (the count includes the contract suite
  once for each backend). 47 platform modules are integration that were not (and 4 core and 5 worker modules left the list, for 56 in all), placed by a probe and
  then run for real, and 40 more that the probe placed there and a real run refused (it saw
  Memory's refusals, the system temp directory, the upload directories, a migration, a database
  owner) went back with `demote.py`.
- **The inventory** was regenerated from the final tiers (`inventory.py`, three listings).

## Built, attempt 5: the platform's integration tier, one test at a time, the servers a test starts

Run by the gate on the command pool unless it says otherwise.

- **One test of a lower module may be end to end.** `@tag tier: :e2e` on a test, with a comment above
  it starting `# Why end to end:`, makes the guard judge that test as e2e and `--include tier:e2e`
  select it; the formatter allows the tag only for `:e2e`, and the scan (`ForgeTest.SourceCheck`)
  refuses the tag with no comment. It exists so that a module with three tests that need real git
  keeps its other eighty in the integration tier. 124 platform tests and 4 worker tests carry it;
  most say "the real git command line, or a wait the guard sees; to be converted or kept", which
  is a debt and not a reason (`docs/design/testing/override_e2e.py` wrote them from a run's failures).
- **A wait that is still to be converted is marked where it is**: `# to be converted: …` on the line
  above (or on it). The scan accepts and counts such a line (`ForgeTest.SourceCheck.debt/1`: 109 in
  platform and worker tests when it was written, 111 after attempt 8), and refuses an unmarked `Process.sleep`, `:timer.sleep` or
  `refute_receive` in a unit or integration test. **The guard still refuses a sleep a test makes in
  its own process** whatever the comment says, so a test that sleeps carries the e2e tag as well.
  This is the C9 work not done, written down in the tests that need it.
- **The git seam grew**: `Forge.Git.install_hooks/2` (the hooks and the configuration they read;
  memory records the default branch), `merge_tree` merges **a file both sides changed**
  (`Forge.Git.Memory.Merge3`: two changes conflict when they overlap or touch, unless they are the
  same change; a binary file conflicts; a change git may place a line up or down is refused), and the
  in-memory diff takes off the shared head and tail and **refuses a change over 2,000 lines to
  search** (`Forge.Git.Memory.Patch.script/2`). The contract suite holds each (the merge cases and
  `install_hooks`); `MemoryTest` holds the refusals. The merge cases ran against memory in the gate
  and against real git in the e2e tier only in the attempt-5 `check`, which passed.
- **Servers a test starts for itself.** `Forge.Server` (`Scheduler`, `MergeQueue.Runner`,
  `Push.Watch`, `Schedules.Runner`, `Push.Digest`): `name: nil` and `callers: [test]` make a server
  that belongs to its test (the sandbox, the guard and the overlay see it), and `tick/0`, `kick/1`
  and `sync/0` find it through the overlay. `Forge.TestServers.start_server!/2` is how a test
  starts one; a module still on the legacy list gets the named one it always had.
- **Caches and the fake provider in the overlay.** `Forge.Config.remember/2`, `remembered/2`,
  `forget/1` (and `ForgeWorker.Config`'s) are `:persistent_term` in a release and the test's own in
  `:test`; `Forge.Provider.Fake` moved to `test/support` and keeps its state in the overlay. A
  telemetry handler is attached with `ForgeTest.Telemetry` (a router that calls it only for its
  test's events; it has a test of its own).
- **`ForgeTest.Config.put` from a process no test owns does nothing.** An `on_exit` that restored
  "the previous value" wrote the test's own temporary directory into the application environment
  for every later test; that was most of what failed in the first integration runs.
- **`Forge.TempFile`** replaces `Plug.Upload.random_file/1` and the system temp directory for
  uploads and downloads (root: `Forge.Config` `:tmp_root`, the test's own directory in a test).
- **A request carries its test**: `Forge.TestOwnerPlug` (the endpoint has it in `:test` only) reads
  `X-Forge-Test-Owner`, which `git` sends (`-c http.extraHeader=…` in `FakeWorker` and `job_git`),
  and allows the request's process the test's database connection and settings. This is the
  "owner plug" the note called not built, for git over HTTP; LiveView and a browser still have none.
- **Fixture files are read when a test module compiles** (`@workflow_text`, `Forge.ForgeFixtures.workflow_yaml/0`),
  not by the test.
- **`repos_dir` is the partition's** in `config/test.exs`. The `ticket/1 already exists` failure of
  `Forge.Look.BrowserTest` was **two partitions sharing `tmp/repos`**: each Look setup removes and
  makes `look-text.git`, and two partitions did it at once.

**The figures** (the command pool; five green `check`s on the final tree, with eight seeds each, 695 to 743 s
whole against 901 s at the base): unit core 996 tests, 5 s; unit and integration worker 172 tests (95 unit, 77
integration), 7 s; unit and integration platform **4,922 tests (405 unit, 4,517 integration; the contract suite
counted once for each backend) in 162 to 167 s**; e2e core 14 tests, 6 s; e2e worker 897 tests (and 4 tagged
tests of lower modules), 155 s; e2e platform 238, 212 and 247 e2e tests beside 59, 38 and 44 integration modules'
tagged ones, in three partitions, 223 to 269 s. Coverage 98.39 / 93.27 / 93.24, floors 98 / 93 / 93.
Legacy lists: core 0, worker 33, platform 53 modules.

## Built, attempt 8: the legacy modules, one cause at a time

Run by the gate or the `test` command on the command pool unless it says otherwise. **The pinned `test`
command is the base's** (a ticket's workflow is read at the commit it was pinned at), so it does not know
a tier word: the tiers were run by passing `--exclude test --include tier:<t>` and the files that declare
the tier (`docs/design/testing/mkinvoke.py` writes the invocation).

- **The lists went from 53 platform and 33 worker modules to 12 and 6.** Every other legacy module is now a plain
  module of its tier: async, judged by the guard, scanned, and with a `**Why end to end.**` paragraph in its moduledoc if
  it is e2e (75 paragraphs written by `docs/design/testing/why_e2e.py`, one reason per file). A module that was e2e and sync
  became e2e and async (`lower.py <project> e2e`); a module that did nothing a lower tier forbids went to the integration tier
  (`lower.py <project> integration`) and 28 of 37 tried that way in this attempt came back for a reason named below or in § Built, attempt 5.
- **Migration tests have a database of their own.** `Forge.Migrations.own_database/0` makes a database, starts a
  repository on it for the test's process (`put_dynamic_repo`), migrates it and drops it after; `back_to/1` and `up_to/1` run on that repository, and `Forge.Release.migrate/0` is
  called as it is: it finds the process's own repository (a first version gave it a `dynamic_repo:` option, and a mutation
  that took the option away survived, so it was removed). Eight modules (the backfills, the retention, usage and
  job timeout migrations, `Forge.ReleaseMigrateTest`) no longer roll the suite's schema back under the other tests, which
  is what had made their first attempt in the integration tier fail 2,358 tests with a missing column.
- **`mix forge.*` tasks print through `Forge.CLI.shell/0`**, which is `Mix.shell/0` unless the calling process has its own
  (`Process.put(:forge_shell, Mix.Shell.Process)`); `Forge.CLI.boot/0` no longer writes the application environment when
  the application is already running. Seven task modules are plain e2e modules.
- **`config/runtime.exs` is read in a VM of its own** (`Forge.RuntimeConfigRead`, `ForgeWorker.RuntimeConfigRead`): the
  child sets the variables the test names, and no variable is set in the suite's VM.
- **The worker's system environment and git's** go through the overlay: `ForgeWorker.Config` reads `:system_env` (a map
  the test sets for itself) before the VM's, and `Forge.Git.Cli.run/3` and the smart-HTTP backend add `:git_env`. An e2e test
  has `git_env` set to send its own `X-Forge-Test-Owner` on every HTTP request git makes
  (`GIT_CONFIG_COUNT`), and `Forge.TestOwnerPlug` takes the first of several.
- **Source scans and the version file are read when the test compiles** (`Forge.SourceTree`): `ForgeWeb.SourceGuardTest`,
  `AuthorizationInventoryTest`, `AssertionProbeTest`, `WorkflowMapTest` and the frame's version test touch no file at run time.
- **A task a server starts tells who called it.** `ForgeWorker.Archive.Server` put `$callers` on the process that fetches, so the
  request options a test gives its server reach it; without it 21 tests fetched from a real host and timed out.
- **The frame's announcements are filtered by project and chat** (`ForgeWeb.FrameTest`): the topic is every test's.
- **What still runs alone** (`test/legacy_modules.txt`), each with what it needs of the VM:
  `Forge.CredentialsLogTest` and `ForgeWeb.HealthLogTest` (the logger's level for a line another process writes),
  `Forge.Look.WatchTest` (the global telemetry and logger handlers the look tool attaches),
  `Forge.Look.BrowserTest`, `InstalledAppTest` and `SandboxPagesBrowserTest` (Chromium and the real endpoint need the suite's shared
  database connection: no owner token travels with a browser), `Forge.Look.GuardTest` (no browser: it sets the look token, which is
  application environment the whole endpoint reads), `ForgeWeb.GitHttpTest`, `GitLfsHookTest` and `GitLfsMirrorTest`
  (they set `LC_ALL`, `PATH` or the platform's own environment, and a mirror push made by a hook ends in a 500 under async: the
  owner token did not reach it through `git_env` and the cause was not found), `Forge.MergeTest` and `Forge.DemoTest` (one test each
  pushes to a mirror by that hook),
  and in the worker `ForgeWorker.ArchiveTest`, `Archive.MountTest`, `Job.CommandTest`, `Job.RunnerTest` and `Job.WorkspaceLfsTest`
  (one or two tests each set the worker's real process environment, which a child must inherit) (`ForgeWorker.LinkTest`, which attempt 8 left here, is async since attempt 9:
  § Built, attempt 9).
- **Waits.** Three sleeps in e2e helpers say what they wait for (`# outside:`), three more are marked `# to be converted:`, and thirteen
  `refute_receive` lines on a synchronous stub (twelve in the Hetzner build test, one in the health test) became `refute_received`.
  112 lines in all still say `# to be converted:` (111 at the end of attempt 8, and `LinkTest`'s poll is one more).

## Built, attempt 9: `ForgeWorker.LinkTest` runs beside the others

`LinkTest` is 221 e2e tests and was **212 s of the worker's e2e tier's sync time** (the tier's whole
`Finished in` line read 311 s, 99 s of it async). It is async now, and the same tier reads **149–152 s, 131–134 s of it async and 18 s sync**
(two runs, seeds 1 and 2, command pool; the other five sync modules are what is left of the 18). What it needed, none
of which is `LinkTest`'s alone:

- **The link's name is an option** (`Link.start_link(name: …)`, the module's name by default, which is what the release
  and every other reader uses). A test starts its own under a name it makes, and puts it as `:link` for its own processes,
  which is where `ForgeWorker.Log` already looked.
- **A conversation is told who started it**, as a `Task` is: `Conversation.init/1` puts the link in its `$callers`. A conversation
  is a `GenServer` under a `DynamicSupervisor`, so nothing led from it to the test whose settings (`platform_url`, the harness
  options) it reads, and most of attempt 8's 46 failures were in the `a conversation` tests, one reading none.
- **The cleanup kills this test's jobs, not every job**: the children of `ForgeWorker.TaskSupervisor` and
  `ForgeWorker.Job.Supervisor` are the application's and every test's jobs run in them, and the filter is `ForgeTest.Owner.owner/1`.
- **Two tests that added a global `:logger` handler read the log through `ExUnit.CaptureLog` instead** (the guard refuses the
  handler): the warm build that could not be kept, whose line is written before the result is pushed, and the runner that
  crashes before it spawns, which waits for the crashed process to be gone (the crash report is written by it, as it goes) and
  not for the job's `failed`, which comes only when its wall clock ends.
- Two `Process.sleep(100)` that stood for "the link has dealt with what it was sent" are a `:sys.get_state/1` on the link, which
  answers after them; one poll (`wait_until/2`) is marked `# to be converted:`.
- **Two flakes found by the gate's three runs and fixed.** The migration modules compiled and forgot a migration's module
  outside the lock that serialises the migrator, so one test purged a module another was running (`TicketTakeovers.__migration__/0`
  undefined, in a different module each run): `Forge.Migrations.back_to/1` and `up_to/1` now forget and run in one lock, and
  `Forge.Migrations.locked/1` is what a test that calls `Forge.Release.migrate/0` on a database that is behind takes (`ReleaseMigrateTest`; `ReleaseTest`'s call on one that is up to date compiles nothing). And `ForgeWeb.FrameTest`'s
  "recounts at most once a second" read `tickets` when the projects page reloaded for the fixture's own announcement, a read
  that arrives when the process pleases: the three tests that count the frame's reads watch `/projects/new`, which hears no ticket.
- **Mutations watched failing in this attempt**: `Conversation` without its `$callers` and `Link` ignoring its `name` option
  (`LinkTest`: 59 of the 224 tests the run counted fail — the conversations' tests and the machine's-log tests, which find the link through the name);
  the frame recounting on a throttled change and no longer filtering by the viewer's projects (both in one run, `FrameTest`: 3 fail — "recounts at
  most once a second", "a busy second's end schedules the next one", "a change in another project costs no read"). **Not
  mutated**: the cleanup's filter on this test's jobs (a job outliving its test is noise, not a failure), the migrations' lock (a
  race, which no test can be made to lose on purpose), and the two tests that moved from a logger handler to `capture_log`.

## Built, attempt 10: what the first review found

The review of attempt 9 found new code no test could fail and rules of the kit that nothing noticed being removed. Each is a test now,
and each was **seen failing under its break** (seven breaks, run once together and the `forget` cast again alone, because the reaper's
other break had hidden it):

- `Forge.TempFileTest`: a file goes when the process that asked for it dies (`Forge.TempFile.Reaper`'s `:DOWN` removing nothing fails
  two tests), a process's every file goes and another's does not, and a file its owner deleted is forgotten, so a new file at that path
  survives the death (the `forget` cast doing nothing fails that one). The request paths delete their own files, which is why theirs
  passed with the reaper broken.
- `ForgeTest.GuardTest`: the file rule is refused in unit **and** integration tests (`tier in [:unit]` fails the integration one), an
  open in `:append` mode is a write (without it, the open-in-a-write-mode test fails). The rule resolves symlinks, which is file system
  work, so the test checks it from a process no test owns.
- `ForgeTest.OwnerTest`: a process with only `$callers`, as a `Task.Supervisor` child has, belongs to its caller's test (dropping the
  `$callers` half fails it; `Task.async` sets `$ancestors` too, which is why the old test could not tell).
- `Forge.ConfigTest` and `Forge.ConfigIntegrationTest`: a unit test with nothing set gets the default and an integration test the
  application's environment (the `:default` branch reading the environment fails the first).
- **Core has no integration tier and now refuses one**: `ForgeTest.Case.allowed_tiers/1`, read from the project being compiled
  (`:forge_core` is unit and e2e), because `bin/check` runs core as those two and a core file of the third was counted and run by no step.
  Dropping the clause fails `ForgeTest.TierTest`.
- `ForgeTest.Formatter`'s async and group check is an equivalent mutant (`Tier.parse!/4` refuses `group:` in every module and `async: false`
  in any not on the legacy list): said at the code.
- Two notes corrected: this note said the system environment had no overlay (the worker's has `:system_env`), and
  `ForgeWeb.ArtifactBytes` said `Plug` deletes the file.

## Built, attempt 11: what the second review found

- **The guard watched the application environment of one app, not three.** `ForgeTest.Guard` installed its patterns for
  `application:get_env/2,3`, `fetch_env/2` and `get_all_env/1` in a loop over `[:forge, :forge_worker, :forge_core]`, and each call
  replaced the function's match spec, so only the last app was watched: a unit test reading `:forge`'s or `:forge_worker`'s
  environment passed, in both projects, from the day the guard was written. It is **one call per function with a clause per app**
  now (`install_app_env/2`). `ForgeTest.ChildSuiteTest` has a unit module reading each app and each of the four functions in a child BEAM
  with the tracer on, and fails when one is not named; **seen failing** with the loop put back.
- **What that showed**: 164 platform and 17 worker unit tests failed at once, from two readers and no test of its own. `ForgeTest.Config.get_env/3`
  (what a test, `Forge.TestDirs.own/0` and `Forge.FakeIssuer.install/1` call to build on a value) read the application's environment whenever the
  test had set nothing, **also in a unit test**; it gives the default there now (`:default`), as the production hook does. `Forge.ConfigTest`'s own
  first line read `:forge`'s environment, and no longer does: that the environment says `[inline: true]` is `Forge.ConfigIntegrationTest`'s.
  The platform's and the worker's unit tiers, and core, pass with the guard seeing all three apps.
- **A guard test waited on ExUnit's 100 ms** (`ForgeTest.GuardTest`'s check from a process no test owns; 3 of 8 runs failed on a loaded
  machine): it waits for the process to be gone, with no clock. Six runs of the file at six seeds passed.
- **Not changed**: `Forge.Server.resolve/1` reading `Forge.Config.get_env(module, module)`; and `ForgeTest.Case.project_app/0` returning nil
  has no test of its own (the `use` path is checked by hand).

## Built, at the merge of 0.29.1: ticket 84's tests

Ticket 84 (*Looking into a copy*, 0.29.0) landed while this ticket waited, with 20 new test modules written
to the old rules (`use ExUnit.Case`, `async: false`, `Application.put_env`, `System.put_env("PATH")`,
sleeps), and production reads of its new settings straight from `Application.get_env`. The merge put
them on the kit rather than on the legacy lists, which did not grow:

- **The settings** ticket 84 added (`:explore_answer_ms`, `:explore_module`, `:command_lines_drop_ms`,
  `:command_times_limit`; the worker's `:explore_progress_ms`, `:explore_hold_renew_ms`, `:holds_ms`,
  `:copy_sizer`, `:hold_ms`, `:lines_stream`, and `:push_patience_ms` from 0.29.1) are read through
  `Forge.Config` and `ForgeWorker.Config`. `Forge.Jobs.Lines.drop_later/1` reads its delay in the caller
  and hands it to the table's process, which belongs to no test.
- **`Forge.FakeExplore`** keeps its copy in the test's overlay, and in the application's environment only
  for a look, which no test owns; its gate lets a waiting question go by a message, not a 10 ms poll.
- A wait on the answer time that nothing is going to answer is `:explore_answer_ms` 0, so no time
  passes; the three tests that need a real timer (the lines' drop, twice, and progress putting off the
  answer time) are `@tag tier: :e2e` with their waits marked `# to be converted:`.
- The worker's modules: `ForgeWorker.Config.system_env/1` gives `Exec.inherited_env/0` a test's
  `:system_env`, so a test hands a `tar` or a fake `nix` a `PATH` of its own without writing the VM's.

## Not built yet

- **The 12 and 5 modules above**, each a cause named there: an owner token for a browser (the user agent) and for a hook's mirror push,
  the logger without a global level, and the worker's process environment through a child.
- **The worker's seams** (the job's process, the checkout, `Volume`): the worker's e2e tier is still 897 tests.
- **Time**: 112 marked waits, 101 `refute_receive` calls (189 lines of the tests name it, comments included) and 52 sleeps across the three projects' tests.
- **The Chromium journeys** (§ When an e2e test is justified): the Chromium tests still start a browser each.
- **The mutation runner** (§ Mutation runner) and its campaigns; **the moved tests were not mutation-checked as a population**, and
  the inventory (`docs/design/testing/inventory-86.tsv`) describes attempt 4's tiers.
- **Deleting the legacy mechanism**, which would need the 17 modules above to go.
- The `.forge/workflows` figures (`may_invoke`) and prompts are changed, and take effect for tickets pinned after this lands.

## Not verified here

How the trace session behaves on a machine other than the command pool's; whether the unit and
integration tiers stay as quick as they are with the guard on a busy machine; `ForgeTest.Guard` on a
test that starts a process through `Task.Supervisor` with no `$callers` (the platform's
`Git.Tokens.touch` is one) — such a process is not attributed. The seconds this note gives for a
tracer's wait were read from the formatter's `==> guard:` line in one run each.
