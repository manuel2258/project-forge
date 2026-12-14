# The Windows worker

Scope: ticket 101. A **permanent worker on a Windows PC**, so that a project whose code only builds
and runs on Windows — the first is a 30-year-old VB and C# .NET desktop application under
modernisation — can have its repository, workflow and credentials on forge while the jobs that touch
that code run on the machine its owner provides. It is a first step, not Windows parity: the aim
is one real command job and one real agent job working end to end, and **every guarantee a Linux
worker gives that this one does not is written down here** (§ Every guarantee a Linux worker gives
that this one does not).

It adds to `docs/design/worker-tier.md`, and takes nothing from it that a Linux machine uses: a
Linux worker runs and is placed exactly as before (§ What does not change). The machine is a
permanent one (`worker-tier.md` § Managed and unmanaged): a row with no template, minted by its
owner on Machines and assigned to a project through `project_workers`
(`docs/design/identity.md`). **The decisions this note departs from** are
`docs/decisions.md` § Environments and experiments (job environments in Nix) and § Technology
(isolation by transient systemd units with a Unix user per job) — a permanent Windows machine has
neither — and each carries a line saying so.

**It is built** (ticket 101): the grammar and the placement, the worker and its helper, the build, and
the screens. **Almost none of it has run on Windows**: the suite runs the Windows rules on Linux through
the worker's seams, and what only a Windows machine can show is § Not verified here, which is the
checklist for a real one. **What a real PC has shown so far** is one run of the 0.32.0 build's
`selftest.cmd` on Windows 10 (Git for Windows 2.47.1, Git LFS 3.6.0, Claude Code 2.1.345 native), and
it found three defects that no Linux test could: the release lacked `elixir.bat` and `iex.bat`, a
`--stdout` file was opened in a way Git's own bash cannot write to, and an empty argument never reached
git. Each is fixed (§ What Windows does to an argument and to a file, § The release's build) and **none
of the three fixes has run on a PC yet**; the self test that found them is the check.

## What it is

- **A permanent machine that says it is Windows.** Its `join` carries `"os": "windows"` and it
  speaks **worker protocol 20** or later, 20 being the one that brought the field (`worker-channel.md`
  § Protocol 20).
  A platform from before this note refuses it by the protocol range alone (20 against at most 19)
  rather than treating it as a Linux machine and handing it Linux jobs; a core test holds that the
  protocol that brought `os` is above 19.
- **One Erlang release, built for Windows**, with its own Erlang runtime, so the PC needs no Erlang or
  Elixir. It is the same worker (`forge_worker`, the same version and build as the release's Linux
  worker) with the Windows choices below, plus one small program, `forge-job.exe`
  (`worker/native/forge_job.c`), that starts a job's process in a Job Object.
- **Claude Code only.** The machine offers no Codex harness (`codex.md` is left alone), so a Codex job
  is never placed there.
- **Run in the logged-in user's desktop session**, not as a Windows service, so that what a job starts
  can open windows and use a desktop. The ticket's project drives its application on a hidden desktop
  (`CreateDesktop`) with its own tools; **forge ships no tool to drive a GUI**, and it is technically
  possible because the job is in a session that has a desktop.
- **The shell is Git for Windows' bash.** Not MSYS2: Git for Windows is needed there anyway, for `git`
  and `git lfs`, and Claude Code uses it for its own shell commands. The worker is told where it is by
  `FORGE_BASH`, or finds `bin\bash.exe` under the root `git --exec-path` names, where `/bin/sh` was
  written.
- **Placed by the job's `os`.** A workflow state, a command and the workflow's `defaults` may each say
  `os: windows`; a job with that is placed only on a Windows machine, and one without it never on one
  (`workflow-grammar-v1.md` § Resources, `provisioning.md` § The gate).

## Installing

Everything lives in one folder, **`C:\forge`**, and nothing needs an administrator unless the step
below says so. The release's Windows build is one zip, `forge-worker-windows-X.Y.Z.zip`, with a
`SHA256SUMS` beside it; Machines gives its link and checksum (`ui.md` § The machines view). It is
**not signed**, as the Linux image is not: it is checked against its sha256 only
(`worker-tier.md` § Updating a permanent machine says what that costs).

1. **Install the prerequisites** (§ Prerequisites and their minimums): Git for Windows, Claude Code's
   native build, and the Visual C++ runtime, which Visual Studio installs.
2. **Mint the machine** on Machines (*New machine*), and keep the `worker.env` it shows once. It is the
   same file for a Linux machine: `FORGE_WORKER_ID`, `FORGE_WORKER_TOKEN` and `FORGE_PLATFORM_URL`,
   one `NAME=value` per line. Save it as `C:\forge\worker.env`.
3. **Unzip** the build into `C:\forge`, which makes `C:\forge\forge-worker\`.
4. **Add the core limit** to `worker.env`: `FORGE_CORES=4`, say. Without it the worker sets no limit and
   reports every logical processor the machine has.
5. **Run `selftest.cmd`**, in `C:\forge\forge-worker\`. It needs no `worker.env`, no token and no
   network (§ The self test). Do not go on while a line says `FAILED`.
6. **Start it at login**: put a shortcut to `forge-worker.cmd` in `shell:startup` (Win+R, `shell:startup`).
   That is the user's own startup folder and **needs no administrator**. `forge-worker.cmd` sets
   `FORGE_ENV_FILE` to the `worker.env` beside the folder, `FORGE_ROOT` to `C:\forge\work` unless it is
   set, and `RELEASE_COOKIE` (an environment variable; the release carries no cookie file), then runs `bin\forge_worker_windows.bat start` in a loop that waits five seconds
   after it ends, so a crash is a restart and not a silent machine. `forge_worker_windows.bat` starts with
   `RELEASE_DISTRIBUTION=none` (`worker/rel/env.bat.eex`): no `epmd`, no distribution port, so no
   firewall prompt.
7. **After a reboot**, the worker is running only once somebody has logged in, because it is the
   user's session's. **To have it back unattended, set the PC to log in automatically**, with
   Sysinternals Autologon or `netplwiz`. **This needs an administrator, and it keeps the user's password
   (an LSA secret for Autologon, the registry for `netplwiz`) on the machine so that anyone with
   physical or administrative access to it can read it.** It is the owner's choice and forge does not
   require it: without it the PC waits at the login screen after a reboot and the machine shows *not
   connected*.

### Updating by hand

The platform never sends a self-update to a Windows machine
(`worker-tier.md` § Updating a permanent machine does not apply). Stop the worker (close the console its
shortcut opened; `taskkill /F /IM erl.exe` if it does not close), replace the `forge-worker\` folder
with the new release's, run `selftest.cmd`, start it. The worker keeps nothing in that folder that an
update replaces: its working directory is `C:\forge\work` and its `worker.env` is beside the folder
(its cookie is set by `forge-worker.cmd`, not kept in a file). **Machines shows when it is behind**: a line in warning, *update to 0.32.0 by hand:
download the Windows build, sha256 3f9c41…a71e, and restart the worker*, with the link and the
checksum (`ui.md` § The machines view).

## Supported Windows

**Windows 10 22H2 and Windows 11, x64.** Chosen, not measured: no other version has been tried, and
Windows 10's own support has ended (October 2025), so a machine on it is only as supported as the
prerequisites below still are on it. A 32-bit or ARM machine is not supported: the Windows build is
`x86_64`. The programs a job starts may be of any architecture the machine runs, including the 32-bit
ones the first project's executable is built as.

## Prerequisites and their minimums

When it starts, the worker finds each prerequisite and runs its `--version`, each with a ten-second
timeout (`ForgeWorker.Prerequisites.probe/1`, on Windows only), compares it with the minimum below, logs
the result once, remembers it and reports it in `ready` as `prerequisites` (`worker-channel.md` §
Protocol 20): per tool its name, the version found, the minimum, and a problem — `missing`, `old` or
`failed`. **A machine with any problem takes no job** and says which on Machines (`ui.md` § The
machines view): it stays connected and visible, and the gate waits on it rather than placing on it,
so a job that needs Windows waits with *takes no job until its tools are fixed*, which is a queue and
not a stuck ticket (`provisioning.md` § The gate).

| name | minimum | what is checked |
|---|---|---|
| `git` | 2.47 | Git for Windows' `git`, found on `PATH` (the bash is found from it, `git --exec-path`, unless `FORGE_BASH` says) |
| `git lfs` | 3.4 | `git lfs version` |
| `bash` | 5.2 | the configured bash's `--version` |
| `claude` | 2.1 | Claude Code's **native** `claude.exe`. The npm install's `claude.cmd` wrapper is **refused** (`failed`): it needs Node and puts a second shell between the worker and the agent, and a cancel would not reach it |
| the Visual C++ runtime | — | not checked: the worker's own Erlang runtime needs it to start, so a machine without it never reaches the check. The self test says nothing of it either, for the same reason |

**These minimums were chosen, not measured.** They are the versions the design was written against
(Git LFS 3.4 for the `pre-receive` rule and the batch API forge's hosted repositories speak, Git 2.47
for the config keys § The profile, and what a job is given names); no lower one has been tried.

## The core limit

**The worker, every job and every program they start together use no more than `FORGE_CORES` cores**
(`C:\forge\worker.env`), and the worker reports that number as its cores (`Config.cores/0`, which
already reads `FORGE_CORES` before it asks the VM). It is not a limit *per job*: a job's `cpu` figure
means what it means on Linux, a **reservation** that decides how many jobs fit (`provisioning.md` §
What a job asks for), and the row's own figure governs the gate as for every permanent machine, an
owner's edit under *Set what it offers* surviving a reconnect.

How: **an affinity mask, in two places.** At start the worker runs `forge-job.exe affinity <its own pid>
N`, which pins it to the machine's first N logical processors. And every job's Job Object is created
with the same limit (`forge-job.exe run --cores N`). A Windows process inherits its parent's affinity
and a Job Object's limit holds for every process in it, so what a job starts is pinned to the same N
processors, and **a tool that sizes itself by the processor count — MSBuild, a test runner, `make -j` —
sees N**. Both need no administrator.

**What it does not do.** It is a pin, not a quota: the N processors are the first N, so two
Windows jobs share them rather than being given a share each (`cpu` decides how many fit). A program
that sets its own affinity can leave it. A machine with more than 64 logical processors has more than one
processor group and the limit covers the first only. **Programs outside the worker's tree are not
covered**: SQL Server Express's service, LocalDB's server and any program a service or the DCOM
launcher started for the job (§ The process tree). A core limit that could not be set — `FORGE_CORES` above the machine's
count, or `forge-job.exe` failing — is a prerequisite problem of its own (`core limit`, `failed`) and
the machine takes no job, so a limit that was asked for is never silently not applied.

## Scripts by extension

A command's `run:` script is started **by its extension** and nothing is guessed
(`ForgeWorker.Job.Script.launcher/3`):

| extension | started as |
|---|---|
| `.sh` | the configured bash, with the script |
| `.ps1` | `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File` (Windows PowerShell 5.1: the one every Windows has) |
| `.cmd`, `.bat` | `%ComSpec% /d /c` |
| `.exe` | the file itself |
| anything else | not started: the command ends with *cannot start `run.py` on Windows: the extension `.py` is not one of .sh, .ps1, .cmd, .bat, .exe* |

The script is written into the command's directory as `command<.ext>` before it runs, as on Linux,
and a script that is not text — not UTF-8 (an `.exe`), or with a NUL in it — reaches the worker as `script_base64` in the spec
(`worker-channel.md` § Protocol 20) and is decoded. **The reason is said before any process is
started**, so a command refused for its extension has no half-made state.

**`.cmd` and `.bat` and the arguments.** `cmd` reads its command line itself, so an argument holding
one of its metacharacters — `"`, `%`, `^`, `&`, `|`, `<`, `>`, `!` or a newline — would be taken as
something to run, not as text. **They are refused**, with a reason naming the character and the
argument and sending the author to `.ps1` or `.sh`, and never escaped: there is no quoting that both
`cmd` and the program it calls agree on. `.ps1`, `.sh` and `.exe` get their arguments from
`forge-job.exe`, which quotes each for `CreateProcessW` as `CommandLineToArgvW` reads it back.

## The process tree

**Every program a job starts is closed when the job ends, is cancelled or reaches a limit.** The
worker starts a job's process through `forge-job.exe run`, which makes a **Job Object** with
`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, starts the child suspended, assigns it and resumes it, so no
grandchild can start before it is in the job. It waits on the child and on the worker (`--parent`),
and when either ends it calls `TerminateJobObject` and exits with the child's status. The worker
stops a job by `taskkill /F` of the helper — and the kill closes the last handle to the Job Object,
which closes the tree — so **a cancel is as final as an end, and so is the worker dying**: the helper
sees its parent gone and closes the tree too.

**Nothing outside the tree is touched.** A program the job did not start is not closed, and two
kinds are outside it by construction:

- **Windows services** — SQL Server Express's instances — start under the service manager.
- **COM-activated servers** — Word started through automation, `LocalDB`'s `sqlservr` — are started by
  the DCOM launcher or the service that owns them, not by the job's process, and so are not in its Job
  Object.

Closing those is the project's scripts' work (`WINWORD.EXE /automation` left over, a runner's lock file
in `%TEMP%`). **The worker does not adopt ticket 89's rule** — report a job as over only once its
programs are gone, or say it is not: it closes the tree and reports the job over at once, as Linux does
today.

**Several jobs may run on the machine at once.** Forge does not serialise them to protect the
desktop; how many fit is decided as on any machine, by the memory and cores its owner offers. Sharing
one desktop between jobs (mouse, focus, windows) is the project's tool's problem.

## What Windows does to an argument and to a file

Two things a Linux worker never meets, both found by the first real run (0.32.0) and neither visible
on the CI the worker is tested on.

**An empty argument is dropped.** Erlang's `open_port` (`System.cmd` is one) leaves an `""` out of the
command line of the program it starts on Windows, and quoting it by hand stores a literal `\"\"`. So
`git config --local --replace-all credential.helper ""`, which clears the list of credential helpers
(Git Credential Manager is one, and would answer for the job's token), arrived as `git config
--local --replace-all credential.helper` and was refused, and **every checkout over https failed**. Two
rules follow:

- **No empty argument is ever passed.** `ForgeWorker.Host.no_empty_args!/2` raises on one, and the two
  places that build a program's arguments from anything that could be empty go through it —
  `Checkout.Git`'s one runner and `Proc.Windows.port_spec/2` for a job's program — **on every host**, so a
  change that adds one fails the Linux suite and not the next PC. The worker's other programs on
  Windows are started with arguments that cannot be empty (a path, a pid, a fixed flag; the harness's
  optional flags are left out when unset, `flag_args/3`) and are not guarded one by one. A command's
  own arguments are refused earlier, by `Script.launcher/5`. (The Linux process, which keeps an
  empty argument, still passes one to its wrapper shell for a harness with no prompt file: it is
  not started on Windows.) A call to `Checkout.ensure` with an empty URL or branch now
  raises on every host, where git used to refuse it, and an empty identity, which git accepted at
  config time and refused only at the commit, raises too; the platform always supplies all three.
- **What needed an empty value is written without one.** For the worker's own git calls a setting is a
  `-c key=` (one non-empty argument, which is how git documents clearing the helper list), and that was
  already so. For what the *agent's own* git needs in the checkout's `.git/config`
  (`credential.helper`'s reset, `lfs.fetchinclude` and `lfs.fetchexclude`), `Checkout.Git.put_values/4`
  reads the key, and only if it is not as wanted removes it, writes the line `helper =` as text, and has git add
  the rest (git does the quoting of a value that is a script). On Windows the worker writes the line;
  on Linux it is written by `sh` run as the job's user (`as`), never by the worker (root) opening a path
  in a tree the job could have put a link in.

**A file is opened for writing, and its position is moved to the end.** `forge-job.exe run --stdout F`
(and `--stderr F`) used to open `F` with `FILE_APPEND_DATA` alone, which always appends and is what a
native program wants. The MSYS2 programs Git for Windows ships (its `bash.exe`, `usr\bin\echo.exe`) read
the handle's access mask, find no `FILE_WRITE_DATA` and take it for a file opened for reading, so every
write ended in "write error: Bad file descriptor". The helper now opens it with `GENERIC_WRITE`, moves the
position to the end once (what the worker's own line before the script's output asked for), and gives both
streams **one handle** where they go to one file, as `> F 2>&1` does: two handles with a position each would
write over each other, and `--stdout F --stderr F` is recognised as one file by its identity and
given the one handle too. The worker writes to a job's log before the helper starts and after it has ended
(`Command`'s head line, `Link`'s kept-build line, the masking), never while a job runs, so no position of
the worker's is in play. **What a position does not do** is follow the file back if the job truncates
its own log: the next write lands where it left off, with zeros before it (an `O_APPEND` file on Linux
would not). The self test starts a `.sh` that writes to both streams, in the two ways a program is
started (§ The self test).

## The profile, and what a job is given

**A job runs in the logged-in user's real profile.** `TEMP`, `APPDATA`, the NuGet cache, Word's
settings, the registry and `PATH` are the user's, as they are when the user opens a console. A profile
per job as on Linux would break the project's lock file in `%TEMP%`, start NuGet cold every job and risk
Word's first-run dialogs. The worker's own port environment holds **only the changes**
(`Proc.Windows.port_spec/2`): the job's variables and its secrets, and `{name, false}`, which removes a
variable, for each `FORGE_*` the worker reads (**`FORGE_WORKER_TOKEN` among them**) and for the release's own
(`RELEASE_*`, `ERL_*`, `BINDIR`, `ROOTDIR`, `EMU`, `PROGNAME`). There is no allowlist, which would have
to duplicate `Path` and `PATH`, and no `HOME`.

What is per job is forge's own folder, `$FORGE_JOB`, and Claude Code's own state: **`CLAUDE_CONFIG_DIR`**
is `<job>/home/.claude` for an agent, so a job's sessions are found where they are on Linux and two jobs'
do not meet, and `CLAUDE_CODE_GIT_BASH_PATH` names the bash. Nothing of the user's `~/.claude` is read or
written.

**A job on Windows is given everything a job on Linux is given** — its credential, its project
secrets, attachments, its manifest and inputs, the pages URL and forge's MCP server (ticket 109, which
replaced the archive folder a Windows job never had). The
credential is sealed to the worker as on Linux (`credentials.md` § Delivery to the machine) and
reaches the harness through its credential function. **Secrets reach a job through its environment
block**, never through an argument vector or a file: there is no `LoadCredential=` here, and a file
in the job's folder would be readable by anything running as the user. The worker masks the value and
its JSON-escaped form in everything it uploads, as it does on Linux (`secrets.md` § Masking).

**Names outside ASCII, and bytes.** File names with umlauts and file contents with CRLF line endings
and Windows-1252 bytes come through the checkout and everything else the worker does unchanged. For
the checkout that needs three pins on Windows, which `Checkout.Git` adds to every `git` it runs:
`core.autocrlf=false`, so a clone does not rewrite line endings (Git for Windows' default is `true`);
`core.longpaths=true`; and `core.quotepath=false`, so a name is reported as its bytes. The checkout's
own config gets `core.autocrlf false`, so an agent's commits do not convert either. A copy is made by
`Volume.Tree` (§ Copies, sizes and the explorer), which keeps bytes and names as they are.

## Names are checked with Windows' rules

**Every name the worker turns into a file path** — a command's `run:` script, a document's, an
attachment's or a produced file's name, a path the copy explorer is asked for — **is checked with
Windows' own rules by the code that then opens or writes it**: `ForgeWorker.Names.join(base, name,
kind)` checks and joins in one step, so a path cannot be checked in one model and opened in another
(`CLAUDE.md` § Rules). It refuses:

- a drive letter (`C:x`, `C:\x`), `..`, a network path (`\\server\share`, `//server/share`) and a
  backslash inside a segment where a name is one segment;
- `:` anywhere (`name:stream`, an alternate data stream);
- the characters `<`, `>`, `"`, `|`, `?`, `*` and control characters;
- a reserved device name — `CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`, `CONIN$`,
  `CONOUT$` — in any case, with or without an extension (`nul.txt` is `NUL`);
- a trailing dot or space.

Each refusal **names its rule**, and a name that breaks one is refused and **never rewritten into
another name**. On a Linux host `Names.join/3` is the check that was there. Every site where a name
from the spec, the assignment or a request becomes a path goes through it: `Dir` (inputs, documents,
backlog entries, command logs, declared outputs, groups), `Attachments`, `Explore` and pages (a blob's names are joined by `Dir`).

## Copies, sizes and the explorer

The ticket's volume, a command's kept copy (`keep_build`, `warm_start`), the live copy explorer and the
disk sizes work on the Windows machine as on Linux (`worker-tier.md` § The command copy, § Looking into
a copy). The seams of ticket 95 are what make it so, with Windows' own implementations:

- **Slice**: `Slice.Direct`, no cgroup, no `systemd-run`, no `setpriv` — the default of every seam that
  needs the Linux kernel.
- **Volume**: `ForgeWorker.Volume.Tree`, a copy written in Elixir, with no btrfs. It keeps the mtime and
  the mode and copies a link as a link without following it. It also runs `VolumeContract` on Linux, so
  what it promises is held by the same suite as `Volume.Copy`.
- **Sizes**: an Elixir walk with `lstat` that never follows a link, for the sizes of a copy, of a job
  directory and of each ignored folder saved at keep: **the files' own bytes**, not the blocks `du -B1`
  counts, so a figure is a little smaller than the same tree's on Linux. **The disk breakdown of a Windows report has no
  `nix_store`**: a kind that does not exist there is left out, not drawn as zero.
- **Stats**: `forge-job.exe stats <root>` gives CPU times, memory and the disk's figures as one line of
  integers, in place of `/proc` and `df`.
- **The explorer's download** is an Elixir `:erl_tar` writer in a process the stream pulls from one
  chunk at a time, so the backpressure is the same and nothing is stored (`worker-channel.md` §
  Protocol 18). The seed is extracted with `:erl_tar`.

A part the machine cannot have is **left out and never a failure or an empty result**: the disk
breakdown has no `nix_store` kind, and there is no devshell step to skip because a state or command
with `os: windows` may not declare an `env` (the validator refuses it). **No screen prints the words
"not available on this machine"**: there is no place where one would be drawn today, which is where this
note stops short of criterion 17b's own wording.

## What does not change

**A Linux worker behaves exactly as before** (criterion 19 of the ticket). Every Windows choice is
made by the host — `ForgeWorker.Host.os/0` reads `:os.type()`, and a test sets it through the overlay —
and a Linux `ready` and `join` are byte for byte what they were but for `"os" => "linux"`. A platform
workflow that names no `os` anywhere behaves exactly as today; a pinned workflow that predates the key
reads as Linux. A chat a person opens is always Linux, and a chat that is a workflow state follows its
state (`conversations.md`).

## What a job here can reach

**Every job and the worker run as one Windows user**, the one logged in. There is no isolation between
them (§ Every guarantee). So a job on this machine can reach, and an agent that is told to may read:

- **The worker's token**, in `C:\forge\worker.env`, and with it the machine's identity: it can
  connect as the machine, and open the credentials sealed to it (`credentials.md` § Delivery to the
  machine). The worker removes `FORGE_WORKER_TOKEN` from a job's environment, which is no more than
  convenience: **the file is readable by the user a job runs as**.
- **The other jobs running beside it**, with their credentials, their project secrets and their files:
  each job's folder is the user's, and a running job's environment is readable by a process of the same
  user.
- **Everything the logged-in user reaches**: their files, their browser's cookies, the Git credential
  manager, `gh`'s login, the SQL databases the user's Windows authentication opens, and what the
  registry holds.
- **On a machine that serves several projects, each project's jobs can read the others'**: their
  credentials and secrets, and their copies on disk.

**A Windows machine may serve any number of projects, and the risk is documented, not enforced**:
forge does not refuse a second assignment and Machines draws no warning. The person who owns the PC
decides what to assign it, and is the one who bears this. The advice that follows from it is to give
the machine to one project and one owner, and to log in to it with a user that has nothing else.

**Nothing new is reachable from forge's side.** Assigning a machine stays its owner's, its row is seen
by its owner alone, and a workflow's `os` is changed by pushing, as everything in a workflow is. No
route, token or permission was added.

**What is never shown, logged or uploaded** on a Linux worker is the same here: the worker's token, a
job's credential, project secret values (masked in what is uploaded). The self test prints no token and
no environment, so its output can be pasted into a ticket as it is.

## Every guarantee a Linux worker gives that this one does not

Written down because the ticket accepts these on the condition that nothing is implied:

- **No memory ceiling.** A runaway build can slow or stop the machine and every job beside it. There is
  no `MemoryMax`, no `OOMPolicy`: **a job's `memory` is a reservation the gate counts and nothing
  enforces**, and `$FORGE_MEMORY_MAX` is not set. (A Job Object memory limit is a possible later
  addition.)
- **No user per job.** Every job is the logged-in user, as is the worker.
- **No pinned toolchain.** There is no Nix: a job sees whatever the machine has installed, so two jobs
  on different days may see different tools. A state or command with `os: windows` may not declare an
  `env` (§ For a project's author). The first project pins the .NET SDK with `global.json` and its
  scripts check the rest.
- **No archive folder, and none needed.** `$FORGE_JOB/archive/`'s 9P mount was Linux's, and until
  ticket 109 a job here was told the project's past was not available. Ticket 109 replaced the folder
  with forge's MCP server for every machine: a job here is configured with it and told of it as a Linux
  job is (`job-prompt.md`, `worker-channel.md` § Protocol 21).
- **No isolation between projects**, and no isolation between a job and the worker (§ What a job here can
  reach). **The sealing key is the worker's token, which a job can read**: a credential's sealing
  (`credentials.md` § Delivery) protects logs and crash reports, not a job on this machine.
- **No self-update.** It is updated by hand (§ Installing).
- **No Codex** (`codex.md`), and **no devshell step**.
- **No copy-on-write copies.** `Volume.Tree` copies the bytes, so a ticket's first command on a machine
  costs a full copy where Linux's is a snapshot, and a copy's disk use is its size.
- **No attachments bind mount**: the copy fallback `attachments.md` already has (`FORGE_ATTACHMENTS=bind` is its switch) is what a job on Windows gets.
- **Not made by forge.** No worker template makes a Windows machine, and the platform never creates one
  for a Windows job: a project with none is stuck with a reason that says so.

## For a project's author

- **`os`.** A state, a command or `defaults` may say `os: linux` or `os: windows`; the command's
  wins over the invoking state's, which wins over `defaults`; nothing says `linux`
  (`workflow-grammar-v1.md` § Resources). `os` on a human state, or any other value, is refused.
  **A job's `os` is fixed when the job is created from the ticket's pinned workflow.** A command that
  an agent `may_invoke` runs on the operating system its pair resolves to, so a Linux agent invoking a
  Windows command works; showing it on a real machine is not what ticket 101 is judged by.
- **Scripts by extension** (§ Scripts by extension): a `.ps1` for Windows PowerShell 5.1, a `.sh` for
  Git for Windows' bash. Not `.py`. A `.cmd`'s arguments may not hold cmd's metacharacters.
- **No `env`** on a state or command that resolves to Windows: there is no Nix, and the validator
  says so, naming the command and, for a command an agent may invoke, the state whose invocation it
  is.
- **No Codex** on a state that resolves to Windows.
- **The prerequisites** (§ Prerequisites and their minimums) and the SDK: forge does not install the
  .NET SDK or MSBuild. **Pin the SDK with a `global.json`**, so a job on a day the PC has a newer SDK
  builds with the one the project means; an old-style `.vbproj` that needs Visual Studio's MSBuild is the
  project's script's to find (`vswhere`).
- **Output holds customer data** for a project like the first: run folders, reports, diffs and videos are
  never published. What a job produces is only what it declares in `produces`; forge takes nothing
  else from the machine, but **command output and an agent's transcript may be kept on the forge node**
  (the node is the operator's own). The project's own `CLAUDE.md` carries its rules about customer data.
- **Shared things on the machine** — worker databases, a Word instance, a lock file in `%TEMP%` — are
  shared by convention, not leased by forge. A proposal for leases is its own ticket.
- **CRLF and Windows-1252** files survive the checkout unchanged (§ The profile, and what a job is given).

## Where each part lives

| | |
|---|---|
| `os` in the grammar | `core` — `ForgeCore.Workflow.os/2`, `command_os/3`, the validator's three refusals |
| the prompt's blocks | `core/priv/preamble.md`, `chat-preamble.md` — `<!-- linux -->` and `<!-- windows -->` |
| the gate | `Forge.Workers.takes?/2`, `fits?/2` — `os` and prerequisites |
| the screens | Machines, the job page, the Workflow view, the queue's stuck item |
| the worker's host choices | `ForgeWorker.Host`, `Config`, `Job.Proc.Windows`, `Job.Script`, `Names`, `Volume.Tree`, `Prerequisites`, `Cores`, `SelfTest` |
| the helper | `worker/native/forge_job.c`, compiled with `zig cc -target x86_64-windows-gnu`, which `bin/check` compiles with warnings as errors so a helper that does not compile fails the gate |
| the build | `flake.nix` `worker-windows`, and the command `windows-build` (`.forge/common.yml`) |

## The release's build

**Every forge release carries the Windows build of its own worker**, of the same version and build as
the release's Linux worker. It is inside the platform image: the platform serves it from its static
`assets/` path as `/assets/forge-worker-windows-X.Y.Z.zip` and knows its sha256 from when it was built
(`FORGE_WORKER_WINDOWS_RELEASE`, a `release.env`, read as the Linux image's is).
**It was put there because the container registry cannot be downloaded from a plain browser link**, and
a GitHub release needs a token that may publish releases and a tag on GitHub, which this repository
dropped. It adds **no route, token or permission** — one more public file under a public prefix — and
costs the zip's size in image (**not measured**: the platform image's build did not complete here). The service worker passes downloads through (`ui.md` § The installed app).

**The build is a command**, `windows-build` in `.forge/common.yml` (`nix build .#worker-windows`,
producing `windows-worker/*`), which `implementing` of the dev and bug workflows may invoke and whose
file lands on the ticket. The release builds the published one the same way. **The first ticket cannot
use it**: ticket 101 is pinned at a commit that does not declare the command, and a re-pin reads only
the default branch (`workflow-grammar-v1.md` § Pinning), so for this ticket alone `implementing` runs
the command's own script by hand and attaches the zip and its `SHA256SUMS` to the ticket.

**It ships Elixir's own `elixir.bat` and `iex.bat`**, in `releases/<version>/`, where the release script
calls them for `eval`, `start`, `rpc`, `start_iex` and `remote`. `mix release` copies them from the
Elixir it runs in and says "skipping" when they are not there, and nixpkgs' Elixir has none (`make
install` installs the Unix scripts only), so the 0.32.0 folder could neither start nor self-test. The
build runs `mix release` with an Elixir built the same but for `bin/elixir.bat` and `bin/iex.bat`
copied from its own source into `lib/elixir/bin` (`elixirWithBat` in `flake.nix`), and fails if either
file is not in `releases/<version>/` of the folder it makes. **Nothing is copied from a machine that
had patched them**; Mix rewrites them for the release as it does on any system.

## The self test

`selftest.cmd` (in the release folder) runs `ForgeWorker.SelfTest.run/1` through `bin\forge_worker_windows.bat
eval "ForgeWorker.SelfTest.main()"`. It **starts nothing of the application, reaches no network, needs no `worker.env`**, and prints
one line per check — `ok <check>` or `FAILED <check>: <why>` — then `N checks, M failed`, so that it can
be pasted into a ticket as it is, and exits non-zero if any failed. Its checks:

- **each prerequisite** and its version;
- **a `.sh`, a `.ps1`, a `.cmd` and an `.exe`** (System32's `hostname.exe`, copied in as `command.exe`),
  each started through the real `Script` and `Proc.Windows`; the `.sh` writes to stdout and to stderr and
  both must be in the log;
- **a `.sh` started as a harness is**: stdout as the port's lines, stderr in a file the helper opens
  (`--stderr`), the prompt redirected in from a file; the script writes to both and each is read back;
- **the tree closed**, at an end and at a cancel: a script starts a detached grandchild and writes its
  pid, and `forge-job.exe alive <pid>` must say *gone*;
- **the core limit**: a child's mask through `forge-job.exe mask`;
- **a repository it creates**, holding `Ärger/Übersicht.vb` with CRLF line endings and a Windows-1252
  file, checked out by `Checkout.Git` from a local path and copied by `Volume.Tree`, every name and
  sha256 compared.

On Linux the suite runs the checks that are not Windows-only (the two `.sh` starts, the repository), and the
formatting with fake checks; the rest need the machine.

## Not built

- **Self-update** of the Windows worker, and a service wrapper.
- **Leasing** the machine's shared resources (worker databases, Word, the desktop, the runner lock) to
  jobs: proposed as its own ticket.
- **Machine tags** that a job requires, beyond the operating system: proposed.
- A **memory limit per job**; **isolation** between jobs; a **Windows CI tier**; a **signed** build.
- **Chats on Windows**, **Codex on Windows**, drawing on the Workflow view the
  commands an agent may invoke.
- Windows machines made from a **worker template**, and the platform itself on Windows.
- **Onboarding the first project**: its `.forge/workflows/`, its skills, agents and memory notes, and
  moving its C# tests to Linux, which is work in its own chats.

## Not verified here

**Little in this note has run on Windows** (§ above: one self test, whose prerequisites, `.ps1`, `.cmd`,
`.exe`, tree-close and core-limit checks passed and whose other two failed for the reasons now fixed).
Everything else is held by the suite on Linux through the
worker's seams, with stand-ins that are shell scripts for the helper, PowerShell, `cmd`, `git`, `bash` and
`claude` (nothing holds them to the real programs, which is what the list below is for); and
`forge-job.exe` was compiled with zig, not run. After a release, the person runs
this on the PC, in this order, and **each item that fails is a reason to send the ticket back**:

1. **`selftest.cmd` on the branch's build**, before the merge is approved, and its output pasted into
   the ticket. The build is the one attached to the ticket from `implementing`.
2. **The PC joins** as a permanent machine: Machines shows *permanent · windows ·* the project, its
   Git, Git LFS, bash and Claude Code versions, its core limit as its cores, and its meters.
3. **A command runs the project's `build-vb.ps1`** from a ticket's branch, and its output and produced
   files arrive on the ticket.
4. **An agent job drives a UI scenario on the hidden desktop** with the project's own tools and reads a
   captured frame.
5. **A cancel in the middle of a build leaves no MSBuild, test runner or application running**, and the
   SQL Server services are untouched.
6. **A job Linux-to-Windows**: a Linux agent invokes a Windows command. Not part of the first success.

Also not verified, and each could surprise:

- **Forge's MCP server from a Windows job**: Claude Code given `--mcp-config` with the path written
  `C:/…/home/.forge-mcp.json`, reading it, and reaching the server through the machine's proxy (ticket
  109; the suite holds only the arguments and the file, on Linux).
- **Console windows**: whether each job's process opens a console window on the user's desktop and takes
  focus from what the user is doing (`forge-job.exe` is a console program).
- **Long paths**: `core.longpaths=true` and the Erlang runtime's own path handling against a path
  over 260 characters, with and without `LongPathsEnabled` (which needs an administrator).
- **The session folder's name** for a `C:` path: Claude Code derives a project folder from the working
  directory, and `Session` finds it where it does on Linux only if that derivation agrees.
- **Defender's cost**: real-time scanning of a checkout and of every build, and whether an exclusion
  for `C:\forge\work` is needed (it needs an administrator).
- **TLS against the Windows certificate store**: the worker's channel and its git over https from
  inside the Erlang runtime, on a machine behind a company proxy.
- **The platform image with the zip in it**: `nix build .#forge` was killed for memory on the machine
  the change was written on, so the zip's embedding in the platform image, the link on Machines and
  the checksum the platform states were each tested against a configured value and never against a
  built image; and **a download of the zip through a proxy**, whose size has not been measured.
- **The `claude.exe` native build's own shell** with `CLAUDE_CODE_GIT_BASH_PATH`, and whether the
  Claude Code update that keeps itself current changes `--version` output the prober reads.
- **Whether `taskkill /F` of `forge-job.exe` reaches a deeply nested tree** the way `TerminateJobObject`
  does, on a job whose process has itself created a Job Object (Windows 8 and later nest them).
- **`forge-job.exe`'s affinity under a machine with processor groups.**
- **Windows 10 22H2 against 11**: only one of them is likely to be on the PC.
- **The relay, in a real run**: that `forge-job.exe run --relay` drops the close line and ends the child's
  input (`relay_filter.h`, held on Linux by `relay_filter_e2e_test.exs` across read sizes and never run
  as `forge-job.exe`); that a bare program name is found on the job's `PATH` and not the helper's own
  directory first; that a failure to start a job's program is written into its log by the helper; and that
  an argument with `*`, `?` or `[` in it reaches a program as one argument and is not expanded.
- **How Erlang quotes `{:args, …}` for `forge-job.exe`**: one with a trailing backslash, one with a quote in
  it. (An empty one is known now: it is dropped, § What Windows does to an argument and to a file.)
- **The three fixes of the first run**, none of which has run on a PC: that `selftest.cmd` of the fixed
  build starts (`elixir.bat` found), that Git's bash writes to a `--stdout` and a `--stderr` file, that a
  checkout over https clears Git Credential Manager and is not asked for credentials by it, and that the
  agent's own `.git/config` holds the empty `credential.helper`, `lfs.fetchinclude` and `lfs.fetchexclude`
  lines as written.
- **A `.cmd` with a space** in the job folder's path and in one of its arguments.
- **A file's identity**: whether OTP on Windows reports an `inode` of 0 from `lstat`, which
  `Attachments.same_file?` and `Explore.same_file?` compare and would then read as every file being one.
- **A secret that is not ASCII**: a value printed in the console's OEM code page is not the bytes the worker
  masks, so it is not masked in a log.
- **The estimate** — one to two weeks to a first working job — was a guess and is still one.
