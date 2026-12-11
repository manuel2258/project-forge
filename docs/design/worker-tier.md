# The worker tier

Scope: milestone 3. The machine that hosts agents, how it is created and destroyed, how a job is
isolated on it, where its worktree and build directory come from, and how a job survives being
interrupted. `docs/decisions.md` settles the architecture — transient systemd units, btrfs
copy-on-write, `nix develop`, a provider driver, a worker that dials out — and M1 to M3 supply the
numbers this note carries. Nothing here reopens those.

What changed in this milestone: the platform stopped running jobs in its own BEAM. Before it,
`platform/mix.exs` depended on `forge_worker` by path and `Forge.Jobs.start/1` spawned a runner
in-process. Now `forge_core` is the only project the platform depends on by path, it knows
workers only through the provider driver and the channel, and `forge_worker` is a release that
runs on a different machine.

## Worker lifecycle

The `workers` row already carries the states (`platform/lib/forge/workers/worker.ex`). What moves
them:

| State | Set by | Meaning |
|---|---|---|
| `creating` | the platform, before calling the driver | The row and its token exist; the machine may not. |
| `ready` | the worker's `ready` message | Booted, Nix store populated, seed present. Assignable. |
| `busy` | the platform when a job is assigned | At least one job running. Still assignable if budget remains. |
| `idle` | the platform when the last job ends | The idle timer is running. |
| `destroyed` | the platform after the driver returns | Terminal. The row stays; the token stops working. |

The row is written before the machine is created and kept after it is destroyed, so there is never
a machine the platform has no record of. The opposite — a row with no machine — is recoverable and
is what a failed `create` leaves.

**`creating` is not assignable, and neither is a worker that has joined but not reported `ready`.**
A worker joins the channel when the release boots, which is minutes before its Nix store and seed
are usable. `docs/design/worker-channel.md` § Messages says why `ready` is a separate message.

**Nor is a machine marked unhealthy**, whatever its status says. `unhealthy_at` is a mark beside
the status rather than a status of its own, as reachability is: a machine whose systemd stopped
answering is `busy` or `idle` in every other respect, and the status keeps meaning what it meant
for the sweeps that read it (§ A machine whose systemd stops answering).

### Managed and unmanaged

A `managed` worker is one the platform created through the driver and may therefore destroy. An
**unmanaged** worker is a machine its owner provisioned and told the platform about by minting
it — from *New machine* on `/workers`, or on the host with `mix forge.worker.new` or
`Forge.Release.new_worker/2`, all three `Forge.Workers.mint/2` (`docs/design/identity.md`
§ Minting a permanent machine) — long-lived, and not the platform's to power off. The column
exists because the two differ in exactly one way, and it is the only way that matters: *who may
end this machine's life.*

Everything else is the same. An unmanaged worker joins the same channel with the same kind of
token, is scheduled by the same gate and runs the same slices.

**It counts against no ceiling**, which is the one thing here that changed. While `max_workers`
was one number for the node it counted every machine, the operator's included, and setting it to
0 was how a node ran on permanent machines alone. The ceiling is a worker template's now, and
`Provisioning.live_count/1` counts the rows carrying that template's id — which a permanent
worker never does. The pure permanent model is a project with no template assigned: when a
permanent machine could hold the job once it is free, the answer is a queue rather than a stuck
ticket (`Workers.create_machine/1`). Permanent workers with a template assigned as well is that
model with burst capacity.

**A permanent machine may be a Windows PC** (ticket 101), which is the one kind of machine that
shares none of this note's Linux machinery — no systemd slice, no btrfs, no Nix, no 9P archive, no
self-update. `docs/design/worker-windows.md` is the standard for it; the sections below describe a
Linux machine, and where a Windows one differs it says so there.

**`docs/design/provisioning.md` keeps the rest exactly as it is, and that is the point.** A
worker template is a recipe for creating a machine, so a machine nobody created from one simply
has a null `template_id` and its resources set by the operator rather than copied. No second
concept appears for a machine the platform did not make — which is the choice `managed` already
represents.

**"Everything else is the same" includes what the machine is given at creation**, and that is
the part it is easy to get wrong. `Forge.Workers.mint/2` returns the whole environment a machine
needs, because it stands in for the driver and the driver injects it — see below. Anything that
mints a machine's environment mints all of it. **That no longer includes an inference
credential**: a machine holds none, and each job brings its own (`docs/design/credentials.md`),
so a permanent machine and a made one run a job on the same account — the one the job picked.

**Why not infer it from `provider_id`.** A machine the platform did not create has no
`provider_id`, and `destroy/1` already reads that to skip the driver — so it looks like the
signal is there for free. It is not: a `create` that fails leaves a row with no `provider_id`
either, and treating that as permanent would leave it holding a `max_workers` slot for ever.
That is precisely the deadlock § What the operator's machine settled records finding the hard
way. A failed create and a machine somebody else owns are not the same thing and must not be
spelled the same.

**An unreachable unmanaged worker loses its jobs but keeps its row.** The jobs are re-queued —
they are re-runnable by construction and nothing is observing them — but the row stays, because
the machine may well come back and a `destroyed` row can never rejoin. A managed one is
destroyed as before: it is cattle, and the platform can make another.

## The provider driver

`Forge.Provider`, and the second implementation now exists — `Forge.Provider.Hetzner`, behind
the same callbacks, resolved through the registry `docs/design/provisioning.md` § Where a
machine comes from describes rather than through one configured module. **It has created and
destroyed real Hetzner machines, and none has yet run a job**: they booted, could not reach a
platform on `localhost`, and were destroyed at the timeout (`provisioning.md` § A template that
cannot make a working machine is taken out of service). Every request is shaped against the
published API and exercised through a seam, which is precisely the position § What the
operator's machine settled warns about: in every case the tests against the fakes passed and the
real thing did not. What it does settle is the
boundary — nothing above `Forge.Provider.*` learned a Hetzner name for it to exist, and the
identity route needed no change at all, because § How a machine learns what it is had already
chosen Hetzner's metadata endpoint and the bytes are the same ones the local driver writes to a
disk.

The callbacks:

```
@callback create(opts) ::
            {:ok, %{provider_id: String.t(), address: String.t() | nil}} | {:error, term}
@callback destroy(provider_id, credential) :: :ok | {:error, term}
@callback status(provider_id, credential) :: {:ok, :pending | :running | :gone} | {:error, term}
@callback shapes(credential) :: {:ok, [shape]} | {:error, term}
@callback images(credential) :: {:ok, [image]} | {:error, term}
@callback list(credential) :: {:ok, [instance]} | {:error, term}
@callback find(worker_id, credential) :: {:ok, provider_id | nil} | {:error, term}
@callback credential_fields() :: [%{key: String.t(), label: String.t()}]
@callback required_template_fields() :: [:size | :image]
@callback billed_increment_ms() :: pos_integer() | nil
```

`opts` carries the worker id, the token, the platform's address, the provider name the registry
resolves the driver from, the template's `size` and `image`, the provider credential's secret as
`credential`, and `harness_env`. The first three callbacks are a machine's whole life, and they
match what `docs/vision.md` says a provider is: create a machine, destroy it, and somewhere to put
bytes. The bytes are `Forge.Storage`'s (`docs/design/storage.md`), not the driver's. `destroy`
and `status` take the credential the machine was made with, because ending a machine is an
account operation too (`docs/design/provisioning.md` § Whose account records what it cost when
they did not). `status` has no caller above the driver yet.

**`opts.size` used to be declared and read by nobody** — a `String.t()` on the type and a
`machine_size` config key that reached `Provider.create/1` and stopped there, because one
machine shape needs no name. `docs/design/provisioning.md` gave it a consumer: a worker
template carries it and the driver maps it, so `"cpx32"` means something in exactly one module.
Five callbacks joined the three that were here — `shapes/1`, the machine shapes a driver sells;
`images/1`, the images a credential can make one from; `credential_fields/0`, the shape of the
secret that reaches its account; `required_template_fields/0`, which of `size` and `image` a
template must name for the driver to make anything from it; and `list/1`, the machines forge
made in that account, which nothing calls yet — and `impl/0` became a registry, so the driver is
resolved per machine from the row rather than per node from configuration. All of it is built.
A ninth came with billing: `billed_increment_ms/0`, how long a machine is billed for at a time
when every started increment is charged whole — an hour for Hetzner, nil for the local driver —
which is what keeps an idle machine to a leeway point of an hour it has paid for (§ The hour
already paid for). A tenth came with surviving a platform restart: `find/2`, the machine a driver
made for a worker row whose create never answered, by the name it gave it
(`docs/design/provisioning.md` § Whose account).

**Nothing above the driver knows the provider.** Not the scheduler, not the channel, not the
worker. A module that pattern-matches on `"local"` outside `Forge.Provider.*` is the bug this
callback set exists to prevent, and the Hetzner implementation was the test of whether it
worked. **It did.** Writing it added two callbacks to the behaviour and changed nothing above
it; the one thing that had to move was the `KEY=VALUE` blob a machine is told about itself,
which lived in `LocalVm` while there was one driver and is `Forge.Provider.MachineConfig` now.
That is a shared detail finding its level, not a boundary leaking.

`Forge.Provider.LocalVm` boots the NixOS worker image under QEMU: a copy-on-write overlay on the
image so the base is never written, user-mode networking with no inbound ports, and a config disk
carrying the worker id, the token and the platform's address. `destroy` kills the process and
removes the overlay and the disk. `status` reads the process.

**One door, and it is shut by default.** A worker has no inbound port; that is the property the
direction of the channel exists to give. `ssh_key` and `ssh_port` open one anyway — a forward
from the platform host's loopback to the guest's sshd, with a key the config disk carries — and
two things need it. M4 measures cold-start phases from outside the guest
(`docs/design/measurement-harness.md` § M4), and a job that failed on a machine
about to be destroyed has left its stderr on that machine and nowhere else. Both are the
operator's own machine looking at its own VM. Neither is configured unless the operator does it,
and the Hetzner implementation in the closing step is free to have no equivalent.

**A driver that refuses is recorded on the row it refused.** `Workers.create_machine/1` inserts
the row before it asks the driver, so a refusal happens with a row already in hand — and until
`workers.last_error` existed, the driver's reason went back to the scheduler, which reads every
error alike as *not right now* and offers the job again next pass. A node with no image
configured therefore made a row, failed, swept it on the timeout and did it again for ever,
looking idle on every surface the operator has. That is how it was found, on a real node.

The row is left `creating` rather than destroyed, and that is deliberate: it holds its place
against `max_workers`, which is what rate-limits the retry to one attempt per sweep instead of
one per scheduling pass. § Managed and unmanaged already relies on the same fallback — a machine
that never spoke is swept on `inserted_at` — so the cleanup path needed nothing new.

`Forge.Provider.Fake` records calls and returns synthetic ids. It is what the platform's tests run
against, and it is also the honest way to develop the platform on a machine that cannot boot a VM.

## The worker image

A NixOS image, built by the flake, that boots unchanged both locally and — after the closing step
— on the provider.

- btrfs root, so the volume layer below has subvolumes to snapshot.
- **Room for two systems, and plain boot entries** (ticket 54). A 512 MiB ESP mounted at `/boot`,
  with each system's kernel and initrd under `/forge/<id>/` and a boot entry per system for
  systemd-boot (UEFI) and Limine (BIOS) alike, written by `nix/boot-menu.sh` — the unified kernel
  image is gone. `/etc/forge/layout` says `2`; a machine without it is on the old one-system
  layout, 128 MiB, and cannot update itself (§ Updating a permanent machine).
- The Nix daemon, with the binary cache configured, so `nix develop` on the project's flake is a
  download rather than a build.
- No Claude Code: the machine installs its own at first boot, into a path it owns, because the
  packaged one cannot be updated in place (§ Updating a worker). That is also why the image needs
  no `allowUnfreePredicate` where the platform module still does (`docs/deploy.md`).
- Published by each release as a gzipped raw disk and built into a provider snapshot by the
  platform, per account (§ Updating a worker).
- `git-lfs`, on the service path and so on every job's `PATH`: a checkout holds the real files of a
  repository that keeps some in Git LFS (`git-hosting.md` § The job's own git).
- The `forge_worker` release, started by a systemd unit that reads the worker id, token and
  platform address `forge-worker-config.service` found.
- No project toolchain. The workload is a parameter: the environment comes from the project's own
  flake through `nix develop .#<env>`, exactly as `ForgeWorker.Job.Runner` already does it.
- A shell's worth of general tools for the agent, `jobTools` in `nix/worker-image.nix`: plain
  `python3` with no packages, `rg`, `fd`, `jq`, `yq`, grep, sed, awk, find, diff, patch, `file`,
  `which`, `ps`/`pkill`, `less`, `tree`, zip/unzip, xz, bzip2, `curl`, `wget`, `bc` and `make`.
  They are on the worker unit's `path` beside the worker's own tools (`servicePath`), and a job's
  `PATH` is the worker's (`ForgeWorker.Job.Exec`'s allowlist passes it through, for an agent and a
  command alike); `nix develop` only prepends the devshell's, so they are there whether or not the
  state names an env. They exist because an agent that asked for `python3` got "command not found"
  and fell back to sed. The line between them and a toolchain is that nothing here belongs to one
  project: a compiler, a linter or a Python library is the project's flake's to provide.

## How a machine learns what it is

The image is **identical for every worker**, and that is load-bearing rather than tidy: it is what
makes `create` a `qemu-img` overlay on a shared read-only base — 237 ms, M4 — instead of a Nix
build, and it is why the image can be cached and copied. The moment one per-machine fact is in it,
a worker needs an image of its own. So something has to inject at boot, and the only question is
what.

`forge-worker-config.service`, a oneshot ordered before the release, writes `/etc/forge-worker.env`
(0600, root) from the first source that answers:

1. **A filesystem labelled `forge-config`**, mounted read-only, holding one file of `KEY=VALUE`
   lines. Locally the driver builds it with `genisoimage` and attaches it as a virtio disk. The
   block device is root's, so a job cannot read it.
2. **The provider's metadata service**, `FORGE_CONFIG_URL`, defaulting to Hetzner Cloud's
   `http://169.254.169.254/hetzner/v1/userdata` — which returns whatever was passed as the
   server's user data, so the provider driver passes exactly the bytes the disk would have held.

Same content both ways, so the unit has one parser and the image has one contract: *give me an
environment file, by whichever route you have.*

**This replaced cloud-init, which used to do it.** Cloud-init was chosen because a provider speaks
it, and it was doing exactly one job nothing else could — the injection above. Everything else it
did on a worker, NixOS already did or could do in a line: hostname, DHCP, growing the root
partition (which it did *twice*, once as NixOS's `boot.growPartition` and once as its own
`growpart`), the random seed, ssh host keys.

**The reason is not size, and the first draft of this paragraph said it was.** Cloud-init's own
closure is 422 MiB, which is what made removing it look obviously worthwhile; its *marginal* cost
to the image was 27 MiB (1507 → 1480 MiB), because nearly all of that 422 is shared. In
particular the Python runtime stays — `git` depends on it, and a worker cannot do without git. A
change argued on a number should be checked against the number, and this one was not until after
it was written.

What it is actually worth: **7.5 seconds off every cold start** — M4's `machine-configured` phase
went from 20.0 s to 12.5 s, a 37 % fall, and that one is attributable because nothing else in the
phase changed. Beyond the clock, the boot path is now twenty lines of shell that can be read in
one sitting instead of a module pipeline whose default list nobody on this project had audited;
the double `growpart` is gone; and the contract between a driver and the image is one sentence
rather than a dialect of YAML. In an appliance whose whole purpose is confining code an agent
wrote, that is worth 27 MiB of nothing.

**The metadata service is closed after it is read.** On a provider, `169.254.169.254` answers any
process on the machine, including the agent — so the user data holding the worker token would be
one `curl` away from a job. (It used to hold the harness credential as well; a job's credential
now arrives with its assignment, `docs/design/credentials.md`.) The config unit drops the route to it once
it has what it needs. Locally there is nothing there to drop, and the rule is harmless.

**What this gives up, and why it is worth it.** Cloud-init's other modules were free in the sense
that nobody had to write them; a provider whose networking needs more than DHCP, or whose disks
need `disk_setup`, would have been handled without a change here. That bill comes due at the
closing step if Hetzner turns out to need any of it. Against that: the injection path is now
twenty lines that can be read in one sitting, and the boot no longer depends on an agent whose
default module list nobody had audited. **The Hetzner half of this is written but unrun** — the
local half is exercised on every boot, and § What the operator's machine settled says what that
distinction has been worth so far.

The image pins nothing about any particular project, and it is the one artefact of this milestone
that cannot be built or booted anywhere but the operator's machine.

**It is an appliance, not a host.** `nix/worker-image.nix` builds it with `systemd-repart`: an
ESP holding systemd-boot, Limine's files and a kernel and initrd per system, and a btrfs root partition holding the
closure — plus a BIOS boot partition and Limine, for the firmware that is not UEFI (below). There is no system profile and nothing to `nixos-rebuild`, because a worker is replaced
rather than updated (a permanent machine is the one exception, and adds a system beside the running one rather than changing it: § Updating a permanent machine). `make-disk-image.nix`, the usual route, was not taken: it can only make an
ext4 root, and the volume layer needs btrfs.

Two consequences the driver carries, and they are why `Forge.Provider.LocalVm` is not the
three-argument QEMU invocation it looks like it should be:

- **The local machine boots UEFI**, so the driver passes QEMU an OVMF code image and gives each
  machine its own writable copy of the variable store. The devshell exports both paths; nothing
  in the platform can guess them, so a driver without them refuses to create rather than
  starting a machine that hangs at the firmware.

**The image boots under BIOS as well, because a Hetzner x86 server has nothing else.** Its
firmware is SeaBIOS, which reads the disk's MBR and runs whatever boot code is there — and an
image that was UEFI only had none. Every machine the Hetzner driver made stopped at *Booting
from Hard Disk…*, was timed out by `sweep_unreachable/0` as *made a machine that never
connected*, and was replaced by another that did the same. So the image carries two boot paths
to the same system: systemd-boot under UEFI and Limine under BIOS, each reading a plain entry for
the same kernel, initrd and command line on the ESP (the unified kernel image was dropped for ticket
54, so one copy of each serves both firmwares), with Limine's boot code in the MBR and its second
stage in a BIOS boot partition. Limine rather than GRUB because `limine bios-install` writes
to an image file in the build sandbox, where GRUB's installer wants a block device. The ESP is
512 MiB and holds two systems' kernels and initrds (it was 128 MiB, holding the kernel twice,
for one system). `nix build .#checks.x86_64-linux.worker-image-boots`
boots the image under SeaBIOS and under OVMF and fails unless both reach a login prompt; it needs
KVM, so `bin/check` does not run it.
- **The image is small and the machine's disk is not.** repart minimises the root partition, so
  the overlay is created larger than the image it backs and the guest grows its partition and
  filesystem into it on the first boot. What has to fit is the Nix store, the seed and several
  build directories — none of which are in the image.

A repart image carries the closure's files but not the Nix store's database, so the image
registers it once at first boot, as the installer images do. Without that a fresh machine's
`nix` considers every path invalid and sets about fetching what it already has.

**The harness's credential is the job's, not the machine's.** This paragraph said the opposite
until `docs/design/credentials.md`: Claude Code's `ANTHROPIC_API_KEY` or
`CLAUDE_CODE_OAUTH_TOKEN` was injected at creation, by the same route that carries the worker
token (§ How a machine learns what it is), and every job on the machine spent it. The argument was
that a credential neither scoped to one job nor short lived does not belong in an assignment,
which `docs/design/worker-channel.md` reserves for credentials that are both. What it cost was
pooling, a second harness, and revocation — a token on a machine's disk cannot be taken back from
a machine that is already running — and the blast radius it protected was the job's slice, where
the agent could always read the token anyway. So a job picks a credential when it starts, and
the assignment carries it sealed for that worker and that job; the machine holds none between
jobs.

What is still injected at creation is what is still the machine's: the worker token and the
platform's address, and the model and the effort, each of which is an operator setting a
workflow state, and then a project, can override — the bottom of the chain in
`workflow-grammar-v1.md` § Model and § Effort. Each is injected only when the node names one,
and a node naming it empty names nothing. The executable is not: the platform's is a path on the platform's host, and the image
has its own. `Forge.Workers.mint/2` returns the same set for a machine its owner is provisioning
by hand, and the workers page and both host commands show what it returns.

## Scheduling

> **Extended by `docs/design/provisioning.md`, which is built and is the standard for the gate.**
> What is below is where it started: one slice size for every job, a memory-only gate, and one
> `max_workers` for the node. That note replaced the single number with resources declared per
> job, added `kind` and cores as gate dimensions, and moved `max_workers` and the idle period onto
> a worker template. The rule the gate exists to enforce did not change.

`Forge.Jobs.Scheduler` stopped counting jobs and started measuring memory.

A job's slice was `slice_bytes` — configuration, defaulting to **2.2 GiB**, which is M3's observed
peak (2009 MiB) plus its margin (`docs/measurements.md` § M3). It is now the last link of the chain
a job's memory resolves through, and what a workflow job declaring nothing gets
(`docs/design/provisioning.md` § What a job asks for). A worker's `memory_budget` is its RAM less
a reserve for the system and the Nix daemon. A job is assigned only when its slice fits what the
worker has left. That is the rule `docs/vision.md` states, and the reason it is a rule is the claim
the whole tier rests on: an out-of-memory build kills one job, not the machine.

Two gates were to compose, and they answer different questions:

1. **The window gate** (`docs/design/capacity.md` § Engine support, the third change): may we
   spend an invocation at all? It is per credential rather than node-wide: the pick passes over a
   credential whose window blocks, and a job whose every credential is limited waits, recorded as
   `limited` (`docs/design/credentials.md` § How a job picks).
2. **The memory gate**: does this job's slice fit on a worker we have, and if not, is it worth
   creating one?

The window gate runs first — the scheduler asks `Credentials.for_job/1` before `Workers.provide/2` —
because nothing is gained by creating a machine for a job that cannot start. **The spend gate runs
after placement.** The ticket's allowance and the node's daily cap are asked in
`Forge.Jobs.assign/2`, which runs only once `Workers.provide/2` has returned a worker, so a job the
caps refuse can already have had a machine created for it.

When no connected worker has room, the platform creates one from the smallest worker template
assigned to the job's project that holds it, up to that template's `max_workers`; there is no
node-wide ceiling (`docs/design/provisioning.md` § Whose account). A job that fits no worker and
cannot have one created — the template is at its ceiling, or a machine that exists could hold it
once free — stays `pending`; it is not an error, and the ticket stays `active`. It says why,
though: a `job.waiting` event carries the reason each time it changes, and the ticket's timeline
draws it (`docs/design/provisioning.md` § The gate). A job with no template to be made from —
none assigned, all disabled, none that both takes its kind and is big enough — is a different
answer: the ticket is stuck with that as its reason (`Scheduler.stick/2`), because nothing will
change it until a person does. A chat sticks nothing, not even a ticket chat's ticket — that
ticket's own work may place perfectly well — and waits, with that answer recorded as its wait
reason and drawn on its page.

**2.2 GiB is the sample's number, not the operator's.** `docs/measurements.md` is explicit that M2
and M3 proved mechanism rather than quantity, and that issue #12 replaces both with the operator's
project's numbers. It is a configured default precisely so replacing it is a config change.

## The job slice

One transient systemd unit per job, started by the worker:

```
systemd-run --pipe --wait --collect --expand-environment=no --unit=forge-job-<short id>
            --uid=<per-job user> --property=WorkingDirectory=<worktree>
            --property=MemorySwapMax=0 --property=OOMPolicy=continue
            --property=ExecStopPost=-+<the job's worker directory>/at-exit
            --property=MemoryMax=<slice> --property=CPUWeight=100
            --setenv=<name>=<value> ...
            --property=LoadCredential=forge-secrets:<the job's worker directory>/secrets.env
            -- <nix develop .#env --command> <the loader> <harness>
```

- **`MemorySwapMax=0`.** A slice allowed to swap does not die at its ceiling, it drags the machine
  down to disk speed and takes its neighbours with it. The ceiling should kill.
- **No ceiling below 512 MiB**, `ForgeCore.Workflow.Resources.minimum_memory/0` — the one
  definition, which the grammar, the new-chat form, the templates page, the workers page's offer
  form and the job row's changeset all refuse below, each with a message naming it, and which
  the worker checks again before it makes a unit (below). It is chosen, not measured: nothing
  here has measured Claude Code's footprint, and 512 MiB is a floor under which no agent is
  expected to run, so a smaller ceiling is never a job that runs slowly; at its smallest it is a
  machine that stops working (§ A machine whose systemd stops answering). **The worker refuses too**:
  an assignment whose `memory_max` is below the minimum — or is not a number — is not started,
  and ends at once as an error whose reason names the ceiling and the minimum (a workflow job's
  or a command's `result`, a chat's `failed`). It is the last place a nonsense ceiling can be
  kept from systemd, and it holds against a platform older than the worker. What a bare number
  means is not this rule's business: it is bytes, as it always was.
- **`OOMPolicy=continue`.** The default, `stop`, ends the whole unit the moment the kernel kills
  any process in it for memory — which is what milestone 3's demo recorded as `Failed with
  result 'oom-kill'` (`docs/measurements.md` § The isolation cross), and what turned an agent's
  Gradle daemon dying into the agent dying with it. With `continue` the process the kernel chose
  dies alone: the agent sees its command exit 137 (SIGKILL), and can run it again with less
  parallelism. When the kernel chooses the harness itself, the unit ends anyway, because its main
  process is gone. Under `continue` an OOM kill never touches the unit's result, so a harness
  killed for memory ends with result `signal` and never `oom-kill` — which is why the reading
  below exists. **Observed on the worker image** (systemd 261.2, `nix/worker-health.nix`,
  `docs/measurements.md` § The worker at its ceiling, on the image): a child allocating past a
  512 MiB ceiling was killed alone, its shell saw 137 and carried on, and the unit finished
  `success`; a main process killed there ended the unit with `signal`, `code=killed,
  status=9/KILL`, and `systemd-run` exited 255.
- **The job is told its ceiling**: `FORGE_MEMORY_MAX`, in bytes, in the environment of an agent
  and of a command, and a sentence in both preambles saying what a SIGKILL or an exit status of
  137 most likely means and what to do instead of trying again. The preamble names the variable
  rather than the size, because it is one document for every job and its hash is part of every
  spec.
- **Not `--quiet`.** Without it, `systemd-run` writes `Running as unit: forge-job-….service` once
  the unit exists, and a summary — *Finished with result*, *Main processes terminated with*,
  *Memory peak*, … — once it has ended, both into the same stderr the job writes to. The first
  line is half of what lets the worker believe a bus error (§ How a machine finds out): a job's
  own process only runs once the unit exists, so a stderr that never says the unit exists held
  nothing the job wrote — unless the job rewrote it, which is why the unit's last reading is the
  other half. The summary is taken out again wherever stderr's last line is used as a reason,
  since *Memory peak: 30M* names nothing. **Observed on the image**, where both differ a little
  from what this note first quoted: the unit line is `Running as unit: forge-job-….service;
  invocation ID: <32 hex>` whenever PID 1 had given the unit one, and the summary's labels are
  right-aligned, so each starts with spaces (`          Finished with result: success`).
  `own_line?/1` trims and matches on the prefix, and took both out.
- **The unit's last reading, `ExecStopPost=-+…/at-exit`.** `--collect` and the unit's end take its
  cgroup away, so a reading made from outside after the process has gone finds nothing, and one
  made every few seconds while it runs misses the kill that ended it. So the unit writes its own:
  a script the worker writes into the job's worker directory at `prepare/1`, run by systemd once
  the main process has ended and before the cgroup is removed. `+` runs it as root — the job's
  user may not write into the worker's directory, which is the point: nothing the job ran can
  forge the file — and `-` keeps a failure of it from failing the unit. It copies
  `memory.events`, `memory.peak` and `memory.max`, and the `EXIT_CODE`, `EXIT_STATUS` and `SERVICE_RESULT`
  systemd hands a stop command, into `at-exit.reading` beside it, which the slice reads and removes
  when the process ends (`Slice.ended/2`). POSIX `sh` and nothing else, so it needs no `PATH`. This is how a run knows its
  harness was killed for memory: its main process ended on `killed`/`KILL` and its cgroup
  counted an OOM kill. **Observed on the image**: the reading was root's, and held the events,
  the peak, the ceiling and `exit_code`, `exit_status` and `result` for a unit that finished and
  for one whose main process the kernel killed. It runs in the unit's own cgroup, which is what
  lets a job starve it (§ How a machine finds out).
- **Equal `CPUWeight`.** Proportional shares, not quotas: an agent waiting on inference donates its
  share to whoever is compiling, which is the behaviour `docs/decisions.md` asks for and quotas
  would prevent. `measure/`'s M2 already runs its builds this way.
- **A fresh Unix user per job**, created at assignment and removed after, owning the snapshot and
  the job directory. It is what stops one job reading another's worktree, credentials or outputs on
  a machine where several run at once.
- **Every git command in a job's worktree runs as the job's user, never as root.** A repository's
  hooks and its own configuration are programs — `.git/hooks/*`, `core.fsmonitor`, a filter or
  diff driver, a `url.*.insteadOf` onto `ext::` — and git runs them as whoever runs git. The job's
  user can write all of them, so git run by the worker as root in a tree the job has touched is
  that job's code run as root. Hence the order, which the job's owner (the link's task for a job or
  a command, the conversation's process for a chat) holds from start to end, around the runner
  rather than inside it:
  1. **The user is made first** (`Slice.enter/1`), before the worktree exists.
  2. **The worktree is the user's before any git runs in it** (`Slice.own/2`). Root runs git only
     to clone into an empty volume nothing of a job has touched. A snapshot of a seed or a
     ticket's template, and a tree left by an earlier attempt, are handed over first and
     refreshed as the user — a template's `.git` is the last job's, and a `post-checkout` hook in
     it would otherwise run as root at the next job's `checkout`.
  3. **Git runs as the user** (`ForgeWorker.Slice.as_user/1` runs each command through the slice's `run_as/3`, and `Slice.Systemd.run_as/3` is the `setpriv` to the user's uid and gid, with a `HOME`
     that does not exist so root's own configuration is not read): refresh, a command's detach,
     every conversation turn's commit and push, a job's commit and push, and the head the worker
     reports.
  4. **The files come back to root and the user goes after the last git command**
     (`Slice.leave/2`), and before the worker keeps anything of the tree: a ticket's template must
     not belong to a uid the next `useradd` may hand to somebody else.

  This note said first that ownership was handed back *before* the worker committed, because git
  refuses to work in a repository owned by somebody else. That satisfied git's check and defeated
  its purpose: the owner changed and the hooks and configuration the job wrote did not, so the
  worker's `git commit` ran a job's `pre-commit` as root. A conversation, which commits after every
  turn while the job's user still owns the tree, could not commit at all — git refused, and each
  turn's work stayed on the machine until the agent pushed it itself.
- **`--pipe --wait`** so the runner's existing Port sees the harness's stdout and its exit, which is
  what `ForgeWorker.Job.Runner` is already built around. The unit is the wrapper, not a new
  execution model.
- **The environment is named, not inherited.** systemd starts the unit with its own default
  environment rather than `systemd-run`'s, so everything the runner composed — `PATH`, `HOME`, the
  job directory, the harness's own variables — is passed as `--setenv`. This is why the slice is
  told the environment in `prepare/1` rather than only the command in `wrap/3`.
- **A secret is never in the unit's environment.** It was: named as `--setenv=NAME` without its
  value, which `systemd-run` read from its own environment, on the reasoning that the value then
  reached systemd over the bus rather than sitting in an argument vector. The bus is the problem.
  A unit's `Environment=` is a property systemd shows every user on the machine — `systemctl show
  -p Environment` needs no privilege, and `systemd.exec(5)` says so under `Environment=` — so every
  job on a machine could read every other job's credential, git token and project secrets for as
  long as it ran, another project's included, and the forwarding shell had put each value in
  `env`'s argv besides. Now every `{:secret, _}` value is written to a file in the worker's own
  directory, which only root can enter, and the unit is handed the file with
  `LoadCredential=forge-secrets:<path>`: systemd reads it as root and gives the unit a copy only
  its user can read, at `$CREDENTIALS_DIRECTORY/forge-secrets`. A shell inside the process loads it
  and `exec`s the harness or the script, innermost, inside `nix develop`
  (`ForgeWorker.Job.Exec`). The bus carries the path; no argv carries a value; the worker removes
  the file when the process has ended. `Slice.Direct` has no unit, and its process reads the file
  where it is.
- **The command line reaches the process as written: `--expand-environment=no`.** By default
  systemd substitutes `${NAME}` anywhere in a unit's arguments, and an argument that is a whole
  `$NAME`, from the unit's environment before the process runs, and a name it does not know
  becomes nothing. The loader's `${CREDENTIALS_DIRECTORY-}` is one — systemd looks up a variable
  named `CREDENTIALS_DIRECTORY-` — so on the image the loader always fell back to the path in the
  worker's own directory, which the job's user cannot read, and every run holding a secret ended
  `Permission denied` before it started: every agent job and every chat, the credential being
  one. A command's argument holding `${...}` or a whole `$NAME` was rewritten the same way; a
  prompt never was, since it reaches the harness through stdin. The suite holds the flag
  (`Slice.Systemd.flags/1`); `nix/worker-health.nix`'s `secrets` item is written to show a value
  arriving through a real unit, and has not yet run. systemd 254 and later.

This is behind `ForgeWorker.Slice`, with two implementations: `Slice.Systemd` as above, and
`Slice.Direct`, which is what the runner does today — spawn the process with no unit and no limit.
`Direct` is not a mock. It is how the worker runs during development on a machine without systemd,
and it is the only implementation that can be exercised in a container. The same substitution is
what `measure/`'s selftest already makes for the same reason
(`docs/design/measurement-harness.md`), and stamping which one ran is part of the record there and
here.

### What the slice may see: the archive

A job's directory holds one more thing than the files the worker wrote: `archive/`, the project's
past, which is a mount (`archive.md`). The worker serves it itself, over a unix socket in a directory of its own
(mode 0700, named at random, under the temporary directory: a socket's path may be 107 bytes and
the job's own directory can make it longer), and root mounts it with the kernel's 9p client, read-only, `nosuid`, `nodev`
and `noexec`, after the unit's user owns the job directory and before the unit is started. The
unit is given no mount namespace of its own (`Slice.Systemd.flags/1` has no `Private*` or
`Protect*`), so what is mounted on the host is what the job sees.

- **The order is the point.** Made after `Dir.prepare/3` **and after `slice.prepare`**, which hands
  the job directory to the job's user with a recursive `chown` and would walk a mount already there —
  a download of every file in it, and an error on every one — and before the process starts; released
  in the runner's `finish/2` and, idempotently, in `ForgeWorker.Slice.leave/2`, ahead of the
  `chown -R` that takes the job's files back. `Slice.leave/2` is the one call all three endings of a
  job go through.
- **A resume is a new prepare**: the old mount is released first, and the socket and the cache are
  new.
- **Nothing on this machine is exposed that was not already**: the server answers what the
  platform's door lists for that job's token, and its socket is where only root can connect, once.
- **`FORGE_ARCHIVE=9p`** selects the kernel mount, as `FORGE_SLICE` selects the slice; unset, a
  worker leaves a README in the folder saying there is no archive on this machine. The image sets
  it and loads `9p` and `9pnet_fd`.

### What the slice reads while a job runs

A ceiling that binds is visible from outside the job only in its cgroup, and the cgroup is plain
files: `/sys/fs/cgroup/system.slice/<unit>/` — `Slice.Systemd.unit_name/1` names the unit —
read with ordinary file reads, which is also why they still answer when PID 1 does not. Behind
`ForgeWorker.Slice` as `memory/1`, so the runner does not know which slice ran and `Slice.Direct`
simply has nothing to say:

- `memory.events` — `max` (the ceiling was reached and memory is being reclaimed or throttled),
  `oom` and `oom_kill` (a process in the job was killed for memory);
- `memory.current`, `memory.peak` and `memory.max` — now, the most so far, and the ceiling;
- `memory.pressure` — the `full avg10` figure: the share of the last ten seconds in which every
  process in the job was stalled on memory at once.

**Sampled every five seconds, and only while a run is live** (`:memory_sample_ms`): from the
process's spawn to its exit, each correction round from its own, a conversation for as long as
its process lives. What a sample means is `ForgeWorker.Job.Memory`'s, which is pure, and the
events it makes are `claude-code-events.md` § Memory's. What a run ends with — the ceiling, the
peak and the OOM kills — comes from the unit's own last reading (`at-exit`, above) when there is
one, and from the last sample when there is not.

**Sustained pressure is `full avg10` at or above 20% on two samples in a row.** Twenty percent is
a guess — nothing here has measured an agent at its ceiling — and it is a configuration key
(`:memory_pressure_full`) rather than a constant, so moving it is a change to the worker's
configuration and not to its code; nothing reads it from the environment, so on the image that
is still a new release. Two samples is ten seconds of
a job doing little but waiting for pages: short enough to say so while it is happening, long
enough that one bad second is not an episode.

## Volumes and the seed

Each job gets its own worktree and build directory, snapshotted from a warm seed.

**The seed is a full clone plus its warm build directory in a btrfs subvolume — not a git
worktree.** `docs/design/measurement-harness.md` § M2 gives the reason: a worktree's `.git` is a
file pointing at the parent repository, so four snapshots would share one index and one HEAD and
collide. This is a change from milestone 1, where the platform ran `git worktree add` on its own
disk; that call goes away with the path dependency.

**The seed is maintained, not derived.** M1 settled this and it is the one place a measurement
moved the design: a build directory produced reproducibly from the dependency closure is rejected
by the toolchain (every dependency rebuilt, no better than cold), while a warm build directory
copied from another checkout path rebuilds only the project's own sources at 1.34× a warm local
build. So the seed is a blob somebody keeps up to date, held in the store under
`seed/<project>/<seed_id>`, and refreshing it is an operator action with a Mix task behind it.
`docs/measurements.md` says M1 variant (b) is unrun and could lighten this later; nothing here may
assume the heavy form is permanent, which is why the seed reaches the worker through
`Forge.Storage` like any other blob.

Transport is a compressed tar of the subvolume's contents, unpacked into a fresh subvolume on the
worker. Not a `btrfs send` stream: that would require the producer — the platform host, or whoever
refreshes the seed — to be btrfs too, and the PoC may not assume it. `btrfs send` belongs next to
`seed_create` in the harness when both ends are btrfs.

**The seed is fetched per project, on the first job for it, not before `ready`.** This note said
the opposite first — boot, join, populate the Nix store, fetch the seed, *then* report `ready` —
and that ordering cannot be built, because a machine does not know what project it is for until it
is assigned something. Pinning a worker to a project at creation would fix that and cost more than
it is worth: `max_workers` is 1 in the PoC, so a pinned machine is a queue that stops the moment
two projects both have tickets. So the assignment carries the seed's key and a token for it, the
worker fetches once and keeps it, and every later job for that project snapshots what is already
there. The machine reports the seeds it holds in its join payload and in `ready`.

What that costs is that the first job for a project pays for the download inside its own wall
clock, along with populating the Nix store, which happens on the first `nix develop` for the same
reason. What it buys is a machine that is assignable as soon as its release is up, and one machine
that can serve every project. M4 measures both as phases of the first job, which is where they
now are.

**A worker with no seed still works.** It clones the repository and builds cold. The seed is what
makes the demo fast, not what makes it correct: a project nobody has published a seed for, and a
fetch that fails, both end in a clone rather than an error.

Per job: `btrfs subvolume snapshot <seed> <job worktree>`, then check out the ticket branch in it.
On job end the snapshot is deleted — after the push and the transcript upload, because everything
that must survive has left the machine by then. Behind `ForgeWorker.Volume`, with `Volume.Btrfs`
and `Volume.Copy` (`cp -a`, delete by `rm -rf`) — again the substitution `measure/` already makes,
and again not a mock: `Copy` is correct, just without the sharing.

**A snapshot is not cleaned, and a reused worktree is.** `git clean -fd` is what stops a run
inheriting what a dead one left behind, and it is exactly the command that deletes the warm build
directory the seed exists to carry. A fresh snapshot has nothing to inherit, so it only checks out
the branch; a worktree that survived a previous run is cleaned. Relying on the build directory
being in `.gitignore` would work for most projects and fail silently for the rest.

### The ticket volume: warmth between a ticket's own jobs

The seed makes a job's *first* build fast. It did nothing for the second, and a ticket is several
jobs: implement compiles the ticket's changes into a snapshot, the snapshot is deleted when the
job ends, and verify snapshots the same cold seed and compiles them again. The worktree is keyed
by job id, so nothing carried between them.

**So a ticket gets a volume of its own, and it is a seed one level down.** `volumes/ticket/<n>` on
the machine, made by snapshotting the project's seed on the ticket's first job here, and replaced
by a snapshot of the finished worktree when a run ends. The next job for that ticket snapshots the
ticket volume instead of the project seed, and starts warm for the code this ticket has been
writing rather than the code the seed was published at.

Every rule above survives, because the ticket volume is a *template* and never a worktree a job
runs in:

- **A job's worktree is still per job and still disposable.** It is snapshotted from the template,
  and deleted when the run ends, exactly as before.
- **A fresh snapshot is still not cleaned, and a reused worktree still is.** The template is only
  ever a snapshot source, so `clean: false` keeps meaning "this tree has nothing a dead run left".
- **The template's HEAD does not matter.** `ForgeWorker.Checkout.Git`'s private `reset/4` does `checkout -B <branch>
  FETCH_HEAD` before `reset --hard`, for the seed's sake — a seed is on whatever commit it was
  built at — and that repoints a ticket volume sitting on the last job's commit just as well.
- **A worktree is a volume however it was made, a cold clone included.** The warm paths snapshot
  *into* it, so there it is one before git sees it; a cold clone makes the empty volume first and
  clones into that, because `git clone` is happy with a directory that already exists as long as
  it is empty. A worktree the clone created itself is a plain directory, and `btrfs subvolume
  snapshot` refuses a source that is not a subvolume — so a ticket whose first job on the machine
  was a cold clone would promote nothing, find no template next time, and clone cold again for the
  whole life of the ticket. A volume the machine will not make is a warning and a colder next job,
  never a failed run: warmth is not correctness.

**Promotion happens only after the run committed and pushed**, and that is what makes the template
safe to snapshot without cleaning. `Checkout.squash/5` settles a conflict the run left open and
then does `reset --soft origin/<branch>` and `add -A`, so after a successful run every untracked
file that was not ignored has been committed,
and what is left beside the checkout is the ignored build output the whole mechanism is for. A run
that failed before it pushed keeps its worktree's untracked debris, and promoting that would hand
the next job exactly the inheritance the clean rule exists to prevent. So a failed run promotes
nothing and the ticket keeps the template it had.

**And a state that declares no `changeset` promotes nothing either**, for the same reason read
the other way: it never commits, deliberately, so its tree is scratch to the end
(`docs/design/git-hosting.md` § Non-fast-forward on a ticket branch). Promoting it would let the
ticket's next job inherit work nobody accepted and commit it with its own `add -A` — the branch
reached by the long way, after the short one was closed. The ticket keeps the template it had and
the next job starts colder, which is what a cache is allowed to cost.

**Only ticket branches.** A conversation holds one worktree for the whole of its life
(`ForgeWorker.Job.Conversation` prepares once and discards at close), so it already keeps its own
warmth and a template would be a second copy of it. The branch name becomes a path here, so it is
matched against `ticket/<number>` before it is used as one rather than trusted because the
platform sent it — the same reason `Forge.Storage.Key` validates a key the platform built.

**It is machine-local, and nothing announces it.** No upload, no new channel message, and nothing
tells a machine that a ticket merged or was abandoned — the platform's messages are `assign` and
`cancel`, and a conversation's `message`, `interrupt` and `close`. So a ticket volume
is swept by age like the job directories beside it, defaulting to two days: long enough to cover
a ticket blocked on a question overnight, short enough that a machine which never dies is not
holding a volume per ticket it ever touched. The exclusive bytes are what that ticket's builds
wrote, which M2 measured and which is the number that matters on a real host.

**On `Volume.Copy` promotion is a full `cp -a`.** On the image it is a btrfs snapshot and costs
nothing; on a machine without btrfs — a development machine, a container — each promotion copies
the tree. Correct either way, and slow in the place that is already slow.

**A tool's dependency cache is build output like any other, and belongs in the checkout.** Every
job's `HOME` is its own and goes with the job directory, so a Gradle, npm or cargo cache in the
default place under `HOME` is fetched again by every job on every machine. Pointed at an ignored
directory inside the checkout instead — `GRADLE_USER_HOME="$PWD/.gradle-home"` — it is carried
exactly as the build directory is: in the seed when the seed was published with it warm, and in the
ticket's volume from one of its agent jobs to the next on the same machine. A command job
snapshots the ticket's command copy when it has one and the ticket's volume otherwise, and leaves
a copy only when its command declares `keep_build` (§ The command copy). There is no shared cache
between jobs beyond these, and no key that declares one: the first project to hit
this measured 343 MB fetched per job. Pointing the cache at a
directory outside the checkout, which is the obvious fix, is the one that loses it — nothing
outside the checkout and the Nix store survives a job.

Forge itself is the worked example, in `bin/lib/mix-cache.sh`: Mix installs Hex into `MIX_HOME`
and Hex caches the registry and every tarball it downloads in `HEX_HOME`, both under `$HOME` by
default, so each job reinstalled Hex and refetched the registry however warm its `deps/` was. The
gate exports both into the checkout — `.mix-home/` and `.hex-home/`, ignored beside the build
directories — for its own processes only, so an operator's `~/.mix` is neither read nor written.
Every script here that runs `mix` sources that one file instead of exporting the pair itself, so
they cannot disagree about where Mix's home is: `bin/check` owns the caches and installs Hex when
they answer nothing, and `bin/e2e-chat` only borrows what the gate built and so asks first — with
`mix hex.info`, in the environment it would export, because a `.mix-home/` that exists and holds
no archive would otherwise take an operator with a warm `~/.mix` to no Hex at all. Asking whether
the directory is there instead is the validate-then-act trap `CLAUDE.md` § Rules names: the guard
has to ask the question the operation asks.

**What a carried `_build` does and does not save**, since the path changes every job and § Volumes
and the seed's 1.34× is the only figure this note had. `Mix.Tasks.Compile.Elixir` puts
`File.cwd!()` into its manifest's `cache_key` and `Mix.Compilers.Elixir` recompiles the app when
that key differs, and a job's worktree is `worktrees/<job_id>` — a new absolute path every job. So
**every dependency survives and the project's own sources do not**: at a new path with the volume's
`_build` in place, `platform` recompiles `forge_core`'s 29 files and its own 182 and leaves all
sixty-odd Hex dependencies alone, 13 seconds against 122 to build the same thing from fetched deps;
`core` and `worker` together, 3 seconds against 23. Measured here, and the tests pass on the result.

The residue is real but small — of the order of fifteen seconds a job across the three projects —
and nothing a build script can reach: the key is the working directory, not the build path, so
`MIX_BUILD_PATH` and `MIX_BUILD_ROOT` miss it, and a symlink misses it too because `File.cwd!()`
resolves to the physical path. Closing it means *giving* the job a stable absolute path — a bind
mount, or a worktree keyed on the ticket rather than the job — which changes the job slice rather
than a cache. Worth knowing before anyone reads a per-job recompile as the volume having failed.

What this deliberately does not do is move warmth *between* tickets. When a ticket merges, its
volume is the best possible starting point for the next ticket on that machine, and promoting it
to be the project's local base is the obvious next step — and a separate one, because it needs a
merge signal the channel does not carry today. Publishing a new project seed from it is the step
after that, and it is not free: the store is content-addressed per whole archive, so it costs a
full seed upload per merge and a full download on every machine that later wants it. Both wait for
the idle period's own question to be answered, because how often a machine is destroyed is what
decides whether local warmth is worth keeping at all.

**Which seed is current is the database's.** `projects.seed_id` holds it, set by `mix
forge.seed.publish PROJECT DIRECTORY`, which archives the directory, names it by the archive's own
hash and uploads it. The store has no listing and is not getting one (`docs/design/storage.md` §
The behaviour), so nothing can discover the current seed by looking.

### The command copy: warmth between a ticket's commands

The ticket volume above is filled by agent jobs, and `implement.md` forbids an agent to compile or
test in its own checkout, so what it promotes holds sources and no build. A command job started
from it and from the seed had nothing compiled to start from: every `static` and `test` of a
ticket began at `==> hex` and compiled every dependency again, and a ticket whose agent used them
as its edit loop ran dozens. (Ticket 76 has the counts, from ticket 66's logs.) **So a ticket's
commands pass a build to one another themselves, in a copy of their own.** This reverses what this
note said before — that a command promotes nothing, so a failing or killed run cannot poison the
next — and the reversal is bounded by the rules below.

**The shape.** A command whose definition says `keep_build: [0, 1]`, and whose script exits *on
its own* with one of those statuses, leaves its tree on the machine as the ticket's **command
copy**: `volumes/command/<ticket id>`, and beside it a marker, `volumes/command/<ticket id>.json`,
holding `epoch`, `job_id`, `command` and `commit`. The ticket's next command on that machine
snapshots the copy instead of the ticket's volume, so what the earlier one compiled is there. A
command that declares no `keep_build` keeps nothing, which is every command in every workflow
written before this existed: nothing changes for a project until its workflow says so. Forge's own
`check`, `static` and `test` declare it, in `.forge/common.yml`, since 0.27.0.

**What a command starts from, in order:** the ticket's command copy, unless the command says
`warm_start: false` or there is none usable; then the ticket's volume; then the project's seed;
then a clone. Whichever it was, its tracked files are exactly the commit it was invoked at
(`Checkout.detach/3`). A copy's untracked files are removed (`git clean -fd`, no `-x`), so what a
script left lying about is not inherited and what an ignored directory holds — `_build/`, `deps/`,
`.mix-home/` — is. This is the opposite of the ticket volume's rule, and for the opposite reason:
the ticket volume is promoted only after a push has committed every untracked file, and nothing
pushes a command's tree.

**Keyed by the ticket's id, not its branch.** Ticket numbers are per project and one machine can
serve several projects, so a path built from `ticket/<n>` would hand project A's copy to project
B's ticket of the same number (the ticket volume has exactly that fault, proposed separately as
`ticket-volume-shared-across-projects`, and is otherwise left alone). The platform sends the
ticket's id in the assignment's `warm` and the worker matches it as a UUID before it becomes a
path; the branch is still matched against `\Aticket/\d+\z` to decide whether a command keeps or
uses a copy at all. **A conversation's command (`chat/…`) neither keeps nor uses one**, and neither
does an agent job or a conversation: `Workspace.prepare/3` never looks at `volumes/command`.

**Nothing is checked on a copy, and nothing crosses a ticket.** The copy is used without a key on
lock files or on the toolchain, because it never leaves its ticket: what moves under it is the
ticket's own commits and what a refresh or a rebase takes in from `main`, and the build tool
notices those as it does in any checkout (Mix records the locked version of a dependency and the
Elixir and OTP release it was built with, and recompiles what differs). *What a cache from another
ticket may share* is nothing. **The accepted gap:** a change in the Nix environment that the build
tool cannot see — a C library a native dependency links against — is not caught, and only a ticket
that edits its own Nix files can hit it. `warm_start: false` on a command is how a project keeps
its gate from reading what other commands left, and **Clear** (below) is how a person does.

**Which endings keep.** Only a script that exited on its own with a status the command lists. A
timeout, a cancel, a kill at the memory ceiling (which reads as status 255 — `commands.md`, § What
the row holds) and a script that never ran keep nothing, whatever `keep_build` lists, and the
ticket keeps the copy it had. `ForgeCore.WarmBuild` names the reasons a build was not kept —
`keeps_nothing`, `status`, `timeout`, `cancelled`, `killed`, `failed`, `not_run`, `not_a_ticket` —
and the sentence for each, which the log's last line, the command's page and the API all use. The
command runner tells the link how the script ended; the link does not infer it from the text of a
reason.

**One lock per ticket, and a keep that cannot be half-done.** The worker is one BEAM, so
`:global.trans/4` on `{CommandCopy, ticket id}` covers reading the marker and snapshotting the
copy, keeping, and sweeping. A keep runs in this order: snapshot the worktree to a sibling
(`<id>.keeping.<random>`); delete the marker; delete the old copy; rename the sibling into place;
write the marker (a temporary file, then a rename); touch the copy. A copy without a marker is
unusable, so a crash at any step leaves the old copy or none. When two of a ticket's commands run
at once on one machine both start from the same copy and the one that finishes last replaces it;
the other one's build is discarded and built again by a later command.

**Clear is an epoch, not a deletion.** `tickets.warm_epoch` starts at 0 and **Clear** adds one, in
the same transaction as its Activity event. The assignment carries the epoch, the worker writes it
into the marker when it keeps, and uses a copy only when the marker's epoch equals the assignment's.
So a clear makes every copy of the ticket on every machine unusable, an offline machine's
included, with no message sent and no clock compared; a command assigned before the clear keeps its
copy under the old epoch, which is unusable too. The space is freed when a later command's keep
replaces the copy or by the sweep.

**The scheduler prefers the machine holding the copy.** § Scheduling's `offer/3` sends a command
that would start from a copy to the machine of the ticket's latest usable one — kept, not cleared,
not past its two days, on a machine not destroyed — when that machine takes the command. When it
has no room *now* the command waits up to two minutes (`:warm_wait_ms`), with the `warm` wait code
and the sentence `ForgeCore.WarmBuild.wait_sentence/0`, and no machine is created for it; after
that it goes wherever it would have gone. It does not wait when the machine is gone, disconnected,
set not to take commands or not serving the project, when the ticket has no usable copy, or when
the command says `warm_start: false`; and a preference never widens the gate:
`docs/design/provisioning.md` § Affinity on resume. Two minutes is about what a cold build of one
project's tests costs.

**Sweeping, and who sweeps.** A copy is deleted two days after the ticket's last command *on that
machine* (the platform's `:warm_retention_ms`, and the worker's sweep at the same two days),
whether or not that command used or kept it: any command of the ticket touches the copy, so the platform can read "two days after the last command there"
from its own rows. It goes in the same sweep as the ticket volumes (§ What a machine that never
dies accumulates). **A command job now runs the end-of-job sweeps**, job directories, ticket
volumes and command copies, when it runs to its end, as an agent job does (one that fails before its script runs sweeps
nothing); before this a command swept nothing, so a machine
that takes only commands had never swept anything, and that is where copies live. A command also
discards a worktree it finds already there before it prepares one: a command never resumes, it
runs again from the start.

**Failing is a colder next command, never a failed one.** A copy that cannot be taken falls back to
the next source with a `copy.unused` warning in the worker's log; one that cannot be kept ends the
command as it ended, with the last line of its log saying why (`failed`) and a `copy.unkept`
warning (`docs/design/worker-log.md`). A keep that fails before or at its snapshot leaves the old copy and its marker intact. One that fails after (`CommandCopy.replace/5` removes the marker, then deletes the old copy or moves it aside when it is held, and only then renames the snapshot into place and writes the new marker) leaves the ticket with no usable copy, so its next command starts colder, never failed.

**What stays cold, and nothing here measures it.** The first command of a ticket on a machine is
cold, and a command on another machine than the copy's is too. A command that starts warm still
recompiles the project's own sources, since Mix's manifest key holds the absolute path and a job's
worktree is a new path every job (§ The ticket volume has the figure for `platform`, 13 seconds
against 122 from fetched dependencies, measured for a carried `_build`). **No saving from the copy
has been measured**: no job of the ticket that built it ran on the worker that has it, and this
note claims no figure.

**What a copy may hold.** A command given project secrets keeps its tree like any other, so what
its script wrote into the tree, a secret included, can be on disk for the ticket's later commands
on that machine (`docs/design/secrets.md`). **A copy is never uploaded or stored** — the store holds only the facts of it (where a
command's tree came from, whether its build was kept, its size and the sizes of its ignored folders)
— **but it can be read on request**: a member, or a token holding Build copies *read* that reaches the ticket, browsing, reading or downloading a
copy (§ Looking into a copy) is shown its bytes as the machine holds them, passed through the
platform and unmasked, so a secret a script wrote into the tree is readable that way by every member
of the project (`docs/design/secrets.md`).

**Not built here:** a base shared across tickets, built once per lock file, so a ticket's first
command starts warm; uploading a copy so a command on another machine starts warm; deleting a copy
at a clear; a stable worktree path per ticket, which is what would stop the project's own sources
recompiling.

### Looking into a copy (ticket 84)

A command that started warm and was still slow could not be diagnosed: the log had no times, the
steps around the script were not measured and what the copy held was visible to nobody. This
subsection is what a person, a script and an agent can look at now. **None of it reads a build
tool's output**: it reads times, files and folders, so it is the same for Mix, Cargo or anything
else. It makes nothing faster; what it shows is for other tickets. **It is built**; its
*Not verified here* is at the end.

**Steps, timed on the machine.** `ForgeCore.CommandSteps` names them in the order a command's page
lists them. On a clone that is the order a command takes them; a command from a copy, the ticket's
volume or the seed takes `own` before `fetch` and `reset`. They are `snapshot` (the copy, the
ticket's volume or the seed, the seed's download included; skipped
`no_source` on a clone), `fetch`, `reset` (checkout, reset, clean and the detach), `own`,
`devshell`, `script`, `ignored` (listing what git ignores, below), `hand_back`, `keep`, `upload`,
`discard`, `sweep` and `other`. The first ten are the criterion's list plus `ignored`; `discard`
and `sweep` are timed because on `Volume.Copy` discarding is an `rm -rf` of the whole tree, which
would otherwise hide in `other`. **`other` is the whole run less the others, so the steps add up
to the command's time on the machine by construction**, measured from the start of the job's task
to just before the terminal message. A step that did not happen carries a reason and **never a zero**
(`no_source`, `no_env`, `unmeasured`, `not_run`, `not_kept`, or the `ForgeCore.WarmBuild` reason a
build was not kept for). The worker reports them in the `result` and in a command's `failed`
(`worker-channel.md` § Protocol 18), and the platform keeps one `command.step` event each, a
lifecycle event outside `job.harness.*`, so `forge_event_swept/1` keeps it for good
(`storage.md` § Retention).

**Devshell against script.** A one-line `sh` wrapper inside `nix develop --command`, innermost,
just before the script and after the secrets loader, writes the wall clock in milliseconds
(`date +%s%3N`) to `$FORGE_JOB/.forge-script-started` (`Slice.Systemd.prepare/1` chowns the job
directory, so the job's user can write there). That number is when the script started: `devshell` is
spawn to it, `script` is it to the exit.
A marker that is missing or out of range makes `devshell` `unmeasured` and `script` run from spawn.
A job can only falsify its own split.

**Lines, live, with times.** A tailer (`ForgeWorker.Job.Lines`) polls the log file every 250 ms
from its offset, so the file is written by the same `>>"$log" 2>&1` as before and **the log agents
read is unchanged** (no times, its two `forge:` lines included). Each line is masked on its own, as
events are (`secrets.md` § Masking), and for the live text only bytes that are not UTF-8 are replaced and a
line is cut at 4 KiB. They are sent as `lines`, unacked, and after every join the worker sends again
the lines it still has: from the first, or, once it has more than the platform holds, from the first of
the last 20,000. A line without a newline is held to 64 KiB.
The platform holds up to 20,000 lines of a command in memory and drops them five minutes after it
finishes or is cancelled, and at once when it goes back to the queue (its next run starts again from
line 0). It takes a batch from the line it expects next, or from a later one only when it holds
nothing (it restarted) or the worker has dropped lines while it was away: from any number up to a
billion, and what it holds then starts there; a number past that is ignored. It trims by the batch,
so a machine cannot make it do work proportional to a number it sent.
A cancelled command's late result still records its steps.
**No line is an event** (a forge `check` prints about 2,100 and ticket 80 ran 33 commands,
against the 280,000 rows ticket 64 cut the log down at). At the end a second blob,
`job/<id>/times-<attempt>-<nonce>.txt`, one decimal millisecond per line of the log, is uploaded beside
the log under the key and token in the assignment (`store.times_key`, `times_token`), so the times
outlive the lines. It is uploaded only when the masked log has as many lines as there are times:
masking a value that spans lines joins them, and then there is no blob and a `times.unkept` line in
the worker's log (`worker-log.md`).

**Folder sizes, saved at keep.** What a person asks first of a 60 GB copy is where the gigabytes
are. At keep the worker lists what git ignores with
`git --no-optional-locks status --porcelain=v1 --ignored=matching --untracked-files=all -z`, keeping
the `!!` lines (the traditional mode would list `platform/` for `platform/_build/`, which is wrong
here), **as the job's user, before the hand-back**: git never runs as root in a tree a job wrote.
Each path is resolved in the tree the copy is about to be snapshotted from, one component at a time with `lstat` before it is sized, and
one that crosses a link is dropped and counted in the rest. The keep's one `du -x -P -B1 -s -0
--files0-from` replaces the walk that measured the copy: the ignored entries first and `.` last, and
GNU du counts an inode once across its arguments, so `.` is everything else and the figures add up
to the total. The record, on `jobs.warm_folders`: at most 50 folders, largest first, `more` (what
the others add up to), `loose` (ignored files in no ignored folder, a count and bytes) and `rest`.
It outlives the machine and the copy.

**The explorer asks the machine, live.** A person browses any of a ticket's copies still kept on a
machine (the latest on each, cleared ones too), folder by folder, reads a file and sees its hash.
The platform sends `explore` over the channel and nothing of the copy is stored there. Folder sizes
are not measured while browsing: only the saved ones are shown. A folder lists 200 entries at a time,
folders first, then by the bytes of the name. A **text** file is one with no NUL in its first 1 MiB and
valid UTF-8 once a sequence cut at the limit is dropped; its first 1 MiB is shown. Fifos, sockets and
devices are `other`. Names, paths and link targets travel base64, because a name need not be UTF-8.
Exploring and downloading run on the machine at normal priority with no limit on how many at once
(`ForgeWorker.Explore.Tasks`, a `Task.Supervisor` with no cap): they may slow the jobs on that
machine, and that is chosen.

**Path safety is the machine's own check** (`CLAUDE.md` § Rules: a guard uses the model of the
operation it guards). The ticket and job ids are matched as UUIDs before they become a path, and the
copy is looked for under the ticket's id, never the platform's word. `..`, `.`, empty components, a
NUL and an absolute path are refused before any filesystem call. After the hand-back a copy belongs
to root and its root is mode 700 (`Slice.Systemd.leave/2` goes through the same `chown` as `own/2`,
which ends with `chmod 700`), and nothing writes into it while it is held: a command snapshots it
and a keep renames it. So the path is resolved from the copy's root one component at a time with
`lstat`: everything before the last component must be a directory and is never a link; a file is
opened once and its handle's stat must be the same regular file (device and inode) the `lstat` named;
a last component that is a link is answered with its target as text when its facts are asked, and is
never followed: listing it is `not_a_folder`, hashing it `not_a_file`, and downloading it puts it into
the archive as a link. A folder is
handed to `tar`, which does not follow a link inside it. The BEAM has no `openat2`; the walk
is the same resolution the kernel does, because nothing can change the tree in between.

**The hold.** Opening a copy keeps it as it was until ten minutes after the last action anyone took
on it, a person or a token. An empty file, `volumes/hold/<ticket id>.<job id>`, is the hold on that
copy; its mtime is the last action: every `explore` touches it under the ticket's lock, and a running
download touches it every 60 seconds, so a 60 GB download that outlasts ten minutes is not cut off.
It is fresh for ten minutes (`:hold_ms`). **A keep while the copy is held does not delete the old copy: it
renames it to `volumes/held/<ticket id>.<job>`** (its hold file stays where it is), one rename on btrfs and on
`Volume.Copy` alike, outside `volumes/command/*`, which the sweep's wildcard would take for a
ticket. The new copy takes the place as usual and is not blocked; the person goes on looking at the
one they opened, which the explorer finds by ticket and job in either place. The two-day sweep skips a
held copy. `ForgeWorker.Explore.Holds` deletes moved-aside copies whose hold has lapsed, every minute
and at each end-of-job sweep. Holds are files, so they survive a worker restart.

**Download.** A whole copy or one folder is one uncompressed POSIX tar made by GNU tar
(`--format=posix --one-file-system`, no `-h`, so links go in as links), with entries named from
the copy's root for the whole copy (`./…`) and from the folder's own name for a folder; a single file is sent as itself. It is streamed machine to platform to browser as it
is packed (`worker-channel.md` § Protocol 18), with no size limit, no `Range` and nothing stored; one
cut off halfway starts again from the beginning. It works only while the machine is connected.

**What a person may see of it, and what is not masked.** Every member of the ticket's project, over
the browser, the JSON API and MCP, and a token holding Build copies *read* whose reach includes the ticket (`tokens.md` § The areas; a
person's token is a reader here as a project's is). A running
job's token is refused. **A copy is not masked** (file content, hashes and downloads are the copy's
bytes; the worker holds no secret value between uses, and masking would change hashes and break
archives): it is added to groups of files and pages in `secrets.md`. The live lines are masked, since they are the log.
Nothing is recorded about who looked.

**Not verified here:** the hold's rename of a btrfs subvolume into `volumes/held` on a real machine;
the marker under a real `systemd-run`; `tar` and `du` on a real 60 GB tree; Bandit's backpressure
(whether `chunk/2` blocks enough to hold a slow browser), where the suite proves the bytes and not the
pacing; a proxy that buffers the worker's POST, which would store the download on its own disk
(`docs/deploy.md`); the number of live lines a real Rust build prints against the 20,000-line cap and
the page's 1,000 rows. **No saving or slowness is measured or claimed**: the steps are what would
measure the ownership change and the saving, and no real command has been timed.

## Git

**LFS rides along.** A checkout's `.git/lfs/objects` is inside the tree a seed archives and a ticket
volume snapshots, so both carry the objects a checkout holds and a job snapshotted from either
downloads only the objects it lacks: the smudge takes a local object before it asks the platform.
**The checkout also holds a credential helper that answers only the platform's host**
(`git-hosting.md` § The job's own git), so an LFS endpoint the agent configures itself is handed no
token. Both are ticket 65; the worker needs protocol 14.

The worker no longer shares a disk with the platform, so it clones and pushes over HTTP.

**The endpoint and the token are milestone 4's**, and `docs/design/git-hosting.md` is the note
that owns them: `git http-backend` behind a plug at `/git/<project>.git/*`, a `git_tokens` row
scoped to one project, one capability and — for a write — one `refs/heads/ticket/<n>`, and a
`pre-receive` hook that enforces the ref from the environment the CGI wrapper set. This note
proposed a thinner version of both while milestone 4 was being written in parallel; milestone 4's
is the one that exists, and it is better in every respect the two overlap on.

What is this milestone's is *where the token is issued and who spends it*. The issuing point
moves from `Forge.Jobs.start/1`, which no longer exists, to `Forge.Jobs.assign/2` — still the one
choke point every billed invocation passes — and the credential travels in the assignment rather
than into a runner in the platform's own BEAM. It is revoked when the job ends, as before.

**The clone, the push and the squash are the worker's.** `ForgeWorker.Checkout` is the whole of
what changes when the worker moves to another machine, which is what its own note predicted; this
milestone is the move. The agent gets `FORGE_GIT_URL` and `FORGE_GIT_TOKEN` in its environment as
it always did, so it can fetch and push on its own, and the worker pushes what the run left before
it reports anything.

**One commit per run, taken from the remote rather than from HEAD.** The worker resets the
worktree to the branch as the platform has it, stages everything and makes one commit. The
obvious version — `git add -A`, commit if anything is staged, push if we committed — is wrong
against a real agent, and the first end-to-end run on a real machine is how that was found: Claude
Code committed its own work, so nothing was staged, so nothing was committed, so nothing was
pushed, and a converged job left its changes on a machine that was about to be destroyed. The
squash is what makes the agent's commits part of this run's change instead of history the worker
walks past.

**Boundary with milestone 4, as it turned out.** `docs/poc-plan.md` files smart HTTP under
milestone 4, and this note originally recorded a scope call to take the minimum of it early,
because a remote worker cannot work without one. The two milestones were then built in parallel
against the same base, so both arrived. Milestone 4's git hosting stands and this milestone's
thinner version was dropped whole on landing — a `Phoenix.Token` with a `%{job_id, repo, branch}`
claim, and a plug that authorised from it. Nothing was lost: every property that version was for
is a property `docs/design/git-hosting.md` states more carefully.

The lesson is worth more than the code was. Two milestones built from one base will both build
whatever sits between them, and the one that is *only* enough to unblock the other is the one to
throw away — not the one that was designed.

## Updating a worker

The image is an appliance and a **managed** worker is replaced rather than updated — that is the
rule, and it stays the rule for most of the base: NixOS, the Nix settings, the unit that fetches the
identity. Those change rarely and no-drift is worth having. **A permanent machine is the one
exception, and updates itself, whole-system, with a way back** (§ Updating a permanent machine,
below, ticket 54): it keeps its disk, so replacing it would throw away what it exists to keep.

**Claude Code is the exception, and it is not in the image at all.** The rule failed for it in
one direction: Claude Code ships often enough that a fleet on a month-old snapshot is a fleet
that cannot reach the current models, and the only lever was rebuilding the image. So the machine
installs its own, at first boot, with Claude's own installer, into `/var/lib/forge/.local/bin` —
writable, and the same move `release` above is. It could not have been the nixpkgs package
updated in place: that one is wrapped with `DISABLE_AUTOUPDATER=1` *set* rather than set-default,
so no environment turns it back on, around a binary read-only in `/nix/store`, so there is no
file to replace. `environment.ldso` is what makes a binary nobody patched runnable on NixOS.

`claude-code-update.service` is the unit. `forge-worker.service` is `After=` it and `Wants=` it,
so the attempt has finished — succeeded, failed or skipped — before the worker can report `ready`
and so before it can be given a job, exactly as `nix-store-register.service` already withholds it
until the store is usable.

**`Wants=` and not `Requires=`, and that distinction is the whole of "it cannot stop the worker
starting".** The first version of this wrote `Requires=`, and `Requires=` on a unit that ends
`failed` aborts the start job of everything requiring it: `Restart = on-failure` never applies and
nothing retries before a reboot. A script that catches every failure is not enough to make that
safe, because `TimeoutStartSec` firing fails the unit whatever the script would have done —
systemd kills the cgroup, so no status file is written either. Ordering is all that withholding
`ready` needs, and `After=` gives it without the coupling. **A worker with no Claude Code that
runs is strictly better than one that does not boot**, and which one it is, is on the workers page.

The bounds are nested and each one is real. `timeout -k`, not plain `timeout`: a plain one sends
SIGTERM and then waits for ever, so an installer that ignores TERM is unbounded —
`timeout 2 bash -c 'trap "" TERM; sleep 8'` returns after eight seconds. Two version probes and
one fetch, each `-k`-bounded, and the unit's `TimeoutStartSec` is *computed* from them in
`nix/worker-image.nix` rather than written down beside them: the first version hard-coded 150
against a script whose worst case was 160, so the unit's bound was the one that fired, which is
exactly backwards.

The sum is 205 seconds, which is **longer** than the 180 `nix/worker-image-boots.nix` waits for a
login prompt, and that is not a conflict: the check greps the console and returns the moment the
prompt appears, and no getty is ordered behind this unit — its only `Before=` is
`forge-worker.service`. The attempt delays `ready`, not the console. The 120 seconds the fetch gets
is the figure worth protecting, since a bound too short on a slow link is a worker with no Claude
Code at all. Should anything ever order a getty behind this unit, the arithmetic has to come back
under that 180.

What it leaves behind is `claude-code-update.json` under the root: an outcome, the version it
ended up with, and the error when there is one. **The outcome reads the command's exit status, not
just the version either side of it.** Comparing versions alone made a reboot with no route out
say `skipped` — "already current" — which is precisely the fleet-stuck-on-an-old-Claude-Code this
whole section exists to surface. `skipped` now means the command succeeded and had nothing to do:
common on a reboot, impossible on a first boot, where there is no version to start from. The file
is removed before the attempt, so a boot that writes nothing reports nothing rather than reporting
the last boot's answer.

`ForgeWorker.ClaudeUpdate.status/1` reads it and the worker merges it into the `harness` map at
`ready`, which the platform keeps verbatim, so the outcome is on the workers page beside the
version rather than only in the machine's journal. A missing or malformed file is no report and no
key — an image older than the unit says nothing, and nothing is drawn. Every string out of that
map goes through `ForgeWeb.WorkersLive.harness_text/1` before it is drawn: the map is whatever
some release pushed, it is kept in a jsonb column, and a map where a string belongs took the
workers page down for every operator who could see the row, permanently, because the value
persists and each later mount raised on it again.

**What the probe cannot see.** `installed()` asks `--version` and nothing more, so a build whose
loader is satisfied there and fails on a library it only dlopens at real use is recorded as
installed. That is the boundary of what a boot-time probe can establish; a run that then fails is
a job's failure, reported as one.

**And what the outcome assumes.** It now reads `claude update`'s exit status, and nothing here
knows that command's conventions — no Claude Code has been installed on a real worker yet. Two
ways it could be wrong, both observable only on a machine: a non-zero exit when already current
would make every reboot report `failed`, and a zero exit after failing to reach the network would
bring back the `skipped`-means-stuck misreport by another route. The version comparison is still
there beside the status, so the first would be a false alarm on a row rather than a worker that
does not run; the second is the one worth checking first on a real machine.

**What this trades away, said plainly.** The install is `curl … | bash` run as root on first boot.
It is pinned to no version — pinning one would defeat the point of the ticket — and the installer
itself is verified by nothing, though it does verify the binary it fetches against its own
manifest's sha256. `--proto '=https' --proto-redir '=https'` keeps a redirect from walking the
fetch off TLS, and curl has its own `--max-time` inside the unit's bound. The alternative on offer
was the nixpkgs package, which is the thing that cannot be updated at all; this is the cost of the
answer *stop using the nixpkgs package*, not an oversight.

**`DISABLE_AUTOUPDATER=1` is set by the harness driver**, in
`ForgeWorker.Harness.ClaudeCode.command/3`, so every harness process gets it — a workflow job and
a conversation alike, since both reach a process through that one function. The nixpkgs wrapper
forced it on and dropping the wrapper quietly removed it, which left each agent job with a live
auto-updater and a `HOME` of its own.

**Setting it on `forge-worker.service` does not reach a job, and this note said twice that it
did.** `ForgeWorker.Job.Exec` composes a job's environment from an allowlist and `env -i`, so
nothing of the worker's own environment arrives unless the allowlist names it; the variable on the
unit reaches the worker's own invocations — the `--version` probe — and stops there. It is kept
for those and the driver covers jobs. `ForgeCore.Secret` reserves the name, because a project
secret is loaded after the driver's environment and would otherwise win.

What is at risk is not the install: it is root-owned under a directory no job's user may list, so
no job can move it. What a job's own auto-updater can do is fetch a build into its own `HOME` and
run *that*, so the job runs a Claude Code other than the one the worker probed and the operator
sees on the row.

**Once per boot, and systemd's unit lifecycle is what enforces it** rather than anything the row
remembers: the unit is a oneshot with `RemainAfterExit`, so a restart of `forge-worker.service`
pulls in a unit that is already active and does nothing. A reconnect never repeats it. That is
also the answer for a permanent machine an operator wants a later Claude Code on: reboot it, or
replace it. There is no mid-life re-update, idle or busy — a permanent machine's update reboots it,
which is how it gets one (§ Updating a permanent machine).

**It is the wrong mechanism for the release, and the numbers say so.** The image is 1.8 GiB; the
worker release's own store path, which is all that changes on a code edit, is 24 MiB. On a
provider it is worse than a ratio: Hetzner Cloud has no image upload, so a new image means
booting a rescue server, writing the disk, snapshotting it and throwing the server away — minutes
of pipeline to deliver a few megabytes of BEAM code, for the component that changes most often
while the tier is being built.

**Who builds the snapshot is the platform, per account.** A release used to build the Hetzner
snapshot itself, with the operator's token and an ssh key into a rescue server, which works for one
account and for nobody else's. A release now **publishes** the image once (`worker-image-release`:
the raw disk, gzipped, and `release.env` with its checksum, which the platform is built knowing),
and the platform puts it into each account that needs it, by a builder server driven by the
provider's API alone, with no ssh from the platform to anything (`provisioning.md` § Putting the
release's image into an account). `bin/hetzner-image` remains the by-hand tool for an unreleased
build. A new snapshot changes only machines made after it; running managed machines are still replaced,
and a permanent one pulls the same published image itself (§ Updating a permanent machine).

So the release is separable from the image. `ExecStart` runs `/var/lib/forge/release`, a symlink
rather than a store path, and an *indirect* GC root points at it so a release put there by hand
is not collected by the `min-free` sweep. A machine with nothing overriding it points the symlink
at the release the image was built with, so the default is exactly what it was.

**`bin/worker-update` is the dev-phase tool and only that**, and since ticket 54 an automatic update
overwrites the build it put there unless the machine's switch is off. It builds the release, `nix copy`s
it over the ssh door, repoints the symlink and restarts the unit — seconds, and the machine keeps
its warm Nix store and its seeds, which a replaced machine does not. It needs the ssh door
(§ The provider driver), which is shut by default and forwards from loopback, so it works where
the operator can already reach the machine and nowhere else. **It does not work on a provider**,
by construction: a worker there has no inbound port, which is the property the whole channel
direction exists to give.

What that needed instead was the same operation pulled rather than pushed, and it was built as an
`update` message and a whole-system A/B update rather than the release-only symlink swap this
paragraph first sketched: a release-only swap misses image changes (ticket 49's Codex host, protocol 9's kernel
modules). The machine stops taking work while it swaps, which this section once gave to `drain` — a
message nothing ever sent, and dropped (§ Idle destroy) — so `update` means that itself, and the
platform stops assigning to a machine it has sent one to (§ Updating a permanent machine).

**A machine says which build it is running when it joins.** Once the release is separable from
the image, "what is this worker running" stops being answerable from the image, and the
application version does not answer it either — every release in the PoC was `0.1.0`. What
changes on a code edit is the store path, so the join line names it:

```
joined worker:8eaaacc1-… running 0.1.0 (8rh57whmgk6m); ready with 6176456704 bytes and 4 cores
```

which is the first twelve characters of what `nix build .#forge-worker` prints, so the operator
can compare the two without logging in.

**And it says so on the wire, which is where the platform can act on it.** The join carries
`protocol`, `release` and `build` (`docs/design/worker-channel.md` § Versions), the row keeps
them, and the platform refuses a protocol outside the range it accepts before the machine is
given any work. This was the second of two things this section said the release would need; it
is built:

- **The protocol is one number**, in `core/priv/worker_protocol`, read by `ForgeCore.WorkerProtocol`
  and by `flake.nix` and written down nowhere else. It moves only for a breaking change, and
  `worker-channel.md` § What needs a bump says what counts as one and how the minimum is raised.
- **A refused managed machine is destroyed on the spot**, and its template learns from the
  machine's first join what the image it was made from speaks. An image nothing has been heard
  from is probed by one machine at a time until that join, so a bad snapshot costs one machine
  rather than one per sweep or one per waiting job (`docs/design/provisioning.md` § A snapshot
  that speaks the wrong protocol). A refused permanent machine keeps its row, and the row says
  why.
- **Snapshots are labelled with what they carry.** `bin/hetzner-image` sets
  `forge-worker-build` and `forge-worker-protocol` on the snapshot from the flake outputs it
  builds, `Hetzner.images/1` reads them back, and a template stores both when it is saved. A
  snapshot made before the labels existed is *unlabelled*, which is unknown rather than
  compatible: the platform makes a machine from it, warns, and learns from the join.
- **The platform knows which build it ships with.** `flake.nix` builds the platform release
  knowing the first twelve characters of the `forge-worker` package's store hash — twelve and
  not thirty-two, because the full hash in the platform's closure is a runtime reference Nix
  would follow, and every platform install would drag the worker release in with it. The
  workers and templates pages set a machine's or a snapshot's build beside it: `current`, or
  `other build`. A hint, not a gate: nothing refuses a machine for its build, only for its
  protocol. A development node has no build to compare with and draws no hint.

What was left to need here, and ticket 54 filled for permanent machines:

- **Rollback.** A system that will not come up or will not be accepted is left by the machine
  itself, back onto the old one (§ Updating a permanent machine).
- **A pulled `update`.** It is protocol 13, the first breaking addition from the platform's side —
  a worker that ignored it would take work it had been told to stop taking.

**The live figures are memory-only.** A connected machine reports its CPU, memory and disk every
five seconds (`worker-channel.md` § Live figures) for the workers page to draw, and the platform
keeps the latest one as the channel's registry value and nothing else: no table, no history, and
a machine that is not connected shows no figures at all rather than old ones.

### Updating a permanent machine (ticket 54)

**None of this applies to a Windows machine** (ticket 101): the platform never sends it an update,
`Update now` is refused for it and it has no switch, because what is installed here is a NixOS system.
It is updated by hand from the Windows build that every release carries, and Machines says when it is
behind (`docs/design/worker-windows.md` § Installing).

**A permanent machine updates itself; a managed one is still replaced.** A machine an owner booted
(`template_id` null) keeps its disk for ever, and the disk is the point of it — the Nix store,
the seeds and the ticket volumes are what it accumulated. Replacing it throws that away, and until
this ticket the only way onto a new release was `bin/worker-update` over an ssh door a provider
machine does not have, or a reinstall by hand. Once the platform raised the protocol a job needs, or the
minimum it accepts, the machine waited or was refused until someone did that. Now it brings itself up to the platform's
worker, whole-system, with a way back. A managed machine is made from a template's snapshot, which
a release rebuilds, and is destroyed when idle; **nothing here applies to it**.

**What it updates to is the platform's own build**, `Forge.WorkerImage.release/0`, in either
direction. Not the newest published: a worker the platform does not know may speak a protocol it
refuses. So a platform rolled back takes its permanent machines down with it, and a node with no release (a development node)
never sends an update. **The build is the identity**: every release bumps `VERSION`, which is part
of the worker release, so two releases cannot share a build — which is also why the build names the
whole image and not just the release. A build `bin/worker-update` put there reads as different and is
overwritten while the switch is on (below); with it off it is left alone.

**The trust change, said plainly.** A permanent machine with the switch on **reboots itself into a
forge release that its node names**. This replaces "an unmanaged machine never reboots
itself" (§ A machine whose systemd stops answering) for that one case, and only that one: an
unhealthy permanent machine still never reboots itself, and the switch off means it never does.
Any approved user may boot a permanent machine against somebody else's node (`identity.md` § Minting
a permanent machine), so what the node sends cannot be trusted by the machine: a checksum the node
sends defends nothing against that node. **A machine therefore downloads only from the repository
its own image names** (`FORGE_UPDATE_REPOSITORY`, from `workerImageRepository` in `flake.nix`),
by digest and over https, whatever the platform sent, and installs only a system whose worker is the
build the platform named. The node can choose among what that repository holds — which includes an
older release, because a machine follows its platform down — and nothing else: it cannot send a
machine to a repository of its own.

**There is no signature, on purpose, for now.** The first design signed the image (`ssh-keygen -Y
sign`, a key in the image, a second layer on the artifact) so that even a node that could write to
the repository could not make a machine install something that was not a release. The owner of this
repository decided to leave that out until later (ticket 54's answer to *signing-key*, which
replaces criteria 30 and 31 of its refinement). **What that costs, plainly:** whoever can push to the worker image's package in the registry can
have a permanent machine install what they pushed, once a node names its digest. That is the login
that publishes a release, and a signature would have made a stolen one not enough. Adding a
signature later is a second layer on the artifact, a key in the image and a check in `fetch`;
nothing else here changes. The downloaded file's sha256 is checked against the digest and the raw
disk against its own size and sha256, which catches a damaged or truncated download and nothing
more. A raw size the node names is bounded (32 GiB, `FORGE_UPDATE_MAX_RAW`), because the
space check collects the Nix store by up to three times it.

**The steps**, each one a subcommand of `nix/system-update.sh`, a root-only script in the image, all
under `/var/lib/forge-update` (0700, root — where no job's user can read or write, as the Claude Code
install already is; nothing here is handed to a job):

1. **Space.** Three times the raw size (which must be between 1 byte and 32 GiB: a node that named
   terabytes would have the Nix store emptied, warm toolchains included) — the release does not carry the layer's size, and it is
   no larger than the raw disk it compresses, so that is the download, then the raw file, then the
   store paths at most — plus the existing 5 GiB `min-free`. Short: collect the Nix store once, `nix-store --gc
   --max-freed <shortfall>`, and check again. Still short: the attempt fails and says both figures.
   The ESP gets the same check for one system's kernel and initrd.
2. **Fetch.** `curl` of the layer by digest from `FORGE_UPDATE_REPOSITORY`, over
   https, **anonymously** — the package is public, so no credential is sent and the `update`
   message carries no secret. The download's sha256 is checked against the target's digest (the release carries no layer size to check), then the decompressed raw disk's size and sha256 against the
   target. **All of it on the very file that is then installed**, in that directory: nothing is
   downloaded twice and nothing is read from a path a job could replace. A mismatch is a failed attempt, and the
   download is deleted. No running job has been touched.
3. **Install beside the running system.** The raw disk is attached with `losetup -P`, and its root
   partition given a fresh filesystem id with `btrfstune -m`: every image is made from the same
   repart seed, so its btrfs id may be the running root's, and mounting a duplicate is refused or
   confused before Linux 6.7. It is mounted `nosuid,nodev,noexec`, its `/nix-path-registration`
   loaded into a store of its own with `nix-store --load-db --store local?root=<mnt>`, and the
   toplevel copied with `nix copy --no-check-sigs --from local?root=<mnt>`; the daemon checks every path's NAR
   hash against that registration, which came from the image the digest names. The image root names its toplevel in `/forge-system`, and
   **the script checks that the toplevel's worker is the target build** before anything else goes
   on: a node naming a genuine but different release is caught here. The room for them on the
   ESP is checked before anything is copied, from their sizes **inside the mounted image** — in a
   NixOS system `kernel` and `initrd` are absolute links into `/nix/store`, which the running
   machine's store would answer for, and does not hold yet. The kernel and initrd go to the
   ESP under `/forge/<id>/`, and a GC root `forge-system/next` holds the store paths. The image is
   then deleted, installed or not. The running system and its boot entry are not modified.
4. **The target is checked again.** After installing, the worker continues only on a target seen on
   a link that has joined since. If the build moved, the new system is discarded (ESP files, root)
   and the machine starts again towards the new build, without counting a failure; if the target is
   now nothing, it discards and stops, **and says it has nothing under way** — its last report was `installing`, which the platform counts as under way, so the row would otherwise read *updating* and offer no *Update now* until the worker restarted. If the link is down it waits for the next join reply. Once
   pausing has begun the attempt runs to its end.
5. **Pause** (below), then **arm and reboot on trial.**

**Boot entries: plain ones, for both loaders, from one script (`nix/boot-menu.sh`).** The unified
kernel image is gone. Each system has `/forge/<id>/{kernel,initrd}` on the ESP; systemd-boot reads
`loader/entries/forge-<id>.conf`, with `sort-key forge` and a `version` that is a **generation
number** — not the release version, which is what lets a machine follow its platform down — and
Limine reads `limine.conf`, listing the same files in the same order. One kernel per system serves
both firmwares. The image build runs the same script to make the first ESP tree, so the menu at
build time and at update time cannot differ. The ESP is 512 MiB, mounted at `/boot`
(`umask=0077`, `nofail`; **an update refuses when `/boot` is not a mount point**, since a boot entry written
to the directory on the root disk is one no firmware reads) — **room for two systems, which the old 128 MiB was not** — and the image
writes `/etc/forge/layout` = `2`. **A machine without that file is on the old layout and refuses to update, and says why:** its boot partition holds one system; it needs a
reinstall from the current image, once; a machine moving itself to the new layout is not built.

**Trying once and falling back.** Arming writes the new entry as `forge-<id>+1.conf`, the highest generation,
and puts it first in `limine.conf`. Under UEFI, boot counting does the rest: a new kernel that never
comes up leaves the entry marked bad at the next boot, and the old one is chosen. **That is the
UEFI guarantee, and it covers a kernel that never boots.** **Nothing but `keep` may bless a trial:**
NixOS enables `systemd-bless-boot.service`, which renames the entry being counted (`+0-1` by then) to its plain name
about six seconds after any boot that reaches `boot-complete.target`, long before a worker has joined, and
a trial that then panicked was booted again for ever (found trying the first build on a KVM machine). The
image masks the unit and the generator that starts it (`nix/worker-image.nix`), so a trial that boots is
left as systemd-boot renamed it, `forge-<id>+0-1.conf`, no tries left, until `keep` draws the menus
again. `boot-menu.sh` deletes every `forge-*.conf` before it draws, so `keep`, `remove` and `prune`
take that name as readily as `+1`. A trial that boots and then panics or resets therefore comes back on the
old system under UEFI; the 15-minute service ends one that stays up. Under BIOS Limine has no try-once, so a
new kernel that never boots needs its owner (out of scope). Both firmwares are covered
for the case that matters more often, **a system that boots and whose worker does not connect or is
refused**: `forge-update-fallback.timer` (`OnBootSec=15min`, only while `/var/lib/forge-update/trial`
exists) runs `system-update.sh fallback`, which removes the new entry from both menus, writes why
into `result` and removes the trial, and reboots — only if the running system is the one on trial
(on the old system, where boot counting already went back, it only records). `panic=30` joins the kernel parameters of every
machine so that a panic reboots instead of hanging; nothing in the modules this image imports
sets one (only the `headless` profile does, as `panic=1`, and it is not imported).

**Healthy means accepted, within 15 minutes, counted from the new system's boot.** The worst case
before the worker dials is about 35 s to boot (`docs/measurements.md` § M4 worker cold start), plus the Claude Code
and Codex install units, which run in parallel and take at most 230 s (`codexUnitTimeout`), plus
about a minute for the platform to drop the old socket (`already_connected` until then): under six minutes, so 15 leaves
a margin. **It is kept only when the machine reconnects carrying the build it was updating to**
and the platform accepts it; a machine back on its old system is a failure, not a success. Keeping
runs under one `flock` and does three things: draws the entry again without its counter, rewrites
`limine.conf`, and moves the GC roots. `ExecStartPre` repoints `/var/lib/forge/release` whenever
`/var/lib/forge/release.system` does not name the running system, then writes that file: a build
`bin/worker-update` put there survives a reboot of the same system, a new system replaces it. Without
this the new system would run the old worker.

**Pause: stop taking work, hibernate what runs, end chats after their turn.** The worker sends
`update` with step `pausing` and the ids it will hibernate. The platform stamps `workers.updating_at`,
which `assignable/3` and the channel's assignment pass over as for `unhealthy_at`, and re-queues
every job running there that is not in the list (commands, and any assignment in flight). The worker
refuses an `assign` while pausing (`job.refused`). Workflow jobs get `Runner.cancel` with their
`hibernated` reason rewritten to `update`: committed and pushed where their state declares a
changeset, session uploaded, back in the queue. A **command is given up, unreported**, and runs
again from the start, since it has no session. **A job parked waiting for its commands does not hold the update back**: it is not
running, its claim on the machine ends, and it is placed elsewhere. Each conversation gets `close`
with reason `update`, which ends it after the turn it is on, as dormant — released like an idle
one, so the person's next message carries it on (`conversations.md` § Lifetime), and its page says
the update released it until then; one with no turn running ends at once. The machine reboots when its jobs map is empty and no
terminal message is unacked, or after 30 minutes (`update_pause_ms`) whichever is first; a chat
still running then goes dormant at the rejoin, as a lost machine's does. **Reasons are what people
see, and nobody is told the machine** — its owner's.

**Retries.** A failed attempt is tried again twice more for the same platform build, 15 minutes and then an hour after
the failure before it; after the third failure the machine stops trying that build until the
platform's build changes or its owner asks. An attempt pauses work only once its system is
installed, so a failed download or checksum costs no job anything. The retry rules are a
pure module, `ForgeWorker.Update.State`, persisted to `state.json` in the update directory; an
attempt that was mid-pause when the worker restarted is counted as a failure. Retries are automatic
only while the switch is on: a failure of an *Update now* with the switch off waits for the owner. **The owner who pressed it is named only for the attempt it started**: a retry, a switch turned on or a new build after it is logged as automatic.

**The switch, and who acts.** `workers.auto_update`, on by default, including for machines that
exist when this lands (the migration's default). Off: the machine never updates by itself, the
page says one is waiting, and the owner can press *Update now*. Only the owner flips it or presses
it, and each reads the row scoped to the viewer first (`Workers.owned/2`), as *Retire* does; each
writes a line to the machine's log naming the owner. *Update now* works only on a **connected**
machine, and no request is kept for one that is away or refused: with the switch on it updates when it next connects,
refused or not, because the join reply carries the target in both cases, and with it off the
owner turns the switch on.

**A fallback from a system that is also the fallback root.** A machine that follows its platform down
can be asked for the release it already keeps as its fallback: the same id, staged over its own files.
If that trial is then given up, taking the new entry off the boot partition would remove the files the
`fallback` root names. `discard` and `fallback` remove a system through one step that **drops
`gcroots/forge-system/fallback` with the files when it names the id being removed**, so the root and the
boot partition cannot disagree: the machine has no fallback until the next `keep` makes one.

**The loop device does not take the machine's partition labels.** Every image is made from the same
repart seed, so the one an install attaches has an `ESP`, a `root` and a `bios-boot` of its own, and while
it was attached `/dev/disk/by-partlabel/*` pointed at `loop0p*` (seen on a KVM machine). udev gives a link to
the device with the highest `link_priority`, so the image has a rule giving `loop*` the lowest
(`-100`): the real disk keeps every label it had, `fileSystems."/boot"` included. It was chosen over
mounting `/boot` by uuid because nothing else resolving a label by name (a later `systemctl daemon-reload`
re-reading `boot.mount`, an operator's `mount /dev/disk/by-partlabel/ESP`) can then take the wrong disk
either. `nix/worker-update-boots.nix` reads the links with an image attached.

**The worker's update process does not need the link to exist.** It is started before the link and
settles what the last boot left (a trial, a fallback's result) as soon as it starts; on a machine with no
platform configured there is never a link. Its messages to the link are dropped when nothing holds the
name, and the snapshot it has published to a `:persistent_term` is what the join then carries. Sending
to the name regardless crashed it four times over until the application went down, sixteen crashes per
trial boot on a machine with no platform.

**What an update cleans up.** The running system and the fallback are both GC roots,
`/nix/var/nix/gcroots/forge-system/{current,fallback,next}`; keeping makes the new system `current`,
the old `fallback`, and removes the root of the system before them, whose ESP files an install
removes first, so the ESP holds at most three systems — the running one, the fallback and the new one while an update is in flight — and two once it is kept. The existing `min-free` rule then
collects what is unrooted. NixOS's own `current-system` root (`activation-script.nix`) follows `/run/current-system`
and so names the running system only; it is not relied on, which is why the update keeps `current`
as well. `forge-worker-release` (the indirect root of the worker release) stays as it is. The downloaded image is deleted once installed or
once the attempt fails. Scheduled collection is not here: only the update's own.

**Harnesses refresh because the machine reboots**, and at no other time: `claude-code-update.service` and
`codex-update.service` run once per boot, so an update's reboot runs them again. Nothing was added for
that; it is a consequence, and "there is no mid-life re-update" above stays true for them.

**The disk report.** Every worker, managed or permanent, reports its disk use per kind — the Nix
store, ticket volumes, seeds, job directories, and the rest — and for each cleanup rule when it last ran and what it freed
(`ForgeWorker.Disk`). Sizes are `du -s -x -P -B1`: one filesystem and no link followed, because a job owns its own
directory and could plant a link to somewhere large or private. **The ticket volumes and the seeds are sized one entry at a time**, because on the image each is a btrfs subvolume, a device of its own to `du`, and `du -x` of the directory would stop at every one and read about nothing. It is measured one minute after the first join, then
every 30 minutes, and one minute after a cleanup that freed something, never with the five-second `stats`, since sizing the store walks a large tree. The cleanups are the job-directory
and volume sweeps, seed replacement and the update's own store collection; **a sweep that ran and removed nothing is still recorded as run, freeing 0**, but asks for no measurement, since it runs at the end of every job; records live in
`/run/forge-worker/cleanups.json`, which survives a worker restart and goes at a reboot, which is what *not run since boot* means. **Nix's own `min-free` collection happens inside the daemon and
the worker cannot see it**, so the store line reports only collections the worker ran. The platform keeps the last
report on the row with its age; totals per kind only, so that an owner who has left a project
learns nothing of it.

**The end-to-end check, `checks.x86_64-linux.worker-update-boots`.** Boots image A under SeaBIOS and
under OVMF, puts the raw disk of B (the same source under another version, so another worker build) where
the worker's download leaves it, and runs `install` and `arm` by hand, with no platform. Then: B is
running after the reboot and `keep` leaves entries with no counter and survives a reboot (both firmwares);
a trial given up through `forge-update-fallback.service` is back on A with the entry and files gone and
its worker having read and cleared the result (both); under UEFI a trial that boots and then panics comes back on A and its worker clears the trial,
which is what a blessed trial fails; and `systemd-bless-boot.service` is masked and no by-partlabel link
follows a loop device. `nix build .#checks.x86_64-linux.worker-update-boots -L` on a KVM machine.

**Not verified here.** There is no `/dev/kvm` on the machine this was written on, and **the check above has not run on one**:
it was written against what a person saw by hand on a KVM machine, which is also how the bless
and by-partlabel faults were found, so each of its assertions answers something observed, and none has
yet been seen passing. What a person did see, by hand, on `7b53c1c` under both firmwares: install on a real
kernel, `arm` and a reboot into B, `keep`, a worker not accepted ended by the fallback service, updating down,
and a real GHCR download. What has not run at all is this note's fixes to it (bless-boot masked, the
loop device's priority, the fallback root dropped with its files, the worker no longer crashing without a
link) on a machine. The scripts run in the suite against stand-ins for `losetup`, `mount`, `btrfstune`, `nix`,
`nix-store`, `curl` and `systemctl`, with real `gzip` and `sha256sum`. **A broken boot path breaks every new
Hetzner machine once a release ships it**, and this is the first thing a first release must confirm.

## What a machine that never dies accumulates

Five things grow without bound, because until a worker could be permanent the machine's own
destruction collected them. Each has a rule, and the rules are retention rather than lifecycle on
purpose: a worker cannot always tell whether a job will be resumed, and a sweep that only has to
know an age is a sweep that cannot get that wrong.

- **Job directories.** `<root>/jobs/<job_id>` holds the prompt and the agent's private
  `HOME` — which is where Claude Code keeps the session a resume needs, so it cannot simply go
  when the job ends. Beside it, `<root>/jobs/<job_id>.worker` holds what the worker writes and
  reads back: the transcripts, the harness's stderr, a command's log, the groups of files staged
  for upload, the session staged for upload or restore. Not inside
  the job directory, whose every name the job's Unix user owns and could replace with a link to a
  file only the worker may read, which the worker would then upload; mode 0700, so no other job
  reads it either. Both are swept together. Directories untouched for `job_retention_ms` are removed
  when a job finishes, which is a moment the worker is already doing filesystem work. A crash
  leaves nothing behind that the next job's sweep will not collect.
- **Ticket volumes.** `<root>/volumes/ticket/<n>`, one per ticket this machine has run a job for
  (§ The ticket volume). Swept at the same moment as the job directories, at
  `ticket_volume_retention_ms` — two days by default, shorter than a job directory's week because
  a volume is a warm build directory rather than a few files. The exclusive bytes are what that
  ticket's builds wrote, which is the figure M2 measured and the one that matters on a real host.
  Nothing tells this machine that a ticket merged, so there is no lifecycle here to use instead.
- **Command copies.** `<root>/volumes/command/<ticket id>`, with its marker beside it, one per
  ticket this machine has run a *keeping* command for (§ The command copy). Swept with the ticket
  volumes, at two days, counted from the ticket's last command on
  the machine. The disk report's `volumes` line counts them with the ticket volumes, and the copies a
  hold moved aside, `<root>/volumes/held/<ticket id>.<job>` (§ Looking into a copy), which
  `ForgeWorker.Explore.Holds` deletes once their hold has lapsed. **A command job
  now runs these end-of-job sweeps too**: a machine that takes only commands never ran a sweep
  before, and its copies would have grown for ever.
- **Seeds.** A worker keeps one seed per project and fetches a new one when the project's
  `seed_id` moves; the old one used to stay for ever at a few hundred megabytes a time. Fetching
  a seed now removes the others under `seed/<project>/`. A running job holding a snapshot of the
  old one is unaffected — a btrfs snapshot is not a child of its source, and the extents live as
  long as anything references them.
- **The Nix store.** Every project's `nix develop` closure stays for ever. The image sets
  `min-free`/`max-free`, so the daemon collects during a build when the disk gets tight, rather
  than on a timer that fires when nothing is wrong. The cost is that a seldom-used project's
  closure may have to be fetched again; the alternative is a full disk, which costs every
  project at once.

**A mount left by a killed worker is not retention, and is not left to age.** The archive of a job
that was running when its worker died is still mounted when the worker starts again, and a sweep
that removed the directory would walk it. So the worker's start unmounts every 9p mount under the
jobs root, read from `/proc/self/mountinfo` (`ForgeWorker.Archive.sweep/2`). `Dir.sweep/2` runs
whenever *any* job ends, so it does not do that — another job's archive is live — and releases only
the directory it is about to remove, once that directory is stale (`ForgeWorker.Archive.release/1`).

**None of this is per-job hygiene, and it should not become it.** A job's *worktree* is deleted
the moment the job ends, because that is a snapshot whose whole cost is what the job wrote into
it. These are shared or resumable, and deleting them eagerly would either break a resume
or throw away the warm start the seed exists to provide.

## Hibernation and resume

A job that is interrupted — cancelled, out of budget, a worker being destroyed — commits before
it stops, when its state declares `changeset`. `docs/decisions.md`: jobs are disposable, anything
that must survive is committed to the branch or written to the store, history is squashed. For a
state that declares no `changeset` there is nothing that must survive: its tree is scratch, it is
never committed or pushed however the run ended, and it is discarded with the worktree
(`docs/design/git-hosting.md` § Non-fast-forward on a ticket branch).

The sequence, for a state that declares `changeset`: SIGTERM the harness, wait the grace period,
`git add -A` and commit in the worktree, push to the ticket branch with the job's token, upload
the transcript to the store, send `hibernated` with the commit sha. **For a state that declares
none the three git steps do not happen**: the transcript still goes to the store and `hibernated`
still carries a sha, but it is the branch head the run started from rather than one the run
made. The platform records the sha and puts a workflow job back to
`pending`, to resume from that commit wherever it is placed next; a conversation goes
`hibernated` — without its machine — until a person's message starts it again. A workflow job used to be set `hibernated`
too, and nothing ever moved one on: the scheduler places only `pending` jobs, so the ticket sat
with no job running and nothing in the queue to say so.

**Only one of those three interruptions reaches it for a workflow job, and rarely.** The worker
sends `hibernated` when a `cancel` stopped the runner (`ForgeWorker.Link` maps `killed: :operator`
to it). The platform sends `cancel` in three places: rejoin reconciliation, for a job the machine
still runs that the platform does not have running there, as `not_ours`; a retired row's channel,
for its running jobs, as `retired`; and cancelling a ticket, as `ticket_cancelled`
(`docs/design/worker-channel.md` § Messages). The first two stop the run without a report, since
the platform has already given it up, and the third's report finds the job finished as cancelled
and settles what it spent. So a workflow job reaches `hibernate` running only from an older worker:
its report of a `not_ours` run, arriving after the scheduler handed the job straight back to the
same machine, which dropped that assignment as *already running* (`docs/design/worker-channel.md`
§ Delivery says what that costs). Out of budget ends in a `result` like any other ending, and a
worker that is lost or swept re-queues its running jobs to `pending`
(`Workers.sweep_unreachable/0`) rather than hibernating them. A conversation is the exception the
other way: every chat ends by sending `hibernated`, and one whose run is lost is set `hibernated` —
without its machine — by the platform (`docs/design/conversations.md` § Lifetime).

Resume reconstructs from the branch and the manifest, never from the conversation. The spec is
immutable and already in the row; inputs are re-pinned at run time as they are today; the worktree
is a fresh snapshot with the branch checked out at the commit the hibernation left — reset to it
even though the run is a resume, because a snapshot has no unfinished work of its own to keep
(`docs/design/job-prompt.md` § The continuation prompt). Resuming the harness session — a workflow
job's `--resume`, a reopened chat's `--resume --fork-session` (`docs/design/conversations.md`
§ Lifetime) — is attempted whenever a session was recorded, on whichever machine the run lands:
the worker uploads the session's file after a run and puts it back before the resume
(`docs/design/claude-code-events.md` § Resume). When the harness cannot use it, a job is
re-queued without the session and runs from the full prompt and the artifacts, which is the
contract, and a conversation forgets it, so that its next reopen starts cold.

## Idle destroy

A worker with no running jobs goes `idle` and starts a timer: when its last job ends, or when it
reports `ready` with nothing running — a machine that came up and was never given anything is
idle from that moment, and a reconnect does not restart a clock already running. Once the period
is up and nothing has a claim on it — and, on a provider that bills by the hour, once the hour the
machine has paid for is nearly over (§ The hour already paid for) — the platform destroys the
machine through the driver and marks the row `destroyed`, only once the driver says it went
(`Workers.destroy/2`). The next ticket creates a new one.
`Workers.sweep_idle/0` does it, only to a `managed` worker, at the end of every scheduling pass:
after the pass, because before it the sweep destroyed the machine the pass was about to use, and
whatever is still pending, because gating it on nothing pending let one job nobody could place —
a conversation in a project with no template — keep every idle machine on the node alive.

**No `drain` precedes it, and there is no `drain` any more.** This section said one would: a
worker that is `idle` has no job to wait for, so the sweep destroys it directly. Nothing ever
sent the message, and it was removed from both ends rather than kept for a use that might come
(`docs/design/worker-channel.md` § Messages).

The period is the machine's template's `idle_ms`, and the node's `idle_period_ms` for a template
that sets none or a machine with no template (`docs/design/provisioning.md` § Lifecycle is per
template). The node's default is now M4's rather than a guess: **five minutes**.
M4 measured a machine going from nothing to able to build in about 35 seconds
(`docs/measurements.md` § M4), which is what being wrong costs — less than the operator's own
round trip to approve the artifact that produces the next ticket. Five minutes covers an
approval gap without holding a machine through a lunch break — on a provider that bills nothing.
On one that bills by the hour the period is only the least a machine is kept, and it can be held
most of an hour past it (§ The hour already paid for).

The number is local, and the two phases that dominate it are the two the closing step makes
worse: the seed arrived over loopback and the Nix store came from the binary cache over the
host's own connection. On a provider both are network-bound, the cold start gets longer, and
the argument for a longer idle period goes with it. Re-measuring there is the closing step's.

### The hour already paid for

**The period is the least time an idle machine is kept, not the moment it goes.** On Hetzner the
difference is money, because of how Hetzner bills a server:

- **Every started hour is billed whole.** *"If you create a server just for a few minutes, we will
  still bill you for one whole hour"* ([Hetzner Cloud billing FAQ][hz-faq]); *"we round up
  partial hours"* ([Billing system at Hetzner][hz-billing]).
- **It bills while the server exists**, running or not: *"you pay for a server that has completed
  the creation process for as long as it exists, regardless of whether it is turned on or not"*
  ([FAQ][hz-faq]). Deleting it is the only thing that stops it — which is why a power-off is no
  cheaper than a destroy and this section has no suspend.
- **A month is capped** at the server type's monthly price, and the hourly rate times the hours
  is charged when it is less. The cap is reached only by a machine alive for most of a month.
- **The primary IPv4 is billed separately**, whether or not a server holds it (*ibid.*).

So a machine destroyed five minutes after it went idle, ten minutes into an hour, has paid for
fifty minutes it threw away, and a ticket arriving in those fifty minutes makes another machine,
pays that one's first hour too, and waits out a cold start besides. Holding the idle machine to
the end of its hour costs nothing: the hour is already charged.

**So on such a provider the machine is decided on at the leeway point of each billed hour** —
`billing_leeway_ms` (five minutes) before the hour ends, counting hours from when the machine was
made. At that point it goes only if nothing still has a claim on it:

- **no job running on it**, which includes a conversation until its own idle timeout
  (`docs/design/conversations.md` § Lifetime): a chat whose last message came at 0:55 holds its
  machine until 1:25, so at the 0:55 leeway point the machine is in use and takes the next hour;
- **no job parked on it whose commands have not timed out**, and no job that last ran on it
  come back to the queue within an idle period (below);
- **and its idle period ran out before the leeway point**, not merely before the hour's end.

Anything that still has a claim at the leeway point keeps the machine for **the whole next
hour**, and the question is asked again at that hour's leeway point. So in the example the chat
goes quiet at 1:25, the machine is idle from then, its period is over by 1:30, and it is destroyed
at 1:55 — the hour the chat ran into is used to its end rather than thrown away. Which provider
bills that way is the driver's to say — `Provider.billed_increment_ms/1`, an hour for Hetzner and
nil for the local driver, whose machines go at the period, or when a claim on them ends
(`docs/design/provisioning.md` § Where a machine comes from). The workers page draws when an idle
machine will go, from the same function the sweep asks (`Workers.goes_at/2`), which asks the
sweep's own question of the row — idle, the platform's, nothing running on it whatever its status
says — so the page cannot show a moment for a machine the sweep would not take.

- **The hour is counted from the row, which is earlier than Hetzner's clock.** The row is
  inserted before `POST /servers` is sent, so its `inserted_at` precedes the moment Hetzner
  starts billing by at least the create call, and an error in the anchor is always towards going
  a little early — never into an hour nobody meant to buy.
- **The leeway is the platform's own lag**, not Hetzner's: a scheduling pass every two seconds,
  a pass that waits on provider calls of up to thirty seconds each — the sweep destroys one
  machine after another, and a `GET` retries — and a `DELETE` that
  Hetzner finishes asynchronously. Five minutes is what the Jenkins plugin's hour-wrap policy
  leaves (`SHUTDOWN_TIME_BUFFER`); the TestFlows runners leave ten. A machine free at the
  leeway point is destroyed on the next pass, and asked again on every pass until the hour's
  **last call**.
- **No destroy is sent in an hour's last call**, `billing_last_call_ms` (a minute) before it
  ends: a `DELETE` sent then could complete in the next hour, which would be billed with the
  machine already gone. A machine not destroyed by then — a refused destroy, a node that was down
  across the leeway — is kept to the next hour's leeway point, which costs the same hour and keeps
  its use. So does one whose hour ended meanwhile.
- **A configuration that cannot work is refused when the node starts**
  (`Workers.check_billing!/0`): a leeway no longer than the last call never opens, so a billed
  machine would never be destroyed, and one as long as a billed increment destroys at the hour's
  end or after it. Both are whole seconds or more, since the rows and the sweep count in seconds.
- **Parked jobs aside, what it costs over going at the period is at most one hour, and only for
  a machine that was just in use.** A period that runs out before the leeway point is stretched
  to it, which is free. One that runs out after it — a job ended in the hour's last minutes —
  buys the next hour, which is the hour the next job, arriving soon after the last, is likeliest
  to use.

**A parked job keeps its machine while its commands can still finish.** A job parked on the
commands it invoked holds no slice (`commands.md` § Always park), so its machine is idle — and
was destroyed on its period while the command it waited on was still running, which lost the
Claude Code session the job would have resumed on it (`docs/design/provisioning.md` § Affinity
on resume). A job parked on a machine — `status: :parked`, its `worker_id` that machine, which is
also the one it prefers when it resumes — now counts as a claim on it until the last of its open
commands would time out: `timeout_ms` from when the command's row last changed, which is its
start, or its return to the queue after a lost worker. That bound is what keeps a command stuck in
the queue from holding a machine for ever. It is not exact: the worker starts a command's clock
only once it has prepared it, so the claim can end a preparation's length early.

When the commands are done the job goes back to the queue and is parked no longer — and its
machine, idle since the park, was destroyed by the very pass that had not placed it yet, which a
job whose credential is limited can miss for hours. So **a job that last ran on a machine and is
back in the queue** — resumed, reopened, requeued — is a claim on it too, for one idle period
from its return. That covers the gap between the resume and the pass that places it, and no
more: a job waiting a week for a rate limit does not hold a machine for the week. Both claims hold
for the local driver too, where they simply defer the period's end (`Workers.claimed_until/1`).

**A machine kept past its period yields its slot.** It still counts against its template's
`max_workers`, which is the point when the next job can use it and is a queue that does not move
when it cannot — a template edited since the machine was made, or a command needing a protocol
the machine does not speak. Without more, that job would wait for a leeway point instead of the
end of the period. So when a template is full and a job needs a machine from it, an idle machine
of that template past its period that could not hold the job even empty is **named** to give its
slot up (`Workers.provide/4` answers `{:yield, worker}`), and the scheduler hands the names to the
sweep at the end of its pass, which destroys each one still idle and past its period
(`by: :yielded`). The job has the slot on the next pass. One still inside its period is not
named; the job waits the period out, exactly as it did before this. A parked job's claim does not
stop a yield either: the job resumes on any machine, and a queue that does not move is worse than
a session that has to be rebuilt.

It was first a destroy on the spot, and the review of it found three things wrong with that, each
of which is why the rule is shaped as it is:

- **A younger job in the same pass could have used the machine.** The older job that could not
  fit destroyed it, and the younger one that could then waited for a cold boot. Destroyed at the
  pass's end, a machine the pass gave work to is busy and is left alone.
- **A refused destroy was asked again by every job that wanted the slot** — up to ten requests a
  pass against one account, and, against an API that hangs, minutes of a scheduler doing nothing
  else. At the pass's end it is asked once a pass, as every other sweep asks. A machine the
  driver has refused before is named last, so one whose account will not let it go does not
  stand in front of one that would.
- **It was destroyed before the create's other checks ran**, so a template whose image the
  platform refuses, or whose credential it may not spend, lost the machine and made nothing. A
  machine is named only once the create would go ahead.

A template whose `max_workers` was lowered below the machines it has gives one up a pass until
there is room, which is a pass's latency per machine over, in a case that is rare.

**Where the hour starts is inferred, not documented, and has not been observed here.** Hetzner
does not say whether an hour runs from the server's creation or from the clock. Two independent
autoscalers built against it both count from the server's `created`: the Jenkins plugin's
[hour-wrap policy][jenkins-hw] (`Helper.canShutdownServer`, a server's age modulo sixty minutes)
and the [TestFlows GitHub runners][testflows] (`end_of_life`, fifty minutes into each hour of a
server's age). One third-party write-up says the clock ([CloudTally][cloudtally]: *"Create a
server at 14:55 and destroy it at 15:05, and you have used parts of two hours: you are billed for
two"*). The platform takes creation. If the clock is right, what this costs is at most one extra
hour per machine's life, and only for one made more than the leeway into a clock hour; what it
saves is unchanged. Observing it is one machine: make one at hh:50, destroy it at hh:40 of the
next hour, and read the hours on the project's usage page — one hour if Hetzner counts from
creation, two if it counts the clock.

**Deliberately not here.**

- **The monthly cap.** A machine past its month's cap costs nothing more that month, so keeping
  it would be free. Reaching the cap takes most of a month of uptime, which an idle-destroyed
  fleet does not do, and knowing it needs the monthly price and the month's hours so far —
  `shapes/1` carries only the hourly one.
- **The IPv4 address.** It is billed beside the server, and its price is a rounding error on the
  server's. A worker dials out and needs no inbound address, but GitHub has no IPv6, so an
  IPv6-only worker could not fetch a flake input from it. Whether the address Hetzner makes with a
  server is deleted with it is not documented — the API reference defaults `auto_delete` to false
  for one made on its own — and has not been checked here; `list/1` lists servers, so an address
  outliving its server would be found in the console and not on the workers page.
- **Deciding to buy the next hour.** At each hour's end the real question is whether a job will
  arrive in the next one; the period is the operator's answer to it, set per template, and
  nothing here predicts arrivals.

[hz-faq]: https://docs.hetzner.com/cloud/billing/faq/
[hz-billing]: https://docs.hetzner.com/general/billing-and-account-management/billing-at-hetzner/billing-system-hetzner/
[jenkins-hw]: https://github.com/jenkinsci/hetzner-cloud-plugin
[testflows]: https://github.com/testflows/TestFlows-GitHub-Hetzner-Runners
[cloudtally]: https://cloudtally.eu/blog/hetzner-cloud-billing-explained

## A machine whose systemd stops answering

**What happened, on 2026-09-29, on release 0.6.0.** Gathered read-only from the production
database; nothing below was observed on the machine itself, which is gone.

1. A chat was created with `2` typed in the new-chat form's Memory field, meaning 2 GiB. A bare
   number is bytes (`workflow-grammar-v1.md` § Resources), so the job was stored with
   `memory_max = 2`, and nothing refused it.
2. It was placed on a fresh Hetzner machine — worker `4eb64045…`, 4 GiB, 2 cores — which accepted
   it and started the harness through `Slice.Systemd` with `--property=MemoryMax=2`.
3. The harness never said it started: 30 minutes of `job.harness.starting`, every two minutes,
   each with an empty stderr.
4. A second chat, sized correctly at 2 GiB, was then placed on the same machine. Its `starting`
   events carried `Failed to start transient service unit: Connection timed out` — `systemd-run`
   could not get an answer from PID 1. From then on the machine could run nothing, while its
   worker kept heartbeating and the platform kept placing work on it.
5. That second job sat in `starting` too, although `systemd-run` had plainly failed.

**The mechanism is confirmed on the worker image** (2026-09-30, systemd 261.2, `nix build
.#checks.x86_64-linux.worker-health`; `docs/measurements.md` § The worker at its ceiling, on the
image). Since v255 PID 1 starts a unit's process through `sd-executor`, with `CLONE_VFORK |
CLONE_INTO_CGROUP`: the child is born inside the unit's cgroup and PID 1 is suspended until the
child execs. With the worker's own flags and `MemoryMax=2` — which the cgroup holds as `0`, two
bytes rounding down to no pages — PID 1 sat in `D` state in `kernel_clone`, and the kernel
reported `Out of memory and no killable processes...` for the child over and over: it can
neither fault in what exec needs nor be killed, so PID 1 never resumes. Every bus call after that
times out, and new ssh logins hang, since they go through logind to PID 1. The kernel's
repetition also floods the journal: the wedged boot's journal kept its last 8 seconds, 711,949
lines, and rotated away everything before, the worker's own lines with it — the machine's log on
the platform (`worker-log.md`) is what survives. Ceilings of a sensible size behave as designed
(§ The job slice).

**Why the second job did not end is confirmed**, by reading the code: the relay in front of a
streaming harness waited on its stdin after `systemd-run` had exited, so nothing ever reported an
exit (`claude-code-events.md` § A harness that never starts). That is fixed, and a run that fails
to start now ends within seconds.

Three things answer it, and the first is the minimum (§ The job slice): a ceiling that small is no
longer made. The other two are for a machine that stops answering for any other reason.

### How a machine finds out

On the worker, and only under `Slice.Systemd` — `Slice.Direct` has no systemd to ask. Either of
two signals marks the machine unhealthy (`ForgeWorker.Health`):

- **A `systemd-run` that fails with a bus error.** When a run ends, the slice reads its output
  (`Slice.ended/2`): a line that starts `Failed to start transient service unit: ` or
  `Failed to connect to ` and ends in `Connection timed out`, `Transport endpoint is not
  connected` or `Connection reset by peer`. Those are what systemd prints —
  `bus_call_with_hint()` and `bus_log_connect_full()` in `run.c` and `bus-util.c`, with the errno
  as text — and they are one list, `Slice.Systemd`'s `@bus_errors`. **Observed on the image**: a
  `systemd-run` started while PID 1 was wedged gave up after 25 seconds (sd-bus's call timeout),
  exited 1, and printed exactly `Failed to start transient service unit: Connection timed out`,
  which `bus_error/1` found and `ended/2` believed.

  **The run that wedged PID 1 is not one of them.** Its start call is answered — queueing the
  start job needs no fork — and it is the next call that waits: after the same 25 seconds and with
  exit 1 it printed either `Failed to request invocation ID for unit: Connection timed out` alone,
  or `Running as unit: forge-job-….service` and then `Failed to query unit state: Connection timed
  out`, depending on how far PID 1 got (both seen). Neither is in the list, and the second follows
  a `Running as unit:`, so that run ends as the job's own failure and the probe below is what finds
  the machine. Whether the first should join the list is open (§ Open). The invocation-ID call is
  only made without `--quiet`, which is also why the 2026-09-29 chat that caused the wedge, under a
  worker that still passed `--quiet`, had an empty stderr.

  **It is believed only when the
  unit never existed**: stderr is shared with the job, and a job's flake can print anything from
  its `shellHook`. A job's own process runs only once its unit exists, and `systemd-run` says so
  first (`Running as unit:`, which is why it is no longer `--quiet`), so an output that never says
  the unit existed held nothing a job wrote — **until the job rewrites it**. With `--pipe` the
  job's stderr is the very file `systemd-run` writes to, and a process holding it can truncate it
  and put a bus error of its own where `Running as unit:` was; review found that, and reproduced
  it against `Slice.Systemd.ended/2`, which believed the forgery and would have stopped every job
  on the machine and rebooted it. So the output is not enough alone: a bus error is believed only
  when, besides, the unit left **no last reading** (`at-exit.reading`, § The job slice). That file
  is written by root, into the worker's own directory the job cannot reach, by a unit that
  existed and stopped; a job can neither write it nor remove it. A stale one is removed when the
  slice is prepared, so a reading from an earlier worker's run of the same job can neither hide a
  genuine bus error nor lend its exit to a run that never started.

  **What is left is not closed**, and a second review showed it is wider than it first looked:
  the job can stop its unit's stop command from writing at all. The stop command runs in the
  unit's own cgroup, and a job that fills that cgroup with pages that outlive its processes —
  files in `/dev/shm`, which is world-writable, and which `MemorySwapMax=0` keeps in memory — has
  the stop command killed for memory before it writes a byte. **Observed on the image, every
  time**: a job that truncated its stderr, wrote `Failed to connect to bus: Connection timed out`
  and filled `/dev/shm` until the writer was killed, then sixteen pages at a time after that, had its
  stop command killed as `(at-exit)` in `task_memcg=/system.slice/forge-job-….service` before it
  exec'd, left no reading, and was believed by `ended/2` — 10 times in 10 by hand and 5 in 5 in
  each run of the check; a single fill without the squeeze got through 3 times in 12. A job that
  does that takes its machine out of service — the thing this whole note exists to prevent.
  **Asking PID 1 once before believing would close it**, since a forged bus error comes from a
  machine whose PID 1 answers: straight after each forgery `probe/0` answered in 6 ms or less, and
  against a truly wedged PID 1 it fails in 10.0 seconds (`timeout`'s TERM; exit 124, no output).
  That is a change to the operator's rule that a bus error is enough on its own, so it is put to
  the operator rather than made here. Until then the probe alone would still find a real wedge,
  two minutes later. A job that fails
  this way is the machine's failure, not the job's: the worker does not report it (below), and the
  platform puts it back in the queue.
- **A probe that cannot get an answer from PID 1 twice in a row.** `timeout -k 5 10 systemctl show
  --property=Version --value`, once a minute (`:health_probe_ms`), in a task of its own, so a probe
  that hangs is killed by `timeout` and never holds up anything else the worker does. Twice
  because one missed answer on a loaded machine is not a wedge; two minutes is. **Observed on the
  image**: against a wedged PID 1 the probe failed in 10.0 seconds with exit 124 and no output (an
  unbounded `systemctl show` took 90 seconds to say `Transport endpoint is not connected`), and the
  worker's own health process marked the machine 94–97 seconds after the wedge in three runs of
  the check, and about two minutes after it on the local end-to-end run.

### What happens then

1. **The worker stops.** It writes `machine.unhealthy` with the reason (the machine's log,
   `worker-log.md`), stops every job it is running and reports none of them, and starts nothing
   it is given afterwards. The platform has put all of them back in the queue, and a result from
   this machine after that — its git token revoked, its slice broken — would be recorded as the
   job's answer (`worker-channel.md` § Delivery).
2. **It tells the platform**, over the channel: `unhealthy` with the reason, acked like a result
   (`worker-channel.md` § Messages), and its join says so until the worker restarts.
3. **The platform stops placing work on it at once** — `Workers.assignable/3` passes over a row with
   `unhealthy_at` set, and the channel puts back in the queue an assignment that reaches it after
   the mark — and treats its running jobs exactly as a lost machine's, through the same
   `requeue_running/2`: a chat loses its machine and a message carries it on, a workflow job and a command go
   back to `pending`, and each job's `job.interrupted` says `worker_unhealthy`.
4. **It answers whether the machine should reboot**: yes for a managed machine that has not been
   told to within the hour (`reboot_interval_ms`), and the time it said so is kept on the row as
   `rebooted_at`. Asked again about the same episode — a reply lost to a dropped socket — it says
   yes again, since `rebooted_at` is not older than `unhealthy_at`.
5. **Only a managed machine reboots**, and it takes two keys: the platform's yes, and the machine's
   own `FORGE_MANAGED=1`, which `Forge.Provider.MachineConfig` writes for every machine a driver
   makes and `mix forge.worker.new` does not. So neither a platform's mistake nor a copied
   environment file reboots somebody's own computer. The reboot is `systemctl --force --force
   reboot`, behind a function the tests replace: with `--force` twice, `verb_start_special()`
   skips logind's inhibitor check and goes straight to `halt_now()`, which is `sync()` and
   `reboot(2)` with no bus call. **Observed with PID 1 wedged**: run by hand, the command printed
   `Rebooting.`; run through `ForgeWorker.Health.reboot/0`, the kernel said `reboot: Restarting
   system` and the console showed a login prompt again 7–8 seconds later, in the same QEMU. `/proc/sysrq-trigger` was not needed. Both
   `--force`s matter: with one, the wedged machine had not rebooted three minutes later.

**An unmanaged machine never reboots itself when it is unhealthy** — with one exception, which
is not this case: a permanent machine whose owner left automatic updates on reboots itself to
install a forge release (§ Updating a permanent machine). It is somebody's own computer. It says it is
unhealthy, the platform places nothing on it, and the workers page says so, until it joins again
without saying it — its owner restarted the machine, or the worker. There is no button to clear it
on the page: the worker's own belief is what refuses work, and a platform-side clear would place
jobs on a machine that still drops them. **Observed** with a machine from `mix forge.worker.new`
wedged on purpose: the platform answered *not rebooted: it is not the platform's machine, and its
owner restarts it*, and three minutes later it was still up and still wedged.

**No reboot loops.** A managed machine that goes unhealthy again within an hour of being told to
reboot is not told again. It stays unhealthy, holding its template's slot, and the workers page
says it is waiting for a person — who can destroy it there, as any managed machine. **Observed**:
wedged again a minute after it had rejoined from its reboot, a local machine was answered *not
rebooted: it was told to at 2026-09-30 11:35:34 UTC, within the hour, so it waits for a person*,
and its line on `/workers`
read *unhealthy since 11:39 UTC: PID 1 did not answer twice in a row: … — rebooted within the
hour, so not again: destroy it, or wait for it to rejoin healthy*
(`docs/measurements.md` § The unhealthy machine, end to end).

### The same machine, the same row

**Observed for the local driver; not on Hetzner.** `forge-worker-config.service` is a oneshot wanted by
`multi-user.target`, so it runs on every boot, not only the first; the blackhole route it puts on
`169.254.169.254` is runtime state that a reboot clears, so its fetch from the metadata service
works again, and `/etc/forge-worker.env` is written again with the same worker id and token — the
token is long lived and the row keeps its hash (`nix/worker-image.nix`). The local driver's config
disk stays attached across a guest reboot. The rejoin authenticates the row it always had; rows
are made only by a create and by minting one (`Forge.Workers.mint/2`). On the image under QEMU the unit ran again
on the new boot and wrote `/etc/forge-worker.env` byte for byte as before, from the config disk;
end to end, the rebooted machine joined as the same worker row, and the platform cleared its mark
(`docs/measurements.md` § The unhealthy machine, end to end). **The metadata service's half — the
route cleared, the fetch working again — has not been observed on a Hetzner machine.**

**Its rejoin waits for the platform to let go of the old socket.** A machine that reboots sends no
close, so the platform keeps its channel until the socket's read timeout, about a minute after the
last frame; until then every join is refused as `already_connected` (`worker-channel.md` § Authentication),
and the machine retries. Observed: the rebooted machine's joins were refused ten times, and it
joined 68 seconds after it was told to reboot, eight seconds after the platform logged
`disconnected: shut down: :read_timeout`. The grace below covers it with room to spare; whether the platform should close
the channel itself when it answers yes is open (§ Open).

What the platform's timers do to a machine gone for a minute or two:

- **The unreachable sweep would take it after `worker_timeout_ms`**, three minutes from its last
  heartbeat, and a managed one it takes is destroyed. So a row told to reboot, and still marked
  unhealthy, is left alone for `reboot_grace_ms` (ten minutes) from `rebooted_at`. Past that it is
  a machine that did not come back, and is lost like any other. **Observed**: a machine told to
  reboot and then frozen so it could not come back kept its row four minutes past a 15-second
  timeout, and `sweep_unreachable/0` took it the moment the grace was shortened to a second
  (`docs/measurements.md` § The unhealthy machine, end to end).
- **The idle sweep does not take it**: its jobs were requeued and nothing released it, so it is
  still `busy`. A machine that was already `idle` when it went unhealthy keeps its clock and can go
  at the end of its period, as it would have anyway.
- **It is not counted twice.** `Provisioning.live_count/1` counts rows and there is one. It is not
  assignable while it is marked, so a job that needs a machine meanwhile may have one made from
  its template, if the template has room — which is capacity, not a second count.
- **When it joins again without saying it is unhealthy**, the mark is cleared, its `ready` makes it
  `idle` with a fresh clock (it was `busy`), and it takes work again.

## What the operator's machine settled

Most of this milestone was written in a container with no KVM, no systemd as PID 1, no btrfs and
no Nix, so five things were argv and assertion rather than evidence. All five have since run on a
machine that has them, and what that found is worth keeping, because in every case the tests
against the fakes passed and the real thing did not.

- **`Provider.LocalVm` never booted anything.** Its invocation passed both `-nographic` and
  `-daemonize`, which QEMU refuses to combine, so `create` could only ever have failed. The image
  also needs UEFI firmware and an overlay larger than itself, neither of which a command-shape
  test can notice.
- **`Slice.Systemd` dropped the whole environment.** systemd starts a transient unit with its own
  default environment, not `systemd-run`'s, so the process the runner had carefully composed an
  environment for got none of it — and could not change into a worktree owned by the user the
  slice had just given it to. § The job slice has both.
- **`Volume.Btrfs` works, and the seed it snapshots did not.** `tar` as root restores the owners
  the archive recorded, so every seeded worktree was a repository git refused as dubiously owned.
  It fell back to cloning, which is why this was a slow first run rather than a failed one.
- **The image builds and boots**, and M4 measured the cold start it makes: about 35 seconds
  from nothing to a machine that can build (`docs/measurements.md` § M4). The idle period is that
  measurement's now rather than a guess.
- **The claim the tier rests on is measured.** Four concurrent builds with one under a ceiling
  below its own peak: the constrained build was killed by its own cgroup, the other three
  finished (`docs/measurements.md` § The isolation cross). Milestone 3's demo then showed the
  same thing with real jobs — one ticket's agent asked for six gigabytes inside a 2210 MiB slice
  and was OOM-killed with `constraint=CONSTRAINT_MEMCG`, while the ticket beside it on the same
  machine converged.

Two things the demo showed that no test could: an assignment carries a `MemoryMax` that binds in
practice, and a worker really is destroyed after its idle period and recreated by the next
ticket.

The demo's `oom-kill` was the unit's default `OOMPolicy=stop` ending the whole job for one killed
process. The unit now continues (§ The job slice), so a harness killed for memory is recognised
from the unit's last reading rather than from that result, which it no longer produces.

## Open

- **`slice_bytes` was one number for every job, and is not any more.** A state or the workflow's
  `defaults` declares `resources`, and `docs/design/provisioning.md` built the platform half;
  `docs/design/commands.md` § Resources holds the grammar half, and commands are what made the
  single number cost something: a command declaring the same 2.2 GiB as a prose-refining agent is
  the gate doing nothing. What stays open is evidence: nothing has shown that a refine job and a
  build job need different ceilings, `slice_bytes` is still what a workflow job declaring nothing
  gets. `resources` on a command is built with commands.
- **The 2 GiB reserve is traced to nothing.** `ForgeWorker.Config`'s `@reserve` is what a worker
  holds back from `memory_budget` for the system and the Nix daemon, and unlike every other
  constant here it has no measurement behind it, no comment, and no note. It is a fixed tax per
  machine sitting on a slice boundary: on an 8 GiB machine roughly 700 MiB of it is the difference
  between two slices and three. What it is really covering is the Nix daemon — the image sets no
  `MemoryMax` on `nix-daemon.service`, so a build the daemon runs is charged outside every job's
  slice — and how big that is depends on how much of a project's closure substitutes rather than
  builds, which is also unmeasured. **Measure the idle footprint and the daemon's
  `memory.peak` before moving it**, because the failure is asymmetric: too small a *slice*
  OOM-kills a process in one job with `CONSTRAINT_MEMCG`, and too small a *reserve* lets the global OOM killer
  pick, which on this machine means the worker release.
- **`max_workers` was 1 for the PoC, and is 1 by default on a template.** Nothing in the
  scheduler assumes it; nothing has tested it above 1 either. `docs/design/provisioning.md` moved
  it onto a worker template, so every per-template ceiling there is a generalisation of a number
  that has only ever held one value.
- **Seed refresh has no schedule.** Someone runs the Mix task. How stale a seed may be before it
  costs more than it saves is a dogfooding question.
- **A partitioned worker is destroyed, not waited for.** Correct while jobs are re-runnable and
  machines are cattle; revisit if a job ever becomes expensive enough to want recovery.
- **Whether a bus error is believed only once PID 1 has also failed a probe.** The forgery in
  § How a machine finds out works on the image every time it is squeezed; after each one PID 1
  answered `probe/0` in 6 ms or less, and a truly wedged PID 1 fails it in 10.0 seconds. So one
  probe before believing would refuse every forgery seen and cost a genuine bus error ten
  seconds. It changes the rule that a bus error is enough on its own, which is the operator's.
- **Whether the run that wedges PID 1 is the machine's failure too.** It prints `Failed to request
  invocation ID for unit: Connection timed out`, or `Failed to query unit state: …` after a
  `Running as unit:`, and ends as the job's own failure while the probe finds the machine two
  minutes later. Adding the first to `@bus_calls` would requeue that job instead — and a job that
  wedges any machine it starts on would then be carried from machine to machine, one reboot each.
  Since the minimum, no ceiling of a job's can do it; nothing else that does is known.
- **Whether the platform closes a machine's channel when it tells it to reboot.** It does not, so
  the rebooted machine's joins are refused until the old socket's read timeout, about a minute
  (§ The same machine, the same row).
- **What a job leaves in `/dev/shm` outlives it.** Nothing at a job's end removes it, and its owner
  is a uid `useradd` may hand to the next job (`docs/measurements.md` § The worker at its ceiling,
  on the image). Found while reproducing the forgery; not otherwise looked at.
- **What the steps now show is not yet seen.** Ticket 84 times every step of a command and keeps the
  folder sizes of a kept copy, which is what would measure `chown -R` on a large copy and the copy's
  saving; no real command has run on a machine that has the new worker, so no figure is claimed.
  What a real Rust or Mix build's step times look like is the first thing a person will read.
- **The command copy is unmeasured and has only run against a fake.** Not verified here: the saving
  on a real command pool (none is claimed); a keep and a take on a real btrfs volume, where the
  tests use `ForgeWorker.Volume.Memory`, a strict in-memory volume that refuses what btrfs refuses (its contract ran against `Volume.Btrfs` on the command pool's machine: `docs/design/testing.md` § Built, The worker's seams); what `chown -R` costs on a large copy,
  which `Slice.own/2` pays on every command and the ticket volume already pays; the copy's
  disk growth on a long-lived machine under the two-day sweep; and a worker configured with a
  different retention from the platform's, which makes the preference or the page's block wrong
  until the ticket's next command and never makes a command wrong. The worker's test of two
  commands in a row does run a real Mix build, offline: a local git dependency, no Hex, no network
  (`LinkE2ETest`, "a real Mix build's dependency is not compiled again"). It showed that **an untracked
  `mix.lock` is cleaned away with the other debris** and the dependency is then fetched and compiled
  again, so a project that does not track its lock file gets no saving.
- **The model a job asks for is not part of what makes a worker assignable.** It cannot bite
  while `max_workers` is 1, which is the item above that gates it: this matters only once the
  fleet is large enough to be heterogeneous. Stated once, in
  `docs/design/worker-channel.md` § Open, beside the `ready` message that carries the data it
  would be matched against.

## Updating a worker, Codex (ticket 43)

The image gains `codex-update.service` beside `claude-code-update.service`: OpenAI's release
**package** (the binary, `codex-code-mode-host` that Codex runs every tool call through, and the
rest) unpacked under the worker's root where it can be replaced, with `bin/codex` a link swapped to
it whole, bounded by the same timeouts, ordered before the worker unit, writing `codex-update.json`
(`nix/codex-update.sh`; `codex.md` § On the image). One reader serves both status files, and the
probe reports `codex --version` **and whether the host is beside it**: the lone binary this
installed first answered `--version` and ran no command (ticket 49).
