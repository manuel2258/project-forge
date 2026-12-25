# Looking at the platform

`bin/look` opens a page of the platform in headless Chromium, as a fixture user, over made-up
data, runs a short list of steps and writes screenshots. It exists so that a change to what an
operator sees is **looked at**: the implementing agent photographs each changed screen, reads the
pictures against `ui.md` and the ticket's "What a person sees" criteria, fixes and goes again; a
reviewer that did not write the change then judges the pictures it is told were kept; the
presentation shows them to the person deciding on the merge (§ How `dev` and `bug` use it).

It is a test tool, not a feature of the platform: it runs in the `test` environment, from the
devshell, against a database of its own, and ships in no release.

## Using it

```
bin/look --setup NAME [--as USER] [--timeout SECONDS] < steps
```

`--as` is optional in the redesign's standard: without it the look is logged out, which is how the
sign-in screens are photographed (`ui.md` § Signing in).

The steps are read from standard input, **not kept**: the setups are code in the repository and
reusable, the list of what to click is a throwaway. One step a line, `#` comments, quoted arguments:

| Step | Does |
|---|---|
| `width phone` / `portrait` / `wide` / `desktop` | resize the window to 412×915, 1080×1500, 1600×1000 or 1280×800 (§ The redesign's widths) |
| `visit /path` / `visit :name` | go to a path on the app, or to a path the setup names |
| `click <css>` / `click text "T"` | click the first match; text names the deepest element holding it |
| `fill <css> "value"` | type into a field |
| `wait <css>` / `wait text "T"` | wait (up to `--timeout`, default 5 s) for it to appear |
| `text <css>` | print an element's text |
| `shot page <file>` | the whole page: the window is grown to the document's height, plus what the frame's own scroller holds below the fold and the browser's own bars above the viewport (capped at 12,000 px), and restored |
| `shot <css> <file>` | one element, by WebDriver's own element screenshot |
| `html <css> <file>` | one element's markup as the page has it now (`outerHTML`), for a simulation to start from (§ Simulating a change) |

It prints a line a step as it runs, and on a failure `FAILED step N: <the step as written>` and the
reason. **Exit 0** every step passed; **1** something the caller gave or changed is wrong; **2**
the machine could not run the tool. The line is who is at fault, because the prompts excuse an
implementer from pictures on a 2 and the review lens decides nothing on one:

- **Exit 1 is the caller's or the change's**: a failed step; a page that breaks while logging in (a
  script error shared by every page, a crash the platform reports — the login page is the first to
  load the app's script); an app that will not compile or assets that will not build (the build
  output is printed); a step list that does not parse, a `visit` that is not a path, a named path
  the setup lacks; an unknown setup or user; no steps on standard input. A crash inside
  `mix forge.look` itself (a migration, a setup's `build/0`) is Mix's own exit 1 and is in this
  class too.
- **Exit 2 is the machine's**: no Chromium or driver, no network namespace, a tailwind or esbuild
  path that is not executable, a build killed for memory (137), `mix deps.get` failing, a
  throwaway postgres that would not start, a browser that would not start, a login that failed
  without the page breaking.

A relative `shot` or `html` path is relative to where `bin/look` was run. No step writes anywhere but the
paths a `shot` or an `html` names; the run's own temporary directory (data directory and store) is removed when
it ends. The code is
`platform/test/support/look/`, compiled in `test` only and counted by the coverage floor.

### The redesign's widths

`ui.md` § Three layouts draws every page at three widths, and a look photographs each at the size
the handoff drew it: **`phone` 412×915**, **`portrait` 1080×1500** and **`wide` 1600×1000**.
`desktop` stays at 1280×800, because `.forge/agents/implement.md` names it; on the redesign it is a
portrait layout. The overflow check below is at `phone` width, whichever that is.

### What fails a step

The tool fails a run on its own for the things a machine can see, and for nothing else — the rest
is judged by eye:

- the platform's side, which the browser cannot report (`Forge.Look.Watch`): a response of 500 or
  more, an exception in a LiveView's `mount`, `handle_params` or `handle_event`, and any
  error-level log, which is what a crashed LiveView process makes. An exception whose status is
  under 500 is the platform answering, not crashing — a row a page cannot see raises
  `Ecto.NoResultsError` and renders the not-found page (`ui.md` § Not found) — so on a page's
  first, dead render it fails nothing, and that page can be photographed. Raised in a connected
  process instead — a live navigation to the missing row, an event — it is excused as an
  exception but still crashes that process, and the crash is logged at error level, which fails
  the step;
- a script error in the browser;
- a `wait` for something that never appears;
- a `visit` after which the LiveView never connected;
- at phone width, a page wider than the viewport (`scrollWidth` past `clientWidth`);
- a page that is not on the app's origin (below).

### Setups

A setup is a module with `build/0`, listed in `Forge.Look.Setups`, returning
`%{users: %{name => user}, paths: %{name => path}}` built from the suite's own fixtures into the
look's throwaway database. `setups_test.exs` builds every registered one, so a setup that rots
fails the gate and not the next ticket. One ships — `ticket`: a project, a member, a ticket with a
document, giving the queue, the project and the ticket pages. The redesign adds one setup per
area it rebuilds, each named in this list when it lands: `changes` — `look-changes#1` in review with a
changeset of three files, a `presentation.md` quoting `lib/game/settings.ex` and
`lib/game/audio.ex` and an image, a `commit-message`, an approved refinement, a plan and an
answered question, and `look-changes#2` implementing with no presentation, for a ticket's Changes
view; `usage` — two credentials averaging 91 %
and 63 %, spend over five hours and a week in two projects and one the member is not in, and a
colleague's credential in a pool, for `/usage` and the panel; `usage_credentials` — `member`'s six credentials and a colleague's in `game`'s pool (a Max
with three jobs, one of them in a project the member is not in, and a chat, a limited Custom, a Team
Standard held off by a rule, a Pro, one with no plan set and a Max with no windows and a long name with
markup), for `/usage`'s *Your credentials* cards, the panel's list and You's Plan rows (ticket 116);
`projects` — four projects of
`member`'s (one with three items waiting and three jobs running, one with one of each, one idle and
last merged three days ago, one that can run nothing) and `newcomer`, in none (`ui.md` § The
projects page); `repo` — `game`'s default branch with a history by three authors over weeks, an
Elixir module, a binary image and a 600 KB file, two open tickets' branches and one nobody's, for
the repository's history, branch sheet, tree, file screen and commit page (`ui.md` § The project's
repository); `forge_release` — projects whose repositories record a forge release behind, current,
not recorded, newer than the node and not a release (hostile, and over the bound), for the project
page's notice (`ui.md` § The project page); `image_builds` — one owner's three Hetzner-like
credentials on the fake driver, one with a running build and four ended every way, for the
Credentials view's builds (`ui.md` § Templates and credentials); `weighted_usage` — a ticket with a
job counted in weighted tokens and one converted from dollars, and a credential with a day's usage,
for the job, converted-job, ticket and account-settings pages; `codex` — Codex credentials, a
project on Codex and its jobs and chats (`codex.md`); `milestones` — a current milestone with
held, in-flight and merged tickets, a second open milestone and a closed one, tickets in none (one
held), a held ticket with a running job (Stop now) and one with a blocking question, a milestone of
two hundred tickets for the phone, and a long hostile name, for the Milestones view, the Tickets
list's *On hold* and the ticket page's band (`ui.md` § The backlog page); `takeover` — tickets worked on
outside forge: one open, one taken over by the member, one by a token, one stuck for a moved branch
(`outside-work.md`). `ticket_text` — tickets admitted
with real `ticket` versions: a long text (headings, a list, single newlines, a wide code line, table
and URL, markup, every remote kind of picture, and two real PNGs, one above and one below the cut), a
short one, one with only a title and a file, one rewritten after admission, and a release whose note is a
long Markdown text, for Steps' text and its cut (`ui.md` § Steps); `schedules` draws a body as Markdown; `credential_rules` — `work-max` following `max-account`,
`spare-pro` following `spare`, a ruleset followed by nothing, a 55-character and a 100-character name,
a chat/job split and a second user with nothing, for the You rows' Follows and *now* line and the
Credential rules page (`ui.md` § Credential rules).
`access` — `game#41`'s running job asking for more with a long hostile reason and two projects nobody in `game` is in,
`game#42`'s holding what an admin granted unasked, `game#43`'s holding nothing, and a conversation asking to read another project,
for the queue's item, the grant sheet, the job page's Access section and a chat's details and Talk (`ui.md` § Access).
**Never a project secret's value** in
a setup: nothing masks a picture (`secrets.md`, which this leaves as written).

## What it is built on

**Wallaby** drives Chromium through chromedriver (`only: :test, runtime: false`): one language and
no Node. It brings `web_driver_client`, `tesla`, `hackney` and `httpoison` with it, which is the
cost of not hand-writing a WebDriver client. Chromium and chromedriver come from the devshell
(`FORGE_CHROMIUM`, `FORGE_CHROMEDRIVER`), at one version — 153.0.8010.36 both — so the driver is
the one built for the browser. Linux only, as nixpkgs ships no Chromium for darwin; bubblewrap
comes with them for the namespace below.

`bin/look` is a bash wrapper that builds the assets (`tailwind forge`, `esbuild forge`, into the
ignored `priv/static/assets`), enters a network namespace, starts a postgres of its own and runs
`mix forge.look` inside. The Mix task builds the setup into the database, starts the app on
`127.0.0.1` with a port the kernel picks (the URL host is set to match, or LiveView's origin check
refuses the socket), and calls `Forge.Look.run/2` — the same function the gate's browser test
calls, so the test runs the code an agent runs.

**The suite's browsers share two chromedrivers, each given forty seconds to answer** (ticket 121).
Wallaby starts a pool of chromedrivers with its application, one per online scheduler, and each
`Chromedriver.Server` gives itself a fixed ten seconds (`startup_timeout`, which the pool's child spec
does not pass on). On a loaded gate machine a driver was late, the server raised, and the browser tests
after it failed: `timeout waiting for chromedriver to be ready`, `chromedriver not ready after startup
timeout` (an *exit*, not an error) or `the chromedriver pool was not there`. The first answer, two
drivers instead of seven, did not stop it. A driver that is late for good is never given more than ten
seconds by the pool Wallaby builds, so no caller-side timeout helps either (`readiness_timeout` of
`Wallaby.start_session/1` is only the caller's wait).
`Forge.Look.start_wallaby/0` therefore **replaces the pool**: it lets Wallaby start (with the scheduler
count lowered for the moment it reads it, so the first pool is two drivers, stopped at once), stops
Wallaby's pool under `Wallaby.Driver.Supervisor` and starts one of forge's own under the same name,
`Wallaby.Chromedrivers`, two partitions of `Forge.Look.driver_spec/2` with `Forge.Look.driver_wait_ms/0`
(40 s) to answer; the next call starts it again if it is not running. A session is asked for with the
same wait. **A browser that would not start is a could-not-run, in every form**:
`Forge.Look.open_session/2` returns `{:could_not_run, _}` for an error, a raise and **an exit** (a server
that gave up or was stopped, a pool not registered), which an exit left a `rescue` alone to see; `mix
forge.look` and `bin/look` exit 2 for it, as above, and the gate's test run exits 2 too
(`docs/design/testing.md` § The gate's exit status). `late_driver_test.exs` starts one of the pool's
servers (`driver_spec/2`) against a chromedriver 11 s late, and under a supervisor of its own against a
first driver that dies at once, which the supervisor replaces; `open_session_test.exs` makes each
form of failure (error, raise, exit) a could-not-run; `browser_test.exs` holds the pool's
size and that it is forge's. **Not verified here:** that load makes a chromedriver late (the record says
so; the tests use a stand-in that is late by 11 s, and load alone did not slow a driver in the
reproduction), that
two drivers carry the suite's concurrent browsers as well as seven did, and the path that starts the
pool again after it was stopped (`ensure_pool/0`'s `restart_child`): only the first start is tested.
**Nor is the forty seconds a never-answering driver is given before the start ends as a could-not-run**
(no test starts one); on a machine whose browser is broken for good a partition's browser tests would
wait that long one after another.

## Security: two ways in, locked from both sides

A look serves made-up data on a loopback port, and a machine runs several jobs.

**Nothing outside the run can reach the app, or the browser.** Two locks, because they guard
different things:

1. *The namespace.* `bin/look` re-executes itself in `bwrap --unshare-net --unshare-pid`: a
   loopback of its own that no other process on the machine can connect to. chromedriver listens
   unauthenticated and launches any binary it is told to, so a check inside the app would leave the
   worse hole open — this is what closes it. There is no weaker mode: if the namespace cannot be
   made the tool exits 2 with bubblewrap's reason.
2. *The app's own check* (`Forge.Look.Guard`). With a token configured, every request — a page, a
   LiveView socket, the worker and git endpoints — must carry it in the `_forge_look` cookie, or it
   gets a `403 forbidden` and nothing of the app. The token is `:crypto.strong_rand_bytes/1`,
   per run, held in application environment and never on a command line. **It is checked before
   socket dispatch**, which is the placement that matters: `use Phoenix.Endpoint` makes
   `socket_dispatch` among the plugs ahead of the endpoint's own, so a plug of the endpoint's own runs after a socket has been
   upgraded. The endpoint registers `Forge.Look.Guard.__before_compile__` after Phoenix's own, which
   wraps the generated `call/2`; only in the `test` environment, and with no token configured
   (the suite, a release) it passes everything. `guard_test.exs` is the proof, not the placement: a
   page, `/live/websocket`, `/worker/websocket` and `/git` without the cookie get the 403.

   The 403 has a word in it on purpose. Chromium replaces an *empty* error response with an error
   page of an origin of its own, where no cookie can be set, and the browser has to set one on
   this very answer.

**The browser goes only to the app.** Three locks, since a page can navigate by itself:

1. a `visit` must be a path — one leading `/`, no `//` or `/\`, no scheme, no space or control
   character — and is refused with its step number, text and reason **before a browser exists**
   (`Forge.Look.Steps.check_path/1`; a `visit :name` is checked when the setup's path is read);
2. the browser starts with `--proxy-server=127.0.0.1:1` and a bypass list of the app's own
   `host:port` alone (`<-loopback>` removes the implicit loopback bypass), so any other request —
   another job's port, a link, a redirect — goes to a port nothing listens on;
3. after every step the page's origin must be the app's, or the step fails "navigated outside the
   app".

The browser test drives all three: no page of the platform has an outside link, so it writes a
page that has one (a static file under `priv/static/images/look-test/`, removed after, served
behind the guard), points the link at a socket the test listens on, clicks it, and asserts the step
fails "navigated outside the app" **and that nothing connected to the socket**. Removing the proxy
flag, removing `<-loopback>` from the bypass list and removing the origin check each fail it, which
was run. The same static-page device gives the tests for a script error, a page wider than the
phone and a LiveView that never connects, none of which a page of the platform exhibits.

**Only made-up data.** The database is the run's own: a postgres on a unix socket in a directory
only that run can read, no TCP port (`bin/lib/test-postgres.sh`, shared with `bin/check`, which
keeps the probe that decides whether to start one; `bin/look` **always** starts its own and never
reads the operator's). The data directory and the store are in a temp directory of the run's. It
logs in as a fixture user through the app's own magic link (`/users/log-in/:token`), so the login
that runs is the app's and not a shortcut around it.

**What it prints** names steps, paths and reasons. The guard token and the login token are
removed from every step text and reason before they are printed or returned, because a library's
error message quotes the selector it was given; the browser's console, which Wallaby prints by
default, is switched off for the same reason and for the noise.

**Two looks at once on one machine** share no port and no database: each has its own namespace,
so each has its own loopback, and each its own postgres. The gate's browser test is the exception
— it runs outside any namespace on the suite's endpoint, on a port the kernel picked for that run
(`Forge.TestEndpoint`, and not a fixed one, so that two suites on a machine cannot collide on it),
and chromedriver is on the machine's shared loopback for its seconds, as the suite's endpoint
already is. A port that changes each run is not a port another job cannot reach, so nothing here is
closed. That is the class the open proposal *Jobs on one machine share a loopback* names, a worker change for every job and
not this note's.

Chromium's own sandbox is on. `FORGE_LOOK_NO_SANDBOX=1` turns it off, for a machine that refuses
user namespaces; the browser then loads only the app's made-up pages inside a namespace of its own.
It was not needed where this was built.

### What a look cannot show, and the browser test does

A step list cannot drop the socket, move a button by script or wait out a toast, so the frame's
transient states (`ui.md` § Transient states) are the gate's browser test's: a lost connection
(the bar's words, a sender disabled at its own place and size, the way back), the moved-button
guard on a static page loading the app's own script and styles (a scroll arms nothing, the
keyboard is never swallowed, a moved button ignores a click and takes one once its window has
passed), and a toast gone 4.5 s after logging out put it there. Each runs as a `{:call, fun}` between
ordinary steps, an operation `Forge.Look.Steps` never parses, so a list cannot name it. The guard test
holds the window itself (`--moved-guard` set on the `html` element, which the guard reads like any
other value of the token): a minute while the button has just moved, so the click is ignored however
late a loaded machine's WebDriver delivers it, then a millisecond, so a click 50 ms later meets a
button that has stayed put. With the shipped 500 ms the test failed now and then on a machine running
the gate's three e2e partitions.

**The installed app's** (`ui.md` § The installed app): the service worker's functions loaded into a
page with fakes (`received`, `tidy`, `opened`, `page`, `install`, `activate`); a real service worker
that controls the first page and holds exactly its precache list; the offline page, which a look
reaches by stopping a second listener for the same endpoint and by a test-only plug that answers 502;
the badge calls, through a recorder installed over `setAppBadge` and `clearAppBadge`; notifications
tidied on a reload; the `theme-color` meta against the top bar's colour; and the iPhone message under a
phone's user agent.

## What a look costs

Measured on 2026-11-08 in this ticket's `implementing` job (2 cores, no cgroup file to read):
**645 MiB** peak, the summed proportional set size (`/proc/<pid>/smaps_rollup`) of every process
under `bin/look` sampled every 200 ms — Chromium 465, the BEAM 113, postgres 43, chromedriver 17 (638 of the 645; the rest is bash and the crash handler) —
over a nine-step list at both widths. A 200 ms sampler can miss a spike. The agent that runs it is
about 300 MiB (the `claude` process's resident size), so a job that looks needs about **945 MiB**;
with a quarter of room, rounded up to 256 MiB, 1280 MiB. `implementing` is given the default
1100 MiB (it was 2200 until four jobs were fitted to a 4400 MiB machine), which is above that by
16 % and not by a quarter, so neither `dev.yml` nor `bug.yml` declares anything of its own and
each says why in a comment. A heavier page, or a suite run beside it, is not what was measured.

Time: a nine-step look took 17 s start to finish, almost all of it building the assets, compiling
and starting the app; a step is a fraction of a second. The gate's browser modules (`bin/check` runs them with the rest of the suite) were timed at
**about 14 s** when it was five tests and **about 38 s** at eleven; the figures are stale. At ticket
68 there were two modules and **25 tests** (`browser_test.exs` 19, `installed_app_test.exs` 6) by its count;
counted again at ticket 86 there are **29** in three modules (`browser_test.exs` 20, `installed_app_test.exs` 7,
`sandbox_pages_browser_test.exs` 2: ticket 80's count of 27 missed the third), and **37** in five since
`phone_fit_browser_test.exs` (7) held the phone's pinned bands, docks and strips to what fits and
`sim_browser_test.exs` (1) drew a simulation page, all of them **e2e**
(`docs/design/testing.md`), and the figures that follow were timed at 25 and not re-timed. The plan of
ticket 86 was to cut them to four journeys that share a browser session; that is **not built**. Each starts a browser and logs in: about **100 s** of wall time alone and about **110 CPU-seconds**
run alone (the BEAM 13.5 of it); in the diagnosis's run of the gate (1659 CPU-seconds) Chromium was about 90,
which is 3.6 a test. Their peak was about **450 MiB**, measured at five tests, one
browser at a time (Chromium 428 + chromedriver 18), inside the 4 GiB the `check` command asks for.
A Chromium per module rather than per test would take about 70 of the 110 CPU-seconds out, if
`Forge.Look.run/2` could be given a session it did not start; that is left (ticket 68's diagnosis,
step 6) because it changes the code `bin/look` runs.

The gate builds the assets itself (`mix check` runs `tailwind forge` and `esbuild forge` before the
suite): they are an ignored directory, so a fresh clone and any ticket that never ran `bin/look`
has none, and without them the browser test fails "LiveView did not connect". Checked by moving
`priv/static/assets` away and running the two tasks and the module.

## How `dev` and `bug` use it

When a changeset touches `platform/lib/forge_web/` or `platform/assets/`, `implementing` needs
screenshots, unless `implementation.md` says in a sentence why nothing visible changed. The rule is
a path match so that it can be checked; nothing checks that it was followed, **by decision**: the
prompts (`agents/implement.md`, `agents/implement-bug.md`) say how, and the review lens is what
reads the result.

- The pictures are `screenshots/*`, produced by `implementing`, named
  `<screen>-<state>-<phone|desktop>.png`: each changed screen's main view at both widths, and every
  state a "What a person sees" criterion describes at phone width (desktop too where the layout
  differs). No cap, and told to photograph what changed, not the platform.
- `implementation.md` lists the ones its run kept under `## Screenshots`. **Only the list counts**:
  a name an earlier round kept and this one did not is still on the ticket and nothing it can read
  says which job wrote which version, so the list is what tells a current picture from a leftover.
- `reviewing` has a fifth lens, *Screenshots*, as a `checker` (Sonnet) (`agents/review.md` § The lenses). It
  reads the listed pictures through forge's MCP server (`read_document`, which returns a stored image as an image) from the ticket's `screenshots/` and judges them against
  `ui.md` and the criteria; a rejection is a finding and sends the ticket back, drawn beside the
  finding with `![](screenshots/<name>)`. From round two a screenshot finding is only a criterion
  unmet, a `ui.md` rule broken or screenshots missing with no reason, and the lens runs only if the
  new commits touched the web layer or the list changed. A look that could not run is named in the
  report and decides nothing: a machine's fault does not send the ticket round the loop.
- `presenting` shows the listed pictures beside the paragraph about each, with the references
  ticket 35 built, says plainly when a web change has none and why, and says nothing about
  screenshots for a change outside the web layer.
- **The pictures are trusted to show the final code.** The prompt says to take the final set again
  as the last step; nothing checks it. A picture taken before a later change can be approved and
  presented as if it showed the final code. The reviewer judges what it is given and runs no
  browser.

Who sees them is whoever can open the ticket, behind the artifact route's existing check; nothing
is new. Nothing in a screenshot is masked and nothing looks for a secret in one.

## Simulating a change

**A change to what a person sees is shown before it is planned.** `refining` (and `refining` in
`bug.yml` when the fix is one a person sees) settles it on a page of options drawn on forge's own
stylesheet, with the ticket's real data, side by side with the screen as it is today, and the person
chooses on the page (`.forge/agents/refine.md` § Simulating what a person sees). The tools:

- `bin/look`'s `html` step saves a screen's markup as the app drew it — `html "#frame" today.html`
  after a `visit` at the width that matters — with the setup's data or, where no setup has it, a
  setup the job writes in its own checkout.
- `bin/look-sim DIR` writes a page into `DIR` (usually `$FORGE_JOB/out/workbench/`): `forge.css`, the
  built stylesheet with its fonts inlined, since a page is sandboxed to an opaque origin and reaches
  nothing outside its own files; `sim.js` and `sim.css`; and an `index.html` to fill in, which it
  never overwrites. Each `<section class="sim-option">` holds a `<template>` with a screen's markup;
  the script draws it in frames of a phone (412×915), a short phone (375×667), a phone with the
  keyboard up (412×442), a portrait screen and a wide one, in the light theme or the dark, so the
  layout's media queries and `100dvh` answer to the frame as they would to the device.
- The person chooses an option and comments on each: the page's store keeps `choice`,
  `comment:<id>` and `comment`, read live from `$FORGE_PAGES_URL` and afterwards from
  `archive/<n>/workbench@data.json`. What was chosen is copied into `refinement.md` § Decisions,
  which is what `planning` reads; the page is not an input.

**What it is not.** The options are markup changed by hand on today's stylesheet; a rule a new
stylesheet would need is written into the section's `<template>` as a `<style>`. It shows the layout
and the words, not behaviour: a hook, a patch or a keyboard is not simulated, and `pointer: coarse`
answers for the device the page is read on, not for the frame's size. `sim_browser_test.exs` checks, at phone width, that the
page draws at the size it says, in the light theme, on the platform's fonts, inside a sandboxed frame
as a page is served; it does not assert the other frames' sizes.

## Budgets

Raised without a measurement, and said so where they are written (`.forge/common.yml`):
`implementing` $15 → $20, `reviewing` $35 → $40, `limits.ticket_cost` $361 → $421. They are
estimates to be corrected from the first tickets that run the new states.

## Not verified here

- That `bin/look` runs on any machine but the one it was built on: the namespace and the whole
  tool were exercised there. The gate's browser test (Chromium and the driver, no namespace) has
  also passed on the `check` command's machine.
- That an agent following `agents/implement.md` produces good pictures, and that the lens judges
  them well: the prompts are untried. The pictures this note's author looked at were three.
- That a refinement following `agents/refine.md` § Simulating what a person sees builds options a
  person can choose between, and that a person chooses on the page from a phone: no ticket has run
  it. The flow was walked once by hand (December 2026): `bin/look-sim`, an `html` step from the
  `decision` setup, two options filled in, and the page photographed through `bin/look` from
  `priv/static/images/look-sim/` — not served as a page with its store.
- `nix build .#forge` and the worker image with the new devshell: the release's dependency hash
  was recomputed with the new lock and **did not change** (`fetchMixDeps` runs `mix deps.get` for
  production, which does not fetch a `only: :test` dependency), so no hash was edited; the release
  itself was not built. The devshell's `FORGE_CHROMIUM` and `FORGE_CHROMEDRIVER` evaluate, and the
  Chromium and chromedriver they name were downloaded and run.
