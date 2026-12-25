# Operator UI

Scope: the standing rules for every operator surface. This note is the standard — code follows
it, and a change of mind updates it first. It supersedes the UI guidance that `platform/AGENTS.md`
used to carry.

The governing idea, from `vision.md`: the operator's attention is the scarce resource, and the
queue is an inbox rather than a dashboard. Exactly one thing in the interface is allowed to be
loud — something waiting on a human — and it is marked in amber, the accent, which is used for
nothing else. Everything else is ruled, quiet, and coloured only where a colour means something.

**A phone can do everything a laptop can.** The layout changes with the width; what an operator
can reach and do does not. The redesign this note describes goes further than the one before it:
the phone is not a narrow laptop that still works, it is the primary client, designed first, and
the desktop is the same blocks with room. Where a rule below names a width, it is about
arrangement, never about reach.

## Where this comes from, and what is built

The source is the redesign handoff vendored under `docs/design/ui/`:

- `README.md` — the overview, the frame's sizes, every screen by id, the interactions and the
  token tables.
- `RULES.md` — principles, frame, components, colour, type, the screen → source file map, what
  the design assumed the code would need (§ 7) and what it asked to be checked (§ 8).
- `design_system/` — the tokens (`tokens/*.css`, imported by `styles.css`), the 24 primitives as
  React contracts (`components/<group>/<Name>.jsx | .d.ts | .prompt.md`, a preview card per
  group), the foundation cards (`guidelines/`) and one clickable loop (`ui_kits/forge-phone/`).
  Its `fonts/` is a link to `platform/priv/static/fonts/`, which holds the same two files.
- `screens/final-design.dc.html` — **every agreed screen**, grouped by area, each with an id
  (`18b`) and a caption. Open it in a browser; `screens/fonts/` is the same link. The README calls
  it `Final Design.dc.html`; the file is `final-design.dc.html`. `screens/final-design-text.txt` is
  its text, for grepping a caption by screen id.

**Screen ids in this note are the handoff's** (`18c`), so a rule can be checked against the
drawing it came from. Captions are part of the specification. **Where this note and the handoff
differ, this note wins** — it is the one that tracks what was decided and built. Every place it
departs from the handoff on purpose says so where it does, with the reason.

**The previous design is in git history.** The note before this rewrite — daisyUI themes, the
board, the review page, the Decide tab, the bottom bar and its More sheet, the capacity gauge —
is `docs/design/ui.md` at `92ea7c1`, and it is what the code at the start of the redesign
follows. § Where the previous sections went maps each of its section names to where its content
is now, so a citation of one in a code comment still leads somewhere. **§ Not built yet lists what
of this note the code does not do yet**; until a line leaves that list, the code follows the
previous note on that point.

## Principles

From `RULES.md` § 1:

1. **The queue is home.** The app opens on it and every queue button leads to it; everything else
   is reached from it, from the title menu, or from a link. The bottom strip of top-level pages is
   gone, which gives the queue item its height back.
2. **One way forward per place.** Where a thing waits on a person — approve, accept, hand back,
   extend, move — the one control for where it goes next is **a bar at the foot of the page that
   shows it, and the sheet that bar opens** (§ The way forward). It is the same on every view of the
   object, on a job's page, at every width, **and in the queue**, which takes an approval or a
   step's Accept from the item's own bar where it once only linked (ticket 107: *the queue never
   decides* is gone, on the person's request; a way the queue may not take — a transition that
   approves or merges — is still a link to the ticket). This replaces the approval card that used
   to be drawn in the queue, on the Decide tab, on the Changes tab and on the review page, and then
   the row pinned under the top bar.
3. **The bottom navigates, replies and moves the ticket on.** The strip switches views of the
   object on screen; the composer sends a message; the way forward's bar is the one decision at the
   foot, above the strip. Nothing in the content scrolls it away.
4. **Nothing transient takes a way forward's place.** Connection state, toasts and errors never use
   its bar; its own refusal is drawn above it and does not replace it.
5. **Layout never moves under a finger.** A disabled control keeps its size and place. Panels
   overlay instead of pushing. A toast floats and cannot be tapped. A button that moved ignores
   taps for 500 ms (§ The moved-button guard).
6. **Colour carries meaning, not decoration** (§ Colour).
7. **Vertical first.** Phone and portrait desktop are primary. Wide desktop adds columns; it never
   reorders (§ Three layouts).

## The affordance rule

**A border means you can tap it.** This governs every component.

- **Identifier** — states, statuses, outcomes, branches, commits, artifact names and versions:
  plain mono text, no border, no padding, no background. A state carries its mark
  (§ The three axes), which is part of the identifier and not a badge.
- **What only says has no border.** An agent's words in a chat or on the job page, a notice, a
  usage card, a commit message, a ticket's type, a `recommended` or `optional` tag, a template's
  `disabled`, a project's address, a release block: each sits on `--surface-1` or on the page, and
  a notice's attention is its 2px inset left edge in its colour (§ Space). A bordered thing that
  does nothing teaches the eye that borders lie (UX pass, A5, B6). **The context card is the
  ticket's link**: the whole card, with a trailing `›`, in place of a separate *Open game#2 ›*
  under it.
- **A filled ink button is the next step** (`variant="primary"`: ink on the page, which is white on
  dark and blue-black on light). One per region, never two adjacent: the Send of a question card,
  *Create it*, *Issue it*, the sheet's button that commits the way a person picked.
- **An amber button is a decision waiting on you** (`variant="decision"`) — Approve, Accept, and
  the way forward's other forward buttons (*Extend*, *Hand back*, *Move to*) — and it lives only in
  the foot bar and the sheet it opens, where it is the one wide button (§ The way forward). It
  leads with `◆`.
- **An outline button navigates or is secondary** — *Review the changeset ›*, *Later*,
  *Answer first*. A `›` on it says it goes somewhere.
- **An entry point to a form is `+ <Verb> a <noun>`**, an outline, full width on a phone and its
  own width from 768 — *+ Issue a token*, *+ Make a template*, *+ Add a machine* — and **the form
  it opens has an `h2` and ends in a filled `xl` *<Verb> it***, a Cancel or Discard beside it
  where there is one (UX pass, D11).
- **An outlined red button is destructive** — Reject, Revoke, End it, Destroy machine. Every one
  sits behind a confirm (§ The confirm) or a required note. **In a list it is small** — 36px, at
  the right end of the row — and **full width only on a page about one object** (a template, a
  conversation's details, a ticket's), placed last: the act a person does least is not the
  loudest thing on a list, and a thumb scrolling Secrets does not land on Delete. Signing out
  destroys nothing and is not red.
- **A choice row selects, and never commits.** A `ChoiceRow` is a 52px row with a radio (or a
  checkbox, where several may be picked), a label and its detail beneath; a question's option, a
  way forward on a stuck ticket, a token's git scope, an outcome to accept with. It is never a
  submit. **The button commits what was selected**, and says what it will do. This replaces
  the old *answer row*, the one shape that committed on a single tap: a stuck ticket's way
  forward is now two gestures, pick and confirm, which is the same shape every other decision in
  the product has.
- **A segmented switch picks a value or a view**, two to four short options of equal width — a
  token's API scope, Presentation · Files · Commits. It commits nothing either.

**Enter never commits a decision.** The free text beside one — a question card's own words, the
note beside Approve, Reject or Accept — is a box Enter breaks a line in, and only the button sends.
A one-line input submits its form on Enter with the form's first button, which on an approval was
Approve: a comment ended with Enter approved the version, and an answer ended with Enter sent the
form before the questions after it were read; a radio may submit on Enter too, in some browsers,
so a question card swallows Enter from its inputs. The composer is the one box Enter sends from, on
a fine pointer (§ Talk), because there the box is the whole form. The create forms still submit on
Enter — a ticket's title, a conversation's limits, and a new conversation's first message; this
rule is written for decisions, and has not been carried to them.

Transition actions carry a verb: `Move to planning`, never `→ planning`, and no `›`: they commit where they are. Verbs name the act and,
for a decision, its result — *Approve v1*, *Accept · shaped → planning*, *Interrupt to send now*,
*Accept anyway* — and never *OK*, *Submit* or *Confirm*.

**A navigation target is the whole region, not the identifier inside it.** A job row in Steps, a
ticket row in a project's Tickets, a row in the queue's All sheet: the tappable thing is the row,
at its full height, not a 20px `#3` inside it. Hunting for a small link is the failure this rule
exists to prevent, and a row that only *looks* tappable at one end is worse than one that is not
tappable at all.

**A navigation target never contains a control that commits.** This is the constraint the rule
above must not break. A region that navigates may not enclose a choice row's form, a decision
button or a Send — nesting one inside the other makes "read this" and "approve this" the same
gesture, which is exactly what the queue's shape exists to keep apart. A row that navigates may
still carry a control **beside** it — the chats list's *End* — as a sibling, never a child.

## The three axes

Three orthogonal axes must never render as three colours of one badge. They get three different
*forms*, because form survives greyscale, colour blindness and a glance. The form for all of them
is `StateLabel` — a mono word led by a mark with a fixed meaning — and its marks are § Marks.
**A workflow state's mark comes from one mapping**, `ForgeWeb.Topology.mark/1`, drawn by
`Indicators.state/1` wherever a state is a label — Steps, a project's tickets and history, a
proposal's ticket, the workflow's flow, a branch in the repository — and written by the subline and
the workflow map as text; the status words
StateLabel draws (`running`, `idle`, …) take their marks from the same mapping, so no list can
draw one state two ways. The ticket's status beside it is `Indicators.status/1`.

| Axis | Form | Rules |
|---|---|---|
| workflow state | the state's name, mono, led by its topology mark | a small blue dot (info) for a job or command state, pulsing only while something runs in it · `●` (link) a human state with outgoing transitions, and a chat step · `○` (muted) a terminal state, where nothing will happen. Never coloured by status, never abbreviated. A terminal state is not drawn `✓`: names are the project's, and the platform cannot tell a `done` from an `abandoned`. |
| ticket status | a word beside the state, never instead of it | Drawn only when not `active`. `stuck` carries its age (`stuck 19h`) **in amber, with no warning icon**: a stuck ticket waits on a person, so its word, its row's edge, its queue item, its step sentence and its dot on the workflow map (a ring, to tell it from a question) are all amber. It was once in warning on the ticket and the map and amber in the queue, and the two read as one colour anyway (UX re-check #4). `cancelled` is muted. `cancelled` is muted. Never a column, never a view. |
| job outcome | bare mono, coloured, at type scale | The **declared** outcome is the largest thing on the job page. The engine outcome is demoted to smaller mono beside it, with a caption naming which is which. |
| worker reachability | a dot and a word, beside the status | Whether the platform is holding a channel to the machine *now*. Orthogonal to `status`, which is what the database last recorded — a `ready` row that is not connected is the interesting case, not a contradiction. |

**`budget_exhausted` is followed by what ran out**: `· turns`, `· tokens` or `· timeout`,
beside the outcome and nowhere else, because the three want different responses from whoever
reads the row (`capacity.md` § Four exhaustions, three treatments). Not a second badge — two
marks of equal weight read as two outcomes — so it is mono at a lower opacity than any outcome
is drawn at, which also means **every row that draws a ceiling draws its outcome through
`outcome/1`**: on a row that wrote the outcome out as plain demoted text the two came out level.
Nothing at all for a job whose ceiling was not recorded. The same section says why a job's turns
are no longer drawn against its turn budget.

Outcome colour maps by bucket, not by string match: success → `--success`, non-completion
(`did_not_converge`, `budget_exhausted`) → `--warning`, failure (`error`, declared failures) →
`--danger`, anything unrecognised → neutral. **`did_not_converge` is not an error** — it is the
agent honestly reporting it could not finish. Declared outcomes are project-defined; the list is
never hard-coded.

## Tokens

The values are `design_system/tokens/*.css` — colours, typography, spacing, elevation, fonts —
copied into `platform/assets/css/` near verbatim: **dark on `:root`, light under
`[data-theme="light"]`**, every colour in OKLCH. No component library: no daisyUI, no Heroicons,
no icon font. Components are HEEx function components ported from the primitives' contracts
(§ Components). A colour is never hard-coded in a template; it is a token or it is not drawn.

### Colour

**Neutrals** are a cool violet-grey (hue 300) on dark, stepping about two points of lightness per
surface: `--bg` 15.5 %, `--surface-1` 17.5 %, `--surface-2` 19.5 %, `--surface-3` 22 %, `--border`
24.5 %. Text is `--ink` and three lower opacities, `--ink-2` 75 %, `--ink-3` 55 %, `--ink-4` 40 %;
a meter's empty part is `--track`, ink at 10 %.

**`--border` is for rules nobody taps; `--border-control` is for things that can be tapped.**
`--border` against `--bg` is about 1.2:1 on dark and 1.4:1 on light — right for the line between
two rows, and invisible as the one signal that a secondary button, an unselected choice row, a
field, a segmented switch or the context button can be pressed (UX pass, A4). Those take
`--border-control`, which is `--border-strong` (about 2:1 on either theme).

**Each colour means one thing.** Discipline matters more than the values:

| Token | Means | And nothing else |
|---|---|---|
| `--accent` (amber), `--accent-text` | **a human is being waited on**: the queue button while its count is above zero, the way forward's forward button, the current step of a workflow track **on a ticket that waits on a person** (a queue item's card, a waiting row's ticks, the step dot of a stuck ticket or one with a way forward waiting), the queue's progress, a projects row's waiting count, a waiting state's mark, **stuck** wherever it is said, and a document's `◇ unapproved` | Its value is entirely its scarcity. The current step of a ticket that waits on nobody is ink — `--info` for the step dot while something runs in it — never amber. The usage lines are never amber (§ Usage), nor is the `recommended` tag on an option, nor a selected choice, nor a warning. |
| `--info` (blue) | running: the dot, an agent's actions in a transcript, the live job chip | |
| `--success` (green) | passed, added, connected, the end of the queue | |
| `--warning` (yellow) | near a limit, outdated, expiring, non-completion outcomes, a stalled job, memory trouble (`capacity.md` § Memory), a template's slots when full | Waits on nobody, so **it is its own hue**: yellow at 100 (`89% .13 100` on dark, an olive `52% .11 100` on light), 38° from the accent and lighter than it. The handoff drew it as a paler tone of the accent's own hue — on light the very same value as `--accent-text` — and told the two apart only by where they were drawn; at a glance, on a phone, they were one colour, and every lapse and near-limit read as "waits on you" (UX pass, A21, D1). **Every warning-coloured word leads with the warning icon** — a rounded triangle with an exclamation mark, one SVG of our own (`--icon-warning` in `components.css`, a data URI the CSP's `img-src 'self' data:` allows), drawn as a `currentColor` mask on the word's `::before` at its size — in the same colour (it was the glyph `△` until ticket 107, which read as a stray shape) — a row's latest line, a warning notice's title, anything set in `text-warning`, a token's expiry, a secret nothing receives, a usage pace, a memory line, a non-completion outcome — so it survives greyscale and colour blindness as the three axes do; at 12px mono in the dark theme hue alone did not tell it from amber (UX re-check #5). The rule is one selector list in `components.css`. A figure on a gauge — a usage percentage, the header's digits — is a scale and carries none. A shown-once secret (*Copy it now*) is a warning notice, not amber: nothing waits on you there. Never a filled button, the foot bar's forward button, a waiting count or the queue button, which are amber's alone. |
| `--danger` (red) | failed, removed, disconnected, destructive | |
| `--link` (violet) | links, a selected choice, a human state's `●` | |
| `--doc` (cyan) | a document's kind icon | |

The `--*-wash` and `--*-line` variants are the same colour at low opacity for a band's ground and
edge; they mean what their colour means.

**File type hues** tint the tile an artifact's kind sits in, and nothing else (§ Artifact types).
They are kept at least 25° from every hue above, so a type never reads as a state, an outcome or a
wait: 210 Markdown, 175 code and data, 340 an image, 315 an archive, 125 an Android app (an
archive was 95 until the warning took that hue, which is now 100). None is more
saturated than the accent, so a tile is never the loudest thing on a page. Text, a log, the
changeset and any other file are neutral, told apart by their glyph.

**Syntax colours are low-chroma** — keyword 320, module 200, function 260, string 110, atom 175,
attribute and number 345, chroma 0.08 at most, comment ink at 45 % in italic — so code never reads
as status (§ The project's repository says why it is coloured at all).

**The light theme** (`21i`, `21j`) is not the dark one inverted. Its neutrals are cool, a faint
blue-grey around hue 245–255, so the warm accent stands apart from the page. Every accent gets a
light-specific value: amber as a fill is brighter and yellower (80 % 0.155 72) and as text a deep
orange (56 % 0.160 52); red, green, blue and violet are deeper; the filled button is a blue-black
ink. **The toast stays dark on light**, so it still reads as something passing. The theme is the
existing three-way switch — system, light, dark — which writes `data-theme` on `<html>`; it is
on the You page (§ You).

### Type

Instrument Sans for language, JetBrains Mono for identifiers. Both are OFL, variable woff2,
self-hosted from `platform/priv/static/fonts/` with `font-display: swap`; there is no webfont CDN
and the product must build without egress. The design depends on the sans/mono *distinction*, not
on these two faces — the system stack is a supported fallback. **Mono ligatures are off**
(`font-variant-ligatures: none`) wherever code is drawn.

| Role | Size, weight | Used for |
|---|---|---|
| eyebrow | 10.5 mono, uppercase, +0.14 em, 55 % | the one label heading a group; never two adjacent |
| meta | 11.5 mono | a top bar's subline, a row's identifiers, a merge row's meta |
| small | 12.5 | secondary prose, hints |
| UI | 13.5; tab 13 | controls, tabs |
| body | 14.5 / 1.6 | prose, documents, captions; never below 14 on a phone |
| title | 15 / 600 / −0.02 em | the top bar's title |
| panel | 16 / 600 | a drop panel's or sheet's title |
| queue sentence | 19 / 500 / −0.01 em / 1.3 | the one sentence per queue item stating what is asked |
| desktop h1 | 20–22 / 600 / −0.02 to −0.025 em | the desktop title row |

**Mono is for things the system named**: workflow states, ticket and job statuses, outcomes,
artifact names and versions, branches, commit shas, session ids, environments, capacity, counts,
durations, ages, transition targets, sublines, eyebrows.

**Mono is never for things a person wrote or reads as language**: ticket titles, question text,
option labels, anchor quotations, explanatory sentences, empty-state copy, verb button labels.

**A count says its noun in the plural but for one** (`Format.counted/2`: `1 turn`, `3 turns`), and
**a figure that says nothing is left out**: a ticket that has spent nothing carries no `0 windows`
fact, and usage with no reported figure is no row rather than `5h — · week —` (UX pass, A11,
B19). **An identifier inside an eyebrow keeps its case** (`<span class="ui-id">`): an eyebrow is
upper case by CSS, and a branch `Fix/HUD` or a sha drawn in capitals is neither readable nor what
the system named. **A URL or a path breaks only after `/` or `:`**
(`Operator.Components.breakable/1`), never inside `.git`.

**Copy** is the handoff's wording, sentence case everywhere (an eyebrow is upper case by CSS, not
in its text), second person to the reader and third about the agent, no emoji and no exclamation
marks. Where a drawn string names data — a model, a price, a provider's name — the real value fills
it, and **where the platform has no real value the string is left out rather than invented**: no
model the platform did not record, no price in a currency the provider did not report.

### Space, sizes and targets

- **Bars** (phone): the 5-hour line 3, top bar 52, week line 2, composer 64, bottom strip 56, and
  the way forward's foot bar, which is at least 64 (8 above and below its 48px buttons) and as
  tall as its words need. Desktop: header 56.
- **Controls**: 52 a primary action and a choice row, 48 a field and a secondary action, 48 the
  foot bar's buttons, 40 a strip tab, 36 a row action (Copy), 34 and 28 at desk size. **Every
  phone target is at least 44px** — a link alone in a line of text too (*The whole job ›*,
  *Details ›*, *Repository ›*), which grows to the height with its text where it was; the old 46px floor and its *no `btn-sm`* rule are replaced by
  these sizes, which are the handoff's.
- **Spacing steps** 2, 4, 6, 8, 10, 12, 14, 16, 20, 24, 30, 40. Gutters 20 on a phone and 30 on a
  desktop. **Reading measure 680px** for the presentation beside its file in Changes; a ticket's and a
  chat's views fill their column (§ Three layouts).
- **Radii**: 4 a badge, 5 a desktop control, 6 a button, field or row, 8 a card or notice, 14 the
  outer corners of a sheet or drop panel, a pill for the queue button, a count bubble, a toast and
  the composer's field.
- **Elevation is almost none.** Shadows only on what floats or pins: the way forward's sheet, drop
  panels and sheets, toasts. Scrims are a 60–70 % dark overlay, no blur.
  Structure is 1px rules, not cards.
- **Selection and attention** are a 2px inset left edge: ink for selected, amber for waiting on
  you, red for broken. Never a coloured border on a rounded card.

### Marks

State is carried by Unicode marks with fixed meanings, never by an icon set:

| Mark | Means |
|---|---|
| `◆` | waits on you (amber); leads a decision button |
| small blue dot | running (info): `0.5em`, drawn by `ForgeWeb.Indicators.mark/1`; it **pulses only while something runs** (`data-running`) and not at all under `prefers-reduced-motion`. Its text form where no markup can go (an SVG label) is `•`. It replaced `▸` in December 2026 (ticket 107), which read as a folded row's disclosure |
| `▸` | a folded row's disclosure, turned when open; also the repository tree's and the history's own marks and the pointer *▸ next command starts here*. **Never a running mark** (the dot is) |
| `●` | a workflow step or state |
| `↻` | an update step: the platform's own work, which brings the ticket's branch up to date and moves on — in ink, neither a job's blue nor a person's link colour (`workflow-grammar-v1.md` § Bringing the branch up to date) |
| `✓` | done, passed |
| `✗` | failed |
| `◇` | a document an approval waits on, where approval is possible (§ Semantics that must not be lost) |
| `○` | idle, terminal |
| `›` | navigates — drawn on a link and never on a button that commits in place: not on *Send*, a dock's commit, *Admit* or *Start the release*, nor on an action such as `+ New` that opens where it is (`button/1` draws it on a link only) |
| `▾` `▴` | a menu or details, closed and open |
| `‹` | back to the queue, on the queue button |

Two inline stroke SVGs exist, at 1.5–1.6px with round caps: the queue's inbox and the composer's
send arrow. **Object kinds** are a 26px tile tinted at 16 % of the kind's colour with a mono glyph —
`md` a document, `±` a changeset, `⑂` a branch, `⇡` a release — which is the `TypeIcon`
primitive (the handoff's `⌁` has nothing to name: a failure is never a toast nor a row of its own); an artifact's file type is drawn through the same tile (§ Artifact types).
The logo (`design_system/assets/forge-logo.svg`) is drawn on sign-in only; the desktop header is the
plain wordmark `forge` with the version beside it.

## Components

The 24 primitives of `design_system/components/`, ported as HEEx function components. Each keeps
its contract's attributes and states; the `.prompt.md` beside each says when to use it.

| Group | Primitives |
|---|---|
| actions | `Button` — `primary`, `decision`, `outline`, `danger`; sizes; `fill`; a trailing `›`; a leading `◆` on a decision |
| navigation | `TopBar`, `QueueButton`, `UsageLine`, `BottomStrip` |
| decisions | `DecisionRow`, `DropPanel` |
| forms | `Field` (label above, hint or error below, `mono`), `Segmented`, `ChoiceRow`, `Stepper`, `Composer` (a leading slot for the paperclip, § Attaching files) |
| data | `ContextCard`, `ListRow`, `WorkflowTrack`, `StateLabel`, `DiffStat`, `TypeIcon`, `CountBubble`, `Eyebrow`, `FactList` |
| feedback | `Notice`, `Toast`, `Sheet` |

**Disabled keeps size and place**: the same element, never hidden. An outline or quiet button
goes to 45 % opacity; a filled one — primary or decision — is drawn on `--surface-3` with
`--ink-4` text instead, because a filled ink slab at 45 % reads as a working grey button and a
washed amber one as a pressed decision (UX pass, A20, B20). **The selected segment** of a
segmented switch is `--surface-3` with a 1px `--border-strong` ring and full ink, the others
`--ink-2`; each option is padded 10px either side, so a switch sized to its content never runs
its labels together. **A select** draws no native arrow: a `▾` in `--ink-3` on a field's border,
and `accent-color` is ink on `:root`, so no control falls back to the browser's blue.

**The workflow track** draws its labels from 768px up in the content column. On a phone and in
the wide context column it draws its segments alone — each carries its state's name as a
`title` — because six labels in 350px cut every one of them, the current one included, and the
facts line beside it already names the state. **Hover** on a
desktop is `--surface-2`; **pressed** does not shrink; **selected** is `--surface-2` with a violet
border on a choice, or the inset ink edge on a row. **Motion** is 120–220 ms on
`cubic-bezier(.2,.7,.2,1)`: panels drop or rise, toasts fade. Nothing pulses and nothing spins,
except the one small dot that says something is running (§ Marks), which stops under reduced motion.

**A count bubble is grey.** It is amber only where what it counts waits on the reader — the queue
button's count, a projects row's waiting count — and a view's count in the strip is never amber.

**Where they live.** `ForgeWeb.UI.Navigation`, `.Decisions`, `.Forms`, `.Data` and `.Feedback`
(`platform/lib/forge_web/components/ui/`), imported into every LiveView and component; their
styles are `assets/css/components.css`, one `ui-*` class per part, in Tailwind's components layer
so a caller's utility still wins. Two primitives keep older names because seventy-odd call sites
use them: `Button` is `CoreComponents.button/1` and `Field` is `CoreComponents.input/1`. What the
port says that the contracts do not:

- **`button/1` defaults to `secondary` at `lg`** (48), not the contract's `primary` at `xl`: every
  call site written before the primitives passed no variant and meant a bordered button, and
  filling them all would put two filled buttons side by side. A page names its variant and size.
- **A choice, a segment and the stepper are real form inputs** — a radio, a checkbox, a number —
  so a form's `phx-change` sees them and a reconnect restores them (§ A reconnect is not a
  reload). A choice row and a segment draw *selected* from the input's own `:checked`, so they
  answer before the server does. The stepper's − and + step the number in the browser and fire
  `input` (`forge:step` in `app.js`), the one script a primitive adds.
- **The composer is a textarea**, not the contract's one-line input, growing to six lines,
  with the Enter rules of § Talk and § The affordance rule in its own hook — which
  `Conversations.message_box/1` reads too, until the chat screens are drawn with the composer.
- **The context card's ticket reference is `ref`**, since `id` is the element's.
- **A field keeps 8px below itself**, which the contract does not draw, because the forms written
  before the primitives stack fields without a gap of their own.
- **A usage line with no figure** keeps its band and draws neither track nor fill (`capacity.md`
  § Two objects).

## The frame

**Every signed-in page is drawn in one frame**, from one layout, so that a queue count, a usage
line or a lost connection is drawn the same way and in the same place everywhere. The frame is
`Layouts.app/1`, which every LiveView renders first, fed by one `on_mount` that reads what it
draws — the queue count, the usage lines, the waiting accounts a node admin's count includes — and
keeps them current: it hears queue changes on a topic tagged with the project, matches the
project against the viewer's own before reading anything (CLAUDE.md § Rules), and recounts at
most once a second. A change is announced there only when it can change somebody's queue: a
ticket's, a conversation's state or a person's message, and of a reply streaming in, only the end of
its turn, when it starts waiting on its person — no block before it, which would have every open
page rebuild its queue for each sentence a chat says. The root template, which is
rendered once per HTTP request and never patched, draws none of it. Sign-in screens are drawn in
a frame of their own with no usage lines and no
queue (§ Signing in).

### The phone

Width reference 412px. Top to bottom, every band a fixed height except the content:

| Band | Height | Holds |
|---|---|---|
| 5-hour usage line | 3 | § Usage. Tappable: opens the usage panel. |
| Top bar | 52 | Left, **the queue button**: a 34px pill in a 46px target, `‹`, the inbox icon and the mono count; amber while the count is above zero, quiet at zero; **always goes to the queue**, never back. Middle, **the title** (15/600, cut with an ellipsis) over **the subline** (mono 11.5: the object's number, state and status). Right, **the context button**: the object's parent by name, `game ›`, bordered — or on a project's own page, `+ New` (§ The project page). |
| Week usage line | 2 | Replaces the top bar's bottom border. Tappable, as above. |
| Content | the rest | The page's only scroller, except on a page that fills the frame (below). An optional split pane for questions (§ The question card). |
| Composer | 64, when there is one | § Talk. |
| Foot bar | 64 and up, when something waits | § The way forward. In the dock, above the strip, beneath the composer. |
| Bottom strip | 56, when the object has views | § The bottom strip. |

**The frame fills the viewport exactly.** `100dvh`, less nothing: fixed bands and a scroller of the
page's own (a page that fills the frame has several, below), so the composer is never below the fold
and the strip never scrolls away. The composer and the
strip sit above the safe-area inset (§ The phone). The viewport declares `interactive-widget=resizes-content`,
and a hook sizes the frame from `visualViewport` where the browser ignores that, so the on-screen
keyboard pushes the composer up rather than covering it. **The height it sets lasts through the
page's patches**: until December 2026 every patch — a keystroke in a form that validates as it is
typed — removed it, so the composer went back under the keyboard at the first letter (seen in
Chromium with the height set as the hook sets it; an iPhone has not shown it here). When the frame
is shorter than everything fixed in it, the content is what gives way, never the composer.

**What the browser brings into view, it brings to above the dock.** The scroller keeps the dock's
height as its bottom scroll padding, so the line being typed in a field of the page — New chat's
first message, with the keyboard up — is never under the Start beneath it (in December 2026 the
last three of eight lines were), and a control reached by Tab is not left behind the composer.

**What is pinned is held to what fits, and the act in it stays in sight.** A band that can grow — the
hold or take-over band, a question card, a drop panel or the way-forward sheet holding a note —
never pushes the composer, a Send or the strip off the bottom of a short phone. Each is capped and
scrolls inside itself, and the button that acts is pinned to its foot, so it is in view while the
person types: a drop panel's and the way-forward sheet's actions. A question card is capped at what the
scroller can hold beside the composer, as well as at the person's own limit (§ The question card).
Found in December 2026 at 375×667, and at 412 wide with the keyboard up: the hand-back form's submit
was 75px below a frame that did not scroll, and a step's reply box sat under the strip.

**While the keyboard is up, the strip steps aside.** On a touch screen (`pointer: coarse`) the
bottom strip is hidden while `#frame` carries `data-keyboard`, so typing has its 56px back. That
attribute is the `.ViewportFrame` hook's, and it is set when a text field has the focus **and** the
visual viewport (`height × scale`) is more than 120px shorter than the tallest it has been at this
width (reset when the width changes, which is a turn of the phone). **The focus alone is not a
keyboard**: Android's back gesture closes the keyboard and leaves the focus on the field, and the
rule that hid the strip on the focus left a page with no strip and no keyboard (ticket 107, a step's
Docs in the installed app, with Talk, Steps, Changes and Activity out of reach). The hook measures
again on the visual viewport's resize and scroll, the window's resize, focus in and out, a turn of
the phone, `pageshow` and `visibilitychange` (the numbers the browser holds on coming back from the
background are the old ones for a moment, so it forgets the tallest and measures again 300ms
later), and every measure also clears a frame height that is no longer true. The strip only
navigates (§ The bottom strip), and nobody switches views mid-sentence. A pointer that is not coarse
keeps it: a desktop's keyboard covers nothing.

**What is docked stays at the foot of what is visible.** On a page that fills the frame (a chat, a
ticket) the frame's own content does not scroll: `#frame-content` is `overflow: clip` there, the
page's views scroll in themselves, and a view whose root is not a bounded pane scrolls in
`.frame-body`, above the dock. So anything else drawn inside the content has to scroll itself: the
right-hand column does (§ Three layouts). Before, anything that overflowed the middle column made
`#frame-content` scroll, the sticky dock rode up with the column it sticks in, and the reply box
stood where the bottom had been with empty screen under it (the person, 2026-12-10, with a
screenshot of the keyboard up in Vanadium). `clip`, not `hidden`, because focus and `scrollIntoView`
still scroll a `hidden` box. A dock still taller than the room scrolls in itself, capped at the
column's height. A page that is not a fill page (the queue, a job, a project) grows with its
content, and the sticky dock holds there.

**The phone's insets are the frame's to keep.** The viewport says `viewport-fit=cover`, so
`env(safe-area-inset-*)` is real (`--safe-top/right/bottom/left`, zero on a desktop): the top bar's
own ground carries the status bar's room as its top padding, the frame carries the sides in
landscape, and the bottom inset goes on whatever is lowest on the page — the strip; else the dock;
else the content's foot — so the queue's bar is never under the gesture bar or the home indicator.
With the keyboard up the bottom inset is dropped (the keyboard is what is under the dock, and a band
there is the empty band the person saw). Without `cover` the inset was 0 and the queue's bar sat
behind Android's gesture bar.

**A text box that grows keeps its caret in sight, and keeps six lines.** The reply box and every
box drawn by `forms/Composer` and `Conversations.message_box` grow to six lines and then scroll
inside themselves. The measure sets the height to `auto`, which throws the scroll position away, so
the hook keeps `scrollTop` across it, and a keystroke at the end of the text scrolls to the end.
The cap is six lines or the room the frame leaves (the frame less the top bar, the strip where it
is shown and the rest of the dock), and never less than a line; the box is measured again when the
frame's height changes, with the keyboard, not only at a keystroke or a patch.

**Both ends of the top bar always mean the same thing** (`5j`): left is the queue, right is the
parent object — or, on a page with no parent, its one action: a project's `+ New`, and the queue's
**All N**, which opens the All sheet and so spends no row of its own above the item (UX pass, A1).
An action draws no `›`. On the queue, which has no queue button, the title starts at the 20px
gutter, so the page has one left edge. There is no back arrow — moving to the next thing goes through the queue, and
moving up goes through the parent — and back *within* a page is a back row at the top of its
content (`‹ Settings`).

**The title is a control.** On a top-level page it is a switch, `Queue ▾`, that drops the title
menu (§ The title menu). On every other page it drops the object's details (§ Drop panels): a
ticket's facts and lifecycle (`6d`), a chat's (`15e`), a project's (`7f`). The title shows `▴`
while its panel is open.

**Top-level pages** are Queue, Projects, Chats, Machines, and Usage. Their title is the switch, and
they draw no strip — but for Machines, whose three views (Machines · Templates · Credentials) are one
top-level place with a strip of its own (`12f`, `14a`; § The bottom strip). The queue's top bar draws no queue button — it is the queue — and the others keep
it on the left (`19c`).

### The installed app

forge is a web app that can be put on a phone's Home Screen (ticket 62). Nothing here changes a
layout, adds a form or invites anybody to install: the one place forge mentions installing is the
iPhone's refusal below.

**The manifest** (`priv/static/manifest.webmanifest`, static; in a release the page links its
digested copy, `manifest-<md5>.webmanifest?vsn=d`, which the endpoint serves beside the plain
address, and the plain one stays for a browser that installed with it — § The digested address
below): `id`, `scope` and `start_url` are
`/`, `display` is `standalone`, the name is `forge`, and `background_color` and `theme_color` are
the dark theme's ground, `#0d0b0f`, which is what an Android launch screen shows whatever theme
the person chose (an iPhone has no launch images here and shows its own plain screen). **Shortcuts**
are three fixed addresses, never built from a request: Queue `/`, Projects `/projects`, Chats
`/chats`. Android and desktop Chrome offer them on a long press; iOS has no manifest shortcuts, so
there they do not exist. Signed out, a shortcut or a tapped notification leads through sign-in to
the page it was for, as any address does.

**The status bar.** `<meta name="theme-color">` holds the top bar's ground in the theme being
shown — `#0d0b0f` dark, `#fafdff` light, once each in `ForgeWeb.Layouts` as the meta's data
attributes, and a browser test checks both against the top bar's computed colour — and the theme
script rewrites it whenever the theme changes. The page declares no
`apple-mobile-web-app-status-bar-style` (iOS draws its default bar, so its text is always legible
on either top bar). The viewport says `viewport-fit=cover` (ticket 107, § The phone: without it
`env(safe-area-inset-*)` is 0 and the queue's bar sat behind Android's gesture bar), so the top bar
**keeps the status bar's inset itself**, as its own top padding on its own ground, and starts no
higher than the bar's edge on either phone. The page also carries `apple-mobile-web-app-capable` and `apple-mobile-web-app-title`, which
older iOS reads in place of the manifest.

**The badge.** The app icon's badge is the queue button's figure for that person, `Queue.count/1`
(account approvals included for a node admin). An element in the frame, hook `.Device`, sets it from
`data-count` on every mount and update and clears it at zero; the sign-in frame draws `0`, so
signing out clears it. While forge is closed, each push carries the recipient's own figure as
`badge`, computed per recipient at the time of sending, and the service worker sets it. The number is
passed as it is; the phone decides how to draw it. **Platform limits:** Android draws no number on a
web app's icon (the calls do nothing and Android shows its own dot); an iPhone shows a badge only
once notifications are allowed.

**Tidying.** A notification about an item is stale once that item no longer waits on the person,
by the same rule that made it waiting (`Queue.waiting?/1`, over the person's own queue). The device
removes stale ones **on every push and on every opening of forge** (a full page load and the page
becoming visible again, and when the count changes while open), and sets the badge to the true figure at
the same time. It asks `GET /push/waiting`, which answers only the signed-in, approved person about
themselves — `{"count": n, "tags": [...]}`: the queue button's count and the tag of every waiting
item, `Forge.Push.tag/1`, which is also the function that names a pushed notification, so the two
cannot disagree. Anything else — signed out, pending, suspended, a project token — gets a 401 and no
body, never a redirect, and the answer is `no-store`. It runs with the session but without the browser pipeline's flash, CSRF token and root layout — in particular not the flash, which a read clears — because the service worker asks in the background (when a push arrives, or a page it was told about comes into view), and a request like that landing between a redirect and the page that draws its toast would take the toast. The list is a read and not part of the push
because a push payload is capped near 4 KB and several hundred tags are not.
A notification is closed only when its data says `item: true` (every item push does; **the digest
never does, so nothing tidies it**, and nor does a notification shown by an older service worker,
which carries no mark), its tag is not in the list, and it was shown before the read began
(`data.shown`), so a slow read cannot close what a newer push has just shown. Closing is silent: no
sound, no vibration, no new notification.

**There is no push when an item stops waiting.** An iPhone revokes a subscription after three
pushes that show no notification, and Chrome shows a notification of its own when a push shows
none; a replacing push would leave an entry per answer. So a stale notification, and a badge that is
too high, stay until the next push or the next opening: an accepted limit.

**The offline page.** `GET /offline` is forge's own page, rendered with no session: no CSRF token,
no cookie, nothing of the person's, in the theme the person chose (the same script as every page),
laid out for a phone. It says **forge can't be reached** — *This device is offline, or the server isn't
answering. The page will load as soon as it can.* — and has a *Try again* button that reloads the
page that was asked for; the `online` event does the same unprompted. Neither submits a form. The
service worker serves it when a page *load* (a GET navigation) fails, or when the server answers 502,
503 or 504 — what the proxy in front of the platform sends when it cannot reach it; forge itself sends none of
the three. A page that is already open and loses its connection behaves as before (§ A reconnect is
not a reload).

**What the service worker keeps.** Only the offline page and the public static files it needs to draw
— the stylesheet and the two fonts — each by the exact address the page links, and nothing in answer to
any other request. It steps in only for a GET page load, and for those exact files, network first;
form posts, the LiveView connection, the API, downloads and every other request pass through with no
`respondWith`. After signing out nothing of the person's is on the device, because none ever was.
The script is `GET /sw.js`, rendered per release (`ForgeWeb.DeviceController`) with that release's
version and its file list in front of the source, `no-cache`, registered with
`updateViaCache: "none"`; it calls `skipWaiting` and `clients.claim`, and deletes the
`forge-offline-*` caches of other versions, so a release's worker takes over with nobody
reinstalling anything.

**A notification opens forge's own pages.** A tap opens its address only when it is on forge's own
origin; anything else — another site, `//host`, `javascript:` — opens the queue.

**The iPhone message.** Push on an iPhone exists only for a web app on the Home Screen. Where
`PushManager` is missing and the device is an iPhone or iPad not running from the Home Screen,
*Notify me* (the queue's button and You's switch) says, where its errors appear: *On an iPhone,
notifications need forge on the Home Screen. Add it from Safari's Share menu, then turn
notifications on there.* Any other browser without push keeps *Notifications unavailable: this
browser has no push support*.

**Not verified here** — what only a real phone can confirm, which the person checks after merging:
installing on each phone and signing in from the installed app (password and OIDC; on an iPhone
Safari and the installed app do not share cookies, so an emailed link signs in Safari and OIDC may
finish outside the app); a push arriving; the badge on an iPhone; tidying on a phone —
`getNotifications()` and `close()` on iOS, and that the tidy completes in the time a push allows;
that iOS paints `theme-color` behind the installed app's status bar; the shortcuts; and the platform
behaviours this note relies on and has not seen — an iPhone revoking a subscription after three pushes
that show nothing, Chrome showing a notification of its own for such a push, and Android drawing no
number on the icon. The manifest's contents are checked by the suite (`device_controller_test.exs`), the address a
release links by `digested_static_test.exs` (the digested copies made by Phoenix's own digester and
requested through the endpoint), and whether a browser takes it as installable by headless Chromium.
What headless Chromium checked: the offline page with a real service worker, the badge calls, which
notifications are closed and which kept, the iPhone message, and `Page.getInstallabilityErrors` on a
page whose manifest link is a digested address (none). Not Vanadium's own install flow: that is a
phone's.

**The digested address** (ticket 70). A release runs `mix phx.digest`, so `~p"/manifest.webmanifest"`
renders `/manifest-<md5>.webmanifest?vsn=d`, and `Plug.Static`'s `:only` compares the first path
segment exactly: until ticket 70 it served the plain name and answered 404 to the one the page
linked, so no Chromium browser found a manifest and forge could not be installed (the digested
`favicon.ico` had the same fault). The endpoint now also sets `only_matching` to
`ForgeWeb.static_prefixes/0`, a `<rootname>-` prefix for each top-level file in `static_paths/0`
(`favicon-`, `robots-`, `manifest-`), so a top-level file added to that list is served digested with
no second edit. Reachable by it: the digested copies of those three files and `robots-<md5>.txt.gz`
when asked for by name, and nothing else at the top of `priv/static` (`cache_manifest.json` is not).
No route starts with those prefixes. Nothing was digested in development or test, so this could not
have been seen there: the test makes the digested files itself.

### Three layouts

| Layout | Width | Arrangement |
|---|---|---|
| phone | below 768px | § The phone. |
| portrait | 768–1439px | The desktop header and title row, then **the same blocks stacked in the phone's order**. An object's strip views become the title row's tabs. |
| wide | 1440px and up | The header and title row, then columns: **a list column of 320–360px on the left and/or a context column on the right**, the content between them, filling what they leave. The context column is 400px to begin with, 360px at least, and its width is the person's (below). |

**What sits under the content belongs to its column.** The composer, the queue's question card
and its Later · Send dock, a ticket's dock and an empty page's one button are drawn in the content
column, at the page's measure and centred with it — sticky at the foot of the scroller, so they
never scroll away — and on a wide screen they stop where the list and context columns begin,
which then run the window's full height. Drawn across the window they sat 30px off every edge of
the content they answered, a commit button 700px from the choices it committed, and a list
column cut off after two items (UX pass, A2, B1, C18). **The content column is centred on every
page**, and a page that asks for all of the width (`measure={nil}`) still stops at 90rem. **Every
view of a ticket and of a chat is one width** — Steps, Changes, Docs, Activity, and Talk on a step
(`measure={nil}`): the frame's full measure, 90rem at most, less the right-hand column where there
is one (ticket 48; before it Steps, Docs and Activity were a 46rem column, a chat 48rem and Changes the
width of the page from 1440px, so a tab moved the title, the tabs and the text's left edge). **The
content fills it, from one left edge**: rows, messages, the question card and its *Send*, a choice
row and its button, the composer. **The title row and the tabs do not move between views**, nor
from a ticket's Steps to its step's Talk. An agent's prose is not held to 68 characters a line on
these views — a person's decision, with the cost that a ticket with nothing waiting is up to 90rem
of text on a wide screen. Changes' presentation beside the file it follows (`19g`) is Changes' own
layout inside that width, not an exception to it.

**The right-hand column is the person's to resize** — on a ticket and a chat, from 1440px, where
they draw one: the document an approval or a step's Accept waits on, a chat's *What it changed*.
**It scrolls in itself**, with a scrollbar of its own when what it holds is taller than the window,
its header line included, and scrolling it moves nothing else: not the conversation, the reply box,
the way-forward bar or the tabs. An open patch's file name sticks to the column's top, its padding
taken back so that no code runs above it. These pages are clipped to the window (§ The phone, *What
is docked stays at the foot*), so without it the rest of a long document could not be reached, which
is how 0.33.0 to 0.37.0 drew it (ticket 129).
**The line between the content and the column is the handle**, `col-resize` on hover, a separator
that resizes the column, focusable, moved by the arrow keys (← widens the column; 16px, 64 with
Shift) and put back to its 400px by a double click. **One width serves every ticket and chat**, kept
in the browser (`localStorage` `forge:aside-width`, applied before first paint) and never sent to
the server, so another browser starts from the default. **The column never draws below 360px and
the content never below 34rem**: a width remembered from a larger window is held to those when
drawn, whatever is stored. There is no handle on a phone or a portrait screen, nor on the split
inside Changes (`19g`), which stays as it is.

**The order is never changed** — wide adds columns, it never moves a block above another — so a
person who knows the phone's page knows the desktop's. Every page has a wide and a portrait
arrangement; the handoff draws them for the queue (`13f`, `13g`), a chat step (`16h`, `16i`),
Changes (`19g`, `18f`), the job (`21a`, `21b`), a chat (`15f`), a project (`7g`, `7h`), proposals
(`8e`, `8g`), the repository (`10f`), the projects page (`11e`), settings (`9i`, `21h`), machines
and templates (`12o`, `14f`) and usage (`23b`), and the rest are extrapolated from those by the
rule above.

**The desktop header** is 56px: the wordmark `forge` with the platform's version in muted mono
beside it, the title menu's switch, Queue with its count, the usage digits (§ Usage), and the
account by its address's local part (the whole address is its title). **The switch names the
section the page is in** — the top-level page's own title; Chats on a chat; Machines on a machine;
Accounts and You on theirs; Projects on a ticket, a project, its repository and its settings; Menu
on not found — where it once said *Projects ▾* on every inner page, a chat and the 404 included
(UX pass, A6). The queue's list column heads itself with its count alone, not a fourth *Queue*. **The version** is the application's own, which every `mix.exs` reads from `VERSION`, so
it is the release the node is actually running: the first thing to say when reporting something,
and the way to see that a deploy took. On a phone it is the last line of the title menu. It is
drawn for a signed-in account only: the sign-in page tells nobody which release is running.

**The title row** carries a back link in mono 12, the page's h1, the state, and the view tabs
(32px) on the right — the same list the phone's strip draws, from one definition. **On a page
with no list or context column it takes the body's measure and centring**, so the title starts
where the content does rather than at the window's gutter above a centred body (UX re-check #16);
beside a list column it stays at the gutter, over the list. **A ticket's and a chat's views are
all at 90rem**, so the title row is the same on each and is not cut short on one view and whole on
another. The decision
row on a desktop is 56px and spans the window under it; its button is 34px.

### The title menu

`19b`. Tapping a top-level page's title drops the menu from the top bar over a dimmed page. Each
destination carries its state, so the menu doubles as an overview:

- **Queue** — the decisions waiting, in amber while there are any.
- **Projects** — how many, and how many wait on you: *2 projects · 1 waits on you*.
- **Chats** — how many are live, and how many there are: *1 live of 2*, led by the dot.
- **Machines** — busy and idle; *none yet* rather than *0 busy · 0 idle*.
- **Usage** — the two windows (§ Usage), or *no figures yet*. **This row opens the usage panel**
  in the menu's place rather than going to `/usage` (the panel's *Details ›* does): on a phone the
  two usage lines are display-only — 3px and 2px at the screen's edge are no target — and this is
  the way in. With a fine pointer the lines stay clickable, each reaching 6px further into the
  page.
- At its foot: the account (its address, leading to You), and for a node admin **Accounts** with
  the number waiting (§ Accounts). The version is the last line.

**What each destination says is read when the menu opens, not on every page's mount**: the frame
draws the title, and the per-destination figures cost a read only for the person who asked to
see them. They are scoped as the pages they lead to are — the projects counted are the viewer's.
Tapping outside, the title again, or the handle at the panel's foot folds it.

**This replaces the nav row, the bottom bar and the More sheet.** The objection that once forbade
a menu — *no hamburger at any width* — was to hiding the product's places behind a control, and
it held for the places that matter most. They are still one tap away: the queue is the left end of
every top bar, the parent object the right end, and the menu names every top-level place with its
state, which a row of nav labels never did.

### Drop panels

**The one overlay pattern.** The title menu (`19b`), an object's details from its title (`6d`,
`15e`, `7f`), a drop panel's own confirmations and the usage panel (`22e`) are all one
component: a panel that drops from the bar it belongs to (for the usage panel, from either line or, on a desktop,
the usage digits), full width on a phone and anchored to its
trigger on a desktop, over a 60 % scrim, with the 14px radius on its outer corners and a handle at
its foot. **Nothing below it moves.** A tap outside, the trigger again, or the handle folds it;
Escape does on a keyboard. A panel taller than the room under its bar scrolls inside itself, and
**its actions stay pinned at its foot** (§ The phone): a note being typed never scrolls Approve or
Reject out of sight.

A drop panel that holds a form — a decision's note, a release's note — holds it in a form with an
`id` and a `phx-change` (§ A reconnect is not a reload), and **its errors are drawn inside it**
(§ Errors stay where you acted).

### Sheets

**From the bottom, only for things opened from the bottom**: the project's `+ New` (`21c`), the
queue's *All* (`13e`), a repository's branch picker (`10b`), **the way forward's sheet** (ticket
107, `way-sheet`), which is the exception to the next sentence, and **the grant sheet** (ticket 109,
below): it is not a `<dialog>` but a layer
over the frame — a scrim button and a sheet in `.frame-sheet`, `max-height` 88 %, 40rem wide from
768, its form's actions pinned at its foot — because it has to be drawn by the page that holds the
bar, patched with it, and keep its draft when the page does. A native `<dialog>` drawn as a bottom sheet, opened with `showModal()` from a
dispatched event and closed by Escape, a tap on the backdrop, or navigating; focus and inertness
come from the element rather than from code. **It opens with the focus on the sheet itself**
(`autofocus` on it, out of the tab order), not its first row, which opened wearing the focus ring
as if already chosen.

**The grant sheet is the second layer sheet** (ticket 109, option C of the `workbench` page,
`archive/109/workbench/`), and it widens *only for things opened from the bottom* for the reason the
way forward's did: it is a layer over the frame (`grant-sheet`, in `Layouts.app`'s `:sheet` slot,
its open state held by the page's server side) and not a `<dialog>`, because it is drawn by the page
that holds it, patched with it, and has to keep a half-filled draft when the page does (§ A reconnect
is not a reload). What is particular to it is that it is **one form, the same wherever access is
granted** — from a request in the queue, from the job page's Access section and from a chat's
details (§ Access) — so that a person learns it once and the three places cannot drift. Its body
scrolls inside the sheet and its foot, **Cancel · ◆ Grant**, stays in view while it does, and it
shares the way sheet's body and foot rules and not a copy of them.

### Dialogs

**A centred box, for the one question a sheet is too small and a confirm too slight for**: a native
`<dialog>` opened with `showModal()` from a dispatched event, as a sheet is
(`ForgeWeb.UI.Feedback.dialog/1`), in the middle of the screen, its `max-height` in `dvh` with the
body scrolling inside it. Focus is held in it and the page behind is inert, by the element; **Escape and
a tap on the backdrop close it**, and the page's patches leave its `open` alone
(`JS.ignore_attributes(["open"])`). Its buttons are named for the act, as the confirm's are — the first
is the way out, drawn first (*Keep it packed*) — and the one that acts carries the event; opening it
sends nothing. **Both are the large size (48px)**: the medium is 42px, under the phone's 44px target
(§ Space, sizes and targets), which the browser test of the dialog holds to at least 44px. **It is used once, for unpacking an archived ticket or chat** (§ The details), because
what it has to say — what comes back, what does not, for how long — is longer than a confirm's
sentence, and a person has to read it before they press. Anything shorter is a confirm, and anything
opened from the bottom is a sheet.

### The confirm

**A second look is asked in place, never by the browser.** `ForgeWeb.UI.Decisions.confirm/1`
draws the trigger; tapped, it gives way to the sentence that says what will happen and two
buttons named for the act — *Keep it* (outline) and *Revoke it*, *Destroy it*, *Take it out*
(outlined red) — on the red wash with a 2px red edge, under the row it is about. Nothing else
moves, it opens and folds in the browser with no round trip, and it stays open across the page's
patches. The button that acts is the one carrying the event; the trigger sends nothing. A weighty
act that destroys nothing — re-pinning a ticket, sending it on, granting admin — asks the same
way in the neutral tone.

It replaced `data-confirm` and the browser's `window.confirm` at nineteen sites (UX pass, D3): *OK
/ Cancel*, against § The affordance rule's verbs; unthemed; a system alert detached from the row on
a phone; and one Chrome lets a person switch off for the rest of the page, after which every
Destroy ran on one tap. A test reads the web layer's source and fails on a `data-confirm`.

What asks: revoking a token or a credential, deleting a secret or a waiting account, removing a
member, a mirror, a template or a provider credential, destroying or retiring a machine, ending a
conversation, cancelling a ticket, taking one out of the merge queue, suspending an account,
making someone a node admin or a project admin, making yourself a project member, re-pinning a
ticket, sending one on from a merge conflict and switching a schedule on (in neutral tone: it says
what the schedule admits, how often in words, and that each ticket is admitted in the person's
name; switching one off asks nothing). **Two things that spend or restore ask differently from the rest**:
unpacking an archived ticket asks in the centred box of § Dialogs (the one exception to asking in
place), and restoring a *packed* ticket asks in place, in the neutral tone, because it unpacks the
ticket first (§ The details).

### The way forward

`16f`, `18b`, `18d`, `18e` as drawn first, as a row pinned under the top bar; replaced in December
2026 (ticket 107, "UX on mobile very bad") by a foot bar and a sheet. The row, a stuck ticket's list
of ways in Steps, *What next* at the end of a presentation and the details' list of ways were four
places to look for one thing, and none of them was where a thumb is. **Wherever a ticket waits on a person there is one
control for where it goes next**, drawn one way: a changeset or document approval, a chat step's
Accept, a stuck ticket (out of budget, failed, rested in a human state), a taken-over ticket's hand
back, and the queue's item for each. The pieces are `ForgeWeb.WayForward` — one pure model,
`build/2`, and the bar and the sheet that draw it — and nothing else draws one; the pages hold only
what they already held of the ticket and hand it over.

- **The bar** is at the foot, in the dock (§ The phone): *Later* (the queue's item only), *Talk*
  (a chat step's views other than Talk itself), **Other ways ▴** and **the forward way as the one
  wide amber button**, named for what it does and where the ticket goes — *Approve and merge*,
  *Approve, go to planning*, *Accept, go to planning*, *Extend implementing*, *Hand back, continue
  refining*, *Move to merging* — never a bare *Approve* or *Accept*. The button has 48px at least
  and wraps its words rather than cut them; where the row is too narrow for all of them (360px with
  *Talk*) the forward button takes a line of its own, the lowest thing, under the thumb. With
  nothing forward (a stuck ticket with no way recommended, a chat step with several outcomes open)
  the bar is one button, *Pick a way forward ▴*, which opens the sheet with nothing picked.
- **It is on every view of the object** — Steps, Changes, Docs, Activity, a chat step's Talk, a
  job's page — **at every width**, in the content's column on a desktop (§ Three layouts: wide adds
  columns and never reorders). The decision row under the top bar is gone, and the ticket's page
  has nothing else that moves the ticket, no list of ways in Steps, no *What next*'s button.
  **On a chat step's Talk the bar is under the reply box**, the lowest thing docked, and **it stays
  with the keyboard up**: the dock is held to the room the page has and scrolls in itself, and the
  bar is sticky at its foot, so a window 277px tall scrolls the question card and the reply box
  above the bar and never the bar out of sight (criterion 13: the reply box above the foot bar, the
  foot bar on the keyboard).
- **The forward way is chosen in one function and in this order**: a pending approval (*Approve*);
  a chat step with exactly one open outcome (*Accept*, and none preselected when there are
  several — § The Accept area); a taken-over ticket (*Hand back*); a stuck ticket that can be
  extended (*Extend*); a human state resting with exactly one transition offered (*Move*); else
  none. Most ways take **one press**: the bar's button acts when the way needs nothing typed and
  has no warning to read, and opens the sheet with the way picked when it has fields (*Extend*) or
  a warning (*Accept* while questions are open). A press carries what it was drawn on and is
  refused in words if that is no longer what waits (below).
- **The sheet** (`way-sheet`, § Sheets) is drawn from the foot of the frame over a scrim, nothing
  under it moving. It lists **every way as a choice row, the forward one first and picked**, each
  with a line on what it does and where it goes; the other states of the workflow folded under
  *Other states (N)* (a jump whose documents are missing is drawn disabled, saying what it needs); links to the ticket for what
  the queue may not take (below); the picked way's own fields — a note, which is required for
  *Send back*, *Hand back*'s and a jump's are optional, *Run again*'s and *Extend*'s room and raise, the attach
  control — and **one button named for the pick** pinned to the sheet's foot, so it is in sight
  while the person types. A pick commits nothing: a choice row selects (§ The affordance rule).
- **No new operation.** A way is a name for an event a page already handled, with the guard it
  has: `decision:decide`, `decision:accept`, and `transition`, `retry`, `extend`, `hand-back`,
  `keep-work`, `take-over` of `ForgeWeb.Operator.Actions`. A refusal is said where the person
  acted: in the sheet when it is open, else **above the bar**, which draws only that (a bar with no
  way and a refusal still has the refusal).
- **The sheet's words are a draft** that survives a reconnect (§ A reconnect is not a reload,
  drafts key `ways-forward`), and **it belongs to what waits**: when what waits is replaced —
  decided elsewhere, a newer version, another visit of the step, the ticket moved, held or taken
  over — the sheet folds and drops its note and its pick, so a new decision never arrives open
  under a finger with words written about the one before (`WayForward.key/1`). A pick the sheet
  re-draws as a different way (*Run again* after its run count moved) clears the raise the person
  had typed for the earlier one (the sheet sends the pick it was drawn on, `was`).
- **In the queue** an item that waits on an approval, on a step's Accept, on a stuck ticket or on a
  human state has the same bar — *Later*, **Other ways ▴** and the forward button — and sheet
  (`place: :queue`), and **the pass moves on in place** when the way was taken. A step's item with
  questions open keeps the question card, whose *Send* is the one primary button there. The queue
  **offers no jumps, and a transition that approves or merges is a link to the ticket there, not a
  way** (`Forge.Engine.decision_edge?/2`, refused in words if it is sent anyway): it is the
  approval's own, and an approval is decided through its pending decision. The words say how often
  what a way starts has run (*starts run 2*, *has run 3 times*). The item still leads with its way
  to **read** what it decides (*Read the presentation ›*), above the bar.
- **Amber** is the forward button and its row's edge and nothing else here (§ The affordance rule);
  *Other ways* is an outline, *Send back* outlined red.

**The chat's merge is still a neutral decision row** (`18e`, § Talk): nobody waits on it, so it has
no bar. It is the only decision row left.

**Every approve, accept and merge in the product** is then either the bar and its sheet, or that
row.

| Way | The sheet's secondary | The sheet's primary |
|---|---|---|
| A changeset approval | *Send back* (outline red), with a **required** note | *Approve and merge* or *Approve, go to X* (amber) |
| A document approval | *Send back*, with a required note | *Approve, go to X* (amber) |
| A chat step's Accept | Answer first, when questions are open | *Accept, go to X* (amber) |
| A taken-over ticket | A row for each step it may go back to | Hand back, one press |
| A stuck ticket | Run again with a note, Move, Other states | Extend (amber) when offered, else the one picked |
| A chat's merge (the row) | Cancel | Merge (outline) |

**A reject needs a note** (`18c`), and *Send back* is disabled until the note holds something other
than whitespace. The rule is the operation's and not the page's: `Engine.decide/4` refuses a
rejection whose comment is missing or blank with `{:error, :note_required}` before anything is
written, so the API, `mix forge.approve`, a chat's request and the page all meet it, and a
request that reaches the server past a disabled button is refused inside the sheet. **The note is
kept and handed on**: it is the decision's comment, Activity draws it with the rejection, and the
next job on the ticket reads it in `entered.comment` the way it reads a person's comment on a
transition (`job-prompt.md` § How the job arrived).

**What the sheet holds is the decision's it was opened on.** When the decision on screen is
replaced — decided by someone else, rejected and written again as a newer version, a later visit
of the step, new commits on the chat's branch — the sheet folds and drops its note and its pick, so
a new decision never arrives open under a finger with words written about the one before. **A
press names what it was pressed on**: Approve and Reject carry the edge and the versions the sheet
drew, and a press on an approval that is no longer what waits does nothing and is refused in words
where the person acted — in the sheet of what waits now, or, when nothing does, above the bar
(`#way-refusal`; on the queue, where the item went with what was decided, where the item stood).
It stays until the next press of the bar or the sheet, or until what waits changes; a chat's page
also draws *Dismiss* beside it (`ForgeWeb.Operator.Decision.gone/1`).

**What the sheet says of an approval or an accept**, in this order: what happens and where the
ticket goes; any warning; the ways, one row each; then, under the rows, the picked way's own panel —
what it pins or commits (the commit message read-only (§ Changes), the documents and their
versions), its fields — and the button. Cancelling is a tap on
the scrim or the handle, and nothing underneath has moved.

**A merge approval shows what it merges from.** `decisions.md` puts the documents the change was
built from, the questions answered and the cost beside the merge approval; they are under Files in
the Changes view (§ Changes) and in the approval's sheet, above the commit message. In the sheet
*built from* is one version a line, each opening the version it names where it is (§ Reading an artifact) — joined into one string it
was the one fact a reviewer could not read, cut by an ellipsis — and *spent* is left out while the
ticket has spent nothing.

**A rebase that did not merge on its own waits at the rebase state with the way forward
`review_ready` shows**: the changeset approval, Approve, and Reject with its note — and at the head
of its sheet one sentence saying why: that nobody has approved the changeset, that the last
decision on it was a rejection, or that its approval was withdrawn when the ticket was taken out of
the queue. It is read from the same record the engine read (`Forge.Engine.rebase_decision_reason/1`),
so the sentence and the refusal cannot disagree. The queue lists it as it lists any pending
approval (§ What each kind shows), now with its own bar.

**Open questions are never answerable inside the sheet.** Accepting a chat step with questions
open warns *N open questions will stay unanswered*, names them, and says what the next state
starts from; its secondary is *Answer first*, which folds the sheet and opens the question card
(`16g`). Answers never count once the step is accepted, so the sheet does not pretend they might.

### The bottom strip

`BottomStrip`: the views of the object on screen, equal-width 40px tabs, the active one on `--bg`
with a border and weight 500, a grey count bubble where a count means something. **A count of zero
is drawn muted, never hidden, so tabs never move.** At most five: the project has six views, and a
phone's strip draws all but Workflow, which the project page's details link to (six, at a phone's
width, had their labels cut and colliding). Five fit a 360px phone only drawn tighter: below 400px
the tabs' padding and gaps shrink and the label is 12px, and a tab that still cannot hold its label
cuts it at its own edge rather than drawing over the next (December 2026: the project's five, with
their counts, needed 377px at 360 and ran into each other). A segmented switch tightens the same
way, which the project's four filters with their counts need there. Every page that draws the project's strip — its
repository, a commit, its releases and its settings too — leaves Workflow out of it the same way,
and reaches it through the project page. **It only navigates**: a new
view of an object is a new tab, never a special button, and no decision is ever in it. The view
is in the URL (`?tab=changes`, by patch) so back, reload and a pushed link land on it; an unknown
view falls back to the object's default.

| Object | Views |
|---|---|
| a ticket | Steps · Changes · Docs · Activity, and Talk while it has a live or step conversation |
| a chat | Talk · Changes · Docs · Activity |
| a project, its repository and its settings | Tickets · Backlog · Merge · Chats · Proposals on a phone's strip, and Workflow too on a desktop's view tabs |
| machines | Machines · Templates · Credentials |

**A job takes the ticket's strip** (§ The job page), and a chat step the ticket's (§ The Accept
area): their own views are a segmented switch in the content, because the strip's tabs already
belong to the ticket. Each object's list is one builder: `TicketViews.strip/5`, with its counts read the
ticket's way by `strip_of/4` on a job's page and a step's conversation; `ProjectLive.strip/3`, whose
counts only the project's own page draws — its repository, a commit and its settings draw none
rather than a figure they did not read; and `WorkersLive.views/0`.

## Transient states

`20a`–`20d`. **Nothing transient takes a decision's place, and nothing transient moves the
layout.**

### Toasts

`20b`. After an action succeeds: a 372px pill floating 84–90px above the bottom, `--toast-bg`,
an icon and two lines — what happened and what it started (*Approved refinement.md v1 · planning
started*), read from the ticket after the move: *in the merge queue* where it waits its turn
there, *merged into main* where entering the state merged it, and *moved to `<state>`* only where
nothing starts — **no button, `pointer-events: none`**, so it can vanish under a finger without harm.
It fades after `--toast-life`, 4 seconds; **one at a time**, the newest replacing the last. It is
drawn from the `:info` flash. By the time it shows, the row it confirms has already gone, because
the decision was made.

### Errors stay where you acted

`20d`. **A failure is never a toast**: it needs a response, and a toast cannot hold one safely.
The error is drawn inside the drop panel or under the field the person acted from, in red, in the
server's words, with the next step as a button in that same place, and it stays until it is
closed or the cause is fixed. An error with no panel — a send that failed in a chat — is drawn
under the message it belongs to. A refusal that has a form keeps what was typed (§ A reconnect is
not a reload covers the drafts).

**The frame draws no failure at all**, so there is no `:error` flash to fall back on: a refusal
is the page's own state, drawn by `error_note` (`ForgeWeb.UI.Feedback`) where it belongs — every
refusal in place is that one component, one red at one size, and a test reads the web layer's
templates with LiveView's own tokenizer and fails on one drawn by hand: a plain element that says
it is an alert, or that is coloured danger and shows an assign whose name ends in `error` (the
sign-in page's titled refusal, `21n`, is the one other). The operator's shared events (`ForgeWeb.Operator.Actions`) leave the event refused and its words in
`:refusal`, and each place that sends one draws it for its own events (`Actions.refused/1`): the
details for re-pin, integrate, cancel and restore; the ways forward for running again and moving
on, on the ticket and in the queue; the merge queue for *Take out*; a question card's foot for its
Send. A page's own refusals sit by their button — an account's row, a machine's row, the push
switch on the queue and on You (an iPhone not on the Home Screen is told to add forge there), and End in a chat. A refusal that comes back to the sign-in
page across a redirect — a dead link, a provider that failed, a session that ran out — carries
the `:sign_in_error` flash, which only that page reads and draws under its field; a provider's own
registered refusal carries `:oidc_refusal` instead, drawn titled above its button (`21n`). Both
are the sign-in page's alone (§ Signing in).
A test reads the source and fails on any `put_flash` with `:error` under `lib/forge_web`.

### Connection state

`20a`. **Losing the connection adds no row and no button. The top bar itself changes**: a red
hatched ground, a 2px red rule along its top, the title *Not connected* beside a crossed-out
signal, and the subline counting down to the automatic retry and saying when the page last heard
anything. There is nothing to press. The bar keeps its 52px. **Everything that would send
something greys out in place**, keeping its size and position — a sender is marked as one, and
CSS greys it while the bar is red. A sender is a button with a server `phx-click` (not one
holding JS commands only), a submit button of a `phx-submit` form — inside it, or outside it and
naming it with `form=` — or anything marked `data-sends`; it is disabled where it stands and
enabled again on the way back. The state is `data-connection` on `<html>`, set by the
`Connection` hook (`assets/js/connection.js`) from
LiveView's `phx-disconnected` and `phx-connected` on the frame's top, after LiveView's own
half-second grace; the countdown is to the socket's next try, whose intervals that file gives
(250 ms, 1 s, 2 s, then every 5 s). On a desktop the header is the bar, and says *Not connected*
after the release. The page-loading bar does not run for a lost connection. When the connection returns the bar shows green briefly and
then the page's title again, and nothing has moved.

This replaces the framework's reconnect banner, and what it promises is the same as before:
§ A reconnect is not a reload says what survives the rejoin.

### The moved-button guard

**A button whose position changed in the last 500 ms ignores taps.** A row that left above it, a
panel that folded, a list that recounted: each moves what is under a finger at the moment it
lands, and a tap meant for *Later* lands on *Approve*. The guard records where every visible
button was, and a click on one that moved within the window is swallowed. It is in the client,
because only the client knows where a thing was drawn (`assets/js/moved_guard.js`). The place is
the layout's, not the screen's, so scrolling arms nothing; a button seen for the first time is not
armed, and a click from the keyboard is aimed by focus and never swallowed. The window is the
`--moved-guard` token.

### Focus

Every interactive element shows a **2px `--link` outline with a 2px offset** when focused from the
keyboard (`:focus-visible`). The handoff does not draw it and asks for it.

### Not found

`20c`. **The frame stays**, so the queue button still works. The page names what was asked for in
the app's own terms — *game#47*, *the project `game`* — gives the likeliest reasons, and offers the
two places worth going. **A project the viewer is not a member of gets exactly this page**, the
same as a project that does not exist (`identity.md` § Projects and members): the handoff's
*Not allowed* variant (*You aren't in game*) says the project exists, which is what a non-member
may not learn, so it is not built. The not-allowed wording is for `/accounts` reached by someone
who is not a node admin, the one page whose existence is not a secret. The removed `/board` and
`/tickets/:project/:number/review` land here, each saying where it went.

It is the endpoint's error page (`ForgeWeb.ErrorHTML`, the words `ForgeWeb.NotFound`), so one
page answers both an address no route matches and a row a page could not find — which a project
the viewer is not in is, by `ForgeWeb.Access`. Membership is decided first, by the same check the
pages are guarded by, and nothing inside the project is read until it says yes: a member is told
the ticket range, a non-member only that there is no such project, in the words a project that
does not exist gets. It is drawn without a socket, since nothing on it changes, so the title menu
on a desktop's header does not open there; the links all work. Signed out or not yet approved, it
is the sign-in screens' page, which says nothing about the node. `/accounts` for an account that
is not a node admin's raises `ForgeWeb.NotAllowed`, a `403` drawn the same way.

## Motion and structure

Motion is minimal and respects `prefers-reduced-motion`. **Nothing pulses and nothing is
decorative — but for the running dot** (§ Marks): a 0.5em blue dot that pulses while a job runs, because *running* is the one fact a person looks for on every screen and a still mark did not say it. It pulses only under `data-running` and its animation is `none` under `prefers-reduced-motion` (a browser test checks both). No spinner that conveys nothing, no shimmer, no animation that exists to look busy.

**Live output is allowed where a person is looking at the work.** This reverses a rule that said
otherwise — see the note below — so: a conversation streams its reply and its tool calls as they
arrive, and a ticket's running job streams its activity to the ticket's page and to its job page.
None of them auto-scrolls away from something you are reading; a view that has been scrolled up
stays there and says how much arrived beneath. Nor does a patch close what the reader opened: a
long line expanded, an edit's diff, a folded run, the plan — each `<details>` keeps its `open`
while what is around it streams (`ForgeWeb.Actions.keep_open/0`), and a stream's rows are keyed by
their event, so the row opened is still that event's when a newer one is drawn above it.

**Output that accumulates scrolls inside itself rather than growing the page.** A conversation's
messages and a job's stream are bounded panes, because a page that grows downwards moves the box
you type in further away with every reply, and puts the thing you are waiting for below the fold
you are already at.

Which end is pinned follows which end is new. A conversation arrives at the bottom, so it is
pinned there while you are there, still when you are not, and it says how many messages are
beneath. A job's stream on its Activity view is newest first and needs no pinning: what arrives
appears at the top, where the reader already is. The job page's transcript reads in order, newest
at the bottom (`21a`), and is pinned as a conversation is.

Where nobody is looking at the work, nothing streams. The queue does not rearrange itself under a
thumb (§ The queue), a list of tickets redraws a row when it changes and animates nothing, and a
finished job's stream is paged, headed by its completion state and entry count. Live is a property
of a page about *one* piece of work that the operator opened, never of a list of many.

**The stream shows what the job did, not what the harness said about itself.** Claude Code turns
every `system` message into a `notice` event, and `thinking_tokens` alone can outnumber
everything else a job produced: the page becomes a telemetry feed with the work buried in it,
which is the activity feed this section exists to refuse. Those events are recorded — the event
log is the record and nothing may quietly drop what a job did — and hidden behind a control that
says how many there are. Recorded and not drawn is the rule.

**The exception is harness telemetry nothing reads: it is not recorded.** `thinking_tokens` is a
running counter the harness ticks, not something the job did, and it was 38% of every row the
platform kept (ticket 64). The worker does not send it, the platform refuses it from any worker,
and no figure is kept in its place. The transcript file still holds every one. **A finished job's
stream is whole until its ticket is archived**: thirty days after the ticket was done or cancelled its tool calls
and notices are swept, and its stream says so (§ The job page); what a job said and what it
reported stay (`storage.md` § Retention and archiving).

**Why this used to be forbidden, and why it is not.** The rule was "no live transcript, no
streaming log, no activity feed — nothing that invites watching agents work", from `vision.md`'s
*"watching agents work is how a review budget disappears"*. That is a true observation about
**unattended** work: a feed of agents grinding through tickets is a machine for spending the
operator's attention on nothing. It was overstated into a prohibition on live output as such,
which also forbids the case where the operator is the one who asked the question and is waiting
for the answer. The distinction is who is waiting, not whether bytes move.

**It was then narrowed a second time, to "who is looking".** The first reversal still kept a
workflow job's stream recorded-only, on the grounds that a workflow job runs unattended. That is
true of the job and not of the operator who has opened its ticket: someone reading a ticket
whose job is running is deciding whether to wait, answer, or steer, and a stream that only
refreshes on reload makes them guess. What `vision.md` warns against is a surface that *invites*
watching — a feed of many agents, or one that pulls you in. A ticket nobody opens streams to
nobody, and no list or queue ever streams, so the budget the rule protected is still protected.

## Semantics that must not be lost

Getting these wrong makes the UI lie. They are acceptance criteria, not preferences.

- Approval attaches to an **exact artifact version**. Never imply "approve whatever is latest";
  the word "latest" appears nowhere in the product — bar one exception: `@latest` in a reference
  from Markdown to an artifact (§ Documents → References), which still draws a numbered address.
  There is no artifact chip without a version.
- **Approval state is shown only where approval is possible.** An artifact no transition in the
  pinned workflow lists in `approve:` is never marked waiting for approval (`◇`), because nothing
  will ever approve it and a warning the operator cannot act on is a lie about the state of the
  work. A workflow with no approvals at all therefore shows no approval marks anywhere. This is
  the same reasoning that gives presentations no approval slot, applied to the workflow rather
  than to the artifact's kind.
- **Approve, accept and merge live only in the way forward's bar and sheet** (§ The way forward),
  and a chat's merge in its row — and the queue's item, which draws the same bar. Not in the strip,
  not in the composer's row, not at the foot of a diff.
- **The queue takes an approval from its bar, with the page's own decision, and links to what it
  must not take.** An approval item leads with *Read the presentation ›* (or *Review the changeset ›*
  when the ticket has none), an outline link to the ticket's Changes view, and takes *Approve* or
  *Send back* from its bar through `ForgeWeb.Operator.Decision` and `Forge.Operator.decide`. **A way
  forward that records an approval or enters a merging state is not a choice row in the queue**, on a
  stuck ticket or one resting in a human state: it is a link to the ticket, and the queue refuses it
  in words if it is sent anyway — which is what holds when the row is drawn regardless, for a ticket
  whose pinned workflow cannot be read and so cannot say which ways decide.
- **A reject needs a note**, refused by the operation when blank, kept with the decision, drawn in
  Activity, and handed to the next job (§ The way forward).
- **Blocking and non-blocking questions are different.** One has halted a job. Only blocking ones
  are pushed to the phone; non-blocking ones sit under *Not waiting on you* at the end of the
  queue's pass, and are counted in the daily digest push apart from what is waiting
  (§ Not waiting on you).
- **`stuck` is a status, not a state.** A stuck ticket is still in its workflow state, and stuck is
  drawn on the step rather than as a step.
- **Free text is always a valid answer**, alongside any options — a real field in every question,
  never an escape hatch behind a link. Beside a chosen option it is a note on it; alone it is the
  answer.
- **The queue can be reached to its end.** One item per screen, but no tab and no filter can hide
  an item: the *All* sheet lists every one, and the pass ends somewhere definite (§ The queue).
- A **human state with outgoing transitions** waits for a person; one without is terminal and
  never enters the queue. The topology mark is the only thing distinguishing them.
- **Answering never leaves the queue.** Sending a question card's answers moves the pass to the
  next item in place; it does not open a page or navigate away. On a ticket or a chat the card
  closes and the page stays.
- **Presentations carry no approval slot at all**, so they cannot be misread as approvable.
  Experimental results are advisory and must never read as verified. **The platform gives a
  presentation no special sections either** — *How it was checked*, *Worth a look* or a reviewer's
  summary are what a project's own workflow may write in it, not slots the page parses for or
  draws.
- **A change is read file by file, and it is a file that is bounded — never the change** (ticket 117).
  *Reverses "the diff is bounded and says where": a change past 512 KB or 60 files used to be replaced by the
  `git diff` command for its range, so a reviewer of a 157-file, 649 KB change (the one that prompted this) could open none of it.*
  The file list is read without any patch (`ForgeWeb.Diff.build/3`) and is never truncated; **a row's
  own patch is read when the row is opened**, and only that file's, so the cost of a change is the
  cost of the files read and no limit on the sum of them can stop any file from opening. **The bound
  is per file**: a file whose change is more than 5,000 lines, or whose patch is over 1 MiB, is not
  drawn in place — its row says **Too large to show here · Read it whole ›** and links to the file's
  whole-file view on its Diff side, which has no limit (§ Reading a change file by file). A table
  holds at most 16 MiB of open patches; past that the earliest opened is closed. **A patch that is
  not valid UTF-8** — a latin-1 source file is diffed in full by git, and those bytes in a rendered
  page are a response body that is not UTF-8 and, through the socket, a serializer that raises in the
  transport process and takes every LiveView on the connection down — **is drawn with each run of
  bytes that is not as U+FFFD, and says so** (*This file is not UTF-8; what could not be read is
  shown as �.*) instead of being withheld: the change stays readable and the bytes never reach the
  page (`ForgeCore.Document.printable/1`). It holds wherever a change is drawn, which is a ticket's
  and a chat's Changes and a repository commit. A *path* that is not UTF-8 is made printable the same
  way (`Forge.Git.printable_path/1`), as is a commit's *subject* and *author*: `Forge.Git.log/4` and
  `history/5` replace each run of bytes that is not UTF-8 with U+FFFD at the source, so a commit another
  tool wrote in Latin-1 shows its � and never reaches a page, an event or a spec as bytes. **Renames
  are off** (`--no-renames`): a moved file is a removal and an addition, two rows each with its own
  patch, so a row's patch is the change to that path and nothing more. Dollars do not appear here
  either — the Changes view is the surface where they are most tempting and least useful.

## A reconnect is not a reload

A socket that drops while the page sits idle is not something the operator did, and it must not
cost them what a reload deliberately costs. Three cases start a form over and are meant to —
reloading, navigating away, opening the item on another device. A fourth, a dropped socket
rejoining the same page, is in none of them: the top bar says the connection went (§ Connection
state) but not what it took, so anything taken then is taken silently.

**Every box a person types into sits in a form with an `id` and a `phx-change`.** That is not a
style rule, it is the whole mechanism. On a rejoin the client copies each such form out of the
live DOM and re-pushes its change event with what was typed, before the new mount's render is
applied; a form missing either attribute is not copied, is not replayed, and is drawn empty by
that render. So the page's handler for the change holds what arrives, and the box is drawn from
what it holds — see `ForgeWeb.Operator.Drafts` for the cards and
`ForgeWeb.Operator.QuestionForm` for the question card. Two modules, deliberately: a question
card holds a structured set of answers it has to validate and send, a card holds the fields of
one form as they came off the wire, and folding the first into the second would lose the
structure for the sake of one fewer module.

What this does not reach is a reconnect the framework answers with a hard page refresh, which it
does when a push times out: there is no DOM left to copy from. That is a reload, and the three
deliberate cases' rule applies.

**Where the rule holds.** On a conversation's composer and the question card docked above it, a
document's question card, an approval's note, a proposal's comment and its type, a human state's
document, the release note, and the two screens that start something — a new ticket and a new
conversation, which is where the person who reported this said they lost work. The redesign adds
boxes, and each new one joins this list or the inventory says why not: a reject note in its panel,
the composers that start a conversation in place, project settings' one form for model and effort,
the stepper forms, a bulk decline's shared reason, and the grant sheet's form (`grant-form`, § Access).

**A stream redraws as far back as it was read.** A job's stream, its raw log, a ticket's or a
conversation's Activity and Talk are read a page at a time, so a rejoin would otherwise start them
again from the newest page. The page draws, beside the look a ticket's page sends (`look`), the job and the
oldest position each held (`#stream-reach`), the client sends it as `reach`, and mount reads that
range again in one query bounded by it. A position is taken only when its job is the page's own and
it is a whole number; anything else reads the newest page.

**An attached file survives a reconnect when it finished.** The attach box (§ Attaching files)
holds the files that finished uploading and were not yet sent in hidden fields inside the form, so
the form recovery sends them with the text that survives; one cut off midway is named for picking
again. A reload, navigating away or another device starts the form over, files included. **The hook
that holds them has never run in a browser** (§ Not built yet), so this is what it is written to do and
the suite does not show it.

A chat step's Accept form (§ The Accept area) is in this group too: its outcome pick and its open
confirm ride in the form's own fields, so the change event the client replays restores them. It
holds no text box, so `ForgeWeb.ReconnectTest`'s walk and inventory have nothing to say about it;
`chat_step_live_test.exs` replays the event against a fresh mount instead.

`ForgeWeb.ReconnectTest` holds the rule two ways: it walks those pages and fails on a box drawn
outside a form carrying both attributes, and it inventories every form in the web layer that
holds a box — including the boxes components draw rather than the form itself — so a new one
that cannot be replayed fails until somebody records why, the way
`authorization_inventory_test.exs` does for events. What neither reaches is a box drawn in no
form at all; no page draws one today, and only the walks would catch it if one appeared.

It does **not** hold yet on six forms, which that inventory is where to read: a project's
members, its secrets, its mirrors, a worker's resources, and the two log-in forms. Each carries no
`phx-change`, so each loses what was typed on a rejoin. That is a gap the inventory records rather
than one the rule excuses — and two of them are why a person settles it and not the next agent: a
secret's value or a password coming back means holding it in page state, which is a decision of its
own (`docs/design/secrets.md`). A project's default model and effort were two more, until they
became one form with one Save (§ Project settings) whose change the page holds.

**A draft the document moved under is refused once, then saved on purpose.** The box keeps what
was typed even across a reload, so a Save from it could land on top of a version somebody else
wrote while it sat there — v5 from text written against v3, with v4's work gone from what the
workflow reads. The editor sends the version its draft was written against, and the first Save
after a newer version arrives is refused whole: the refusal, under the editor, says which version
it is now and that the text is still in the box. **Saving again writes it.** The refusal is the
warning, and repeating the gesture is the decision to write over what arrived — a refusal with no
way forward would leave the operator told their text was safe and holding no gesture that could
send it, which is the same dead end as losing it. Nothing goes silently either way: the other
version is in the document and named in the refusal, and the typed text never leaves the box.

## The queue

`19a`, `18a`, `13b`–`13g`. **The queue is home**: `/`, the only top level with no queue button,
its title the switch `Queue ▾`, its subline the place in the pass — *1 of 4 · 5 decisions*, the
decisions being the queue button's count less what this pass decided (§ What the queue counts).

**One item per screen, oldest first.** An item is **one interruption, not one question**: one job,
stopped, against one artifact version, carrying N questions; one approval; one stuck ticket; one
chat waiting on its reader; one job's request for access. A job that stops inside a document typically stops with several
questions, and one screen per question would turn three decisions into twenty items with
identical timestamps.

Each item is drawn in the same order: an eyebrow naming its kind and where it is (*approval ·
review → merging*) with its waiting time on the right; **the queue sentence**, saying what is asked
(*Sound toggle in settings is ready to merge.*); **the context card** — the ticket's number and
title, its type, its workflow track with the current step in amber (a queue item waits on you), and its facts (state and visit,
jobs and usage in windows, when it was admitted); **the ticket's past** (below), on every item that
has a ticket; what is particular to the kind (below); and at the foot **Later** and the item's way
on. The past is part of the item at every width, a phone included, and never only in the wide
screen's side column. **On a phone the context card is one line** — the
ticket's number, its title and `›` — because the track and the facts are one tap away and every
line above the question card is a line of the content it covers.

**Later opens a menu above itself** (ticket 106, `workbench` 1A): its first choice, **Skip for this
pass**, sends the item to the end of the pass. Nothing is lost by it and nothing is recorded: the pass
is the page's, and reloading starts a new one in the queue's order. What was left for later is not
met again on the way — it waits at the end, under *Back to it* — so the pass ends however often it
is pressed. The rest of the menu is the snooze (§ Snoozing), which is kept by forge and is the
person's alone.

**Deciding an item moves the pass on, in place.** A question card's Send, a way forward's dock
button: each sends, and the next item is drawn without a navigation. A decided item stays in the
*All* sheet, dimmed with `✓`, for the rest of the pass. A refused send is not a decision: the item
stays, with the refusal in words.

**The queue does not rearrange itself under a thumb.** An item that arrives while a person is in
the pass joins its end; one that stops waiting while drawn — answered on another device, approved
from the ticket — stays drawn, saying so, until the person moves on, and what it offers is refused
in words if sent. At the end of the pass, the first item to arrive is drawn.

### What each kind shows

- **A proposal** (ticket 127, option QA; `ticket-proposals.md` § Where it surfaces), one item per
  proposal for every member of its project. Top to bottom: the eyebrow *Proposal · i of n · age*; where
  it came from (*From ticket #42 · Act 4 rework · reviewing*, or the conversation by its opening); the
  title; the agent's **what-and-why paragraph in full at reading size**; what it suggested (type,
  priority, dependencies); and *Read all of it ›*, an in-place disclosure drawn by the Proposals
  reader's renderer so the decision stays on the item. At its **sticky foot**: **Milestone**,
  **Priority** and **Type** (Type only on a project with types), each preset to the suggestion where it
  is valid here and otherwise to none, normal and nothing chosen; the suggested dependencies with
  *change*; **Decline**, which opens an optional reason box above the foot's buttons (they become
  *Cancel* and *Decline*); and **◆ Put on hold** as the face of a split button whose menu holds **Start
  now**. A type that must be chosen disables both with the reason; a dependency not yet done disables
  Start now alone, with the reason. **On a desktop the item is as wide as the queue's reading
  column**, its fields never stretched across the screen. The form's values are drafts and survive a
  reconnect. **An unreadable proposal** shows its text as written and offers only Decline. Words from
  an agent are text, never markup.
- **A schedule that failed or switched itself off** (`docs/design/schedules.md` § Alerts) is an item
  of its own with no ticket: the eyebrow *schedule failed* or *schedule switched off*, a sentence
  naming the schedule and why (*Schedule weekly-cleanup could not admit its ticket: its workflow
  does not parse…*), **Dismiss** (any member's, which clears the item and leaves the problem on the
  schedule), and *Open the schedule ›* to its row on the Workflow view. Words from a file are text.
- **Every item about a ticket** shows **the ticket's past**, between the context card and what is
  particular to the kind: one line per step it has been in, in the order it first reached them —
  *implementing · 4 runs · last converged* — then, when a loop has fired, the loops. An agent step
  counts its agent jobs (a retry is a run, a job that waited for answers and resumed is one), a
  command step its batches (commands an agent invokes are not runs of that step), a conversation
  step its conversations — each drawn as a run — and a human step the times the ticket arrived,
  drawn as visits, and an update step likewise, with what its latest visit did (*refresh · 2 visits ·
  last moved forward to abc1234*); it does not open, having no run. A step the ticket is in whose job
  never started reads *not run yet*. A step that stuck the ticket is an ordinary stuck item whose
  reason says it in words, with the conflicting paths (*bringing the branch up to date with main
  conflicted in a.ex, b.ex, c.ex and 2 more*).
  Steps and runs are read from what ran, so a step the pinned workflow no longer declares is still
  listed; a loop is every transition with a `max` that has fired, as rounds of its limit
  (*reviewing → implementing on issues_found · 5 of 5*), counted by `Forge.Engine.rounds/1` — the
  count `max` is decided on, so a person's move reads past the limit (*6 of 5*) and is not clamped;
  an edge the pin no longer declares shows its count with no limit, and with no readable pin no
  edge is declared, so every fired one does. The reroute a merge conflict takes is not a loop and is
  never listed. With no loop fired the list is left out. **A step's
  line opens in place, one at a time**, to its latest run and a link to that job: an agent step's
  closing words, a command step's batch with each command's exit status, a conversation step's last
  reply. A human step does not open, nor does a step that never ran, nor on a stuck item the current
  step, whose latest run is the last attempt below. The open line survives a patch and a rejoin
  (§ A reconnect is not a reload); a reload or moving to another item folds it. Items with no
  ticket show none of this.
- **An approval** (`18a`) shows enough to know what you are walking into: the changeset's size,
  files and check, and **the commit message it will write**, under *The commit it will make* — or, for a
  document approval, every document it pins, rendered (§ Documents) under its name and version in
  a box that scrolls inside itself, so one long plan does not push the rest below the fold. Its way
  on is **Read the presentation ›** when the ticket has one (Changes, opened on the presentation) and
  **Review the changeset ›** when it has none — or, for a document approval, *Review `<document>`
  v`<n>` ›* to Docs (*Review `<n>` versions ›* when it pins several, or none has a version yet) — an
  outline link to the view where it is read, and **its bar approves or sends back from here** (§ The
  way forward). There is no
  *Reviewer said* block: what a reviewer wrote is the presentation's, and the platform gives a
  presentation no slots (§ Semantics that must not be lost).
- **A ticket with pages** links each one — *Open `<page>` ›* — from its item, after the ways on that
  the kind already has, and a human state that names a page to open (`opens`, `workflow-grammar-v1.md`
  § Semantics) leads with *Open `<name>` ›* **first in the item's dock**: a link (`<a>`) and not a
  decision, so the state's decisions stay where they are and the count does not change. Until the
  page has a version the action is drawn and says *no version yet*. A decision panel that pins the
  ticket's documents lists its pages the same way (`#way-pages`), as links.
- **Questions** (`13b`) show what the agent said when it stopped with the passage that asked
  highlighted, **before** the context card — it is what the questions are about, and under the card
  it was beneath the split pane on a phone — with **Read `<document>` v`<n>` ›** beside *The whole
  job ›* at every width, and the questions in the question card, in the split pane (§ The question
  card). On a phone a passage longer than four lines is clamped with *more* at
  its end, and the split pane starts at no more than 45 % of the screen, its choice rows scrolling
  inside it.
- **Accounts waiting on a node admin** are one item, the oldest's age its own: the sentence counts
  them, and its way on is *Review the accounts ›*. Nothing is decided in the queue for it.
- **A stuck ticket** (`13c`) says **why, in words**, beside the engine's outcome: its sentence is
  `<title> is stuck: <reason>.`, the reason from the ticket's latest `ticket.stuck` — a failed job,
  a `max` that ran out (*the reviewing → implementing loop on issues_found ran out (5 of 5)*), an
  outcome no edge matches, a rejected approval. Then its past (above), and the last attempt by the
  step's kind: an agent's outcome, turns, duration, error excerpt and closing words; a command
  step's last batch, each command with its exit status and, for a failed one, the end of its log as
  § Steps draws it; a conversation step's last reply; nothing for a human step. It never says
  *No job ran* for a step whose commands ran. The step's budget is drawn in turns **and** tokens.
  Then **the way forward's bar** (§ The way forward): *Later*, **Other ways ▴** and the forward
  button — *Extend `<state>`* when the job ran out of budget, else *Pick a way forward ▴* — and in
  its sheet **the ways as choice rows**, each transition the person may take and *Run `<state>`
  again* where the state can be, **each saying what taking it starts** (a run of the target step,
  a conversation, a wait for a person) and how often that step has already run, *Retry* saying
  which run it would be; one button named for the pick, disabled until one is. **A way that records an approval or enters a merging state is not a row**:
  it is the way-on link below, and the queue refuses it in words if it is sent anyway. The push
  carries the reason after the title. The first ticket stuck on an exhausted `max` read only *needs
  a way forward*, which is true of every stuck ticket and says nothing about this one.
  **A ticket stopped because the branch moved during a job** (`outside-work.md` § A job's push) is an
  ordinary stuck item whose reason says so, and it adds to the past what arrived: the commits that
  came while the job ran (short id and subject, at most twenty; the rest are not counted), who pushed them
  when the git door recorded it, and **where the job's work is kept** as a line to copy,
  `git fetch <url> refs/forge/kept/<job>`, with no token in it. Its three ways out sit with the
  rows, none preselected: **Run `<state>` again** on the new commits (the kept work stays kept),
  **Take over** (the ticket becomes held by the person, to combine both by hand) and **Keep the
  job's work**, which merges it onto the new commits and carries on as the job's own outcome
  would have. A merge that clashes is refused in place naming the paths, and the other two stay.
  The ticket page's stuck item says the same, in the same words.
  **A ticket stuck because a job needs Windows** says so in the same place and names the fix, in the
  words of § A job waiting for a machine (*needs a Windows machine, and none serves this project: a machine's
  owner can assign one on Machines*), in the queue and on the ticket's timeline.
  **A job that ran out of budget offers two more words** in the same sheet, *Extend `<state>`*
  above *Run `<state>` again* — the same two forms as on the ticket page, with what was typed kept
  per ticket across a reconnect (`ways-forward`).
- **A ticket resting in a human state** (`review`) has the same bar and sheet as a stuck one. When a
  way merges, the item shows what an approval of a change shows — the changeset's size and files
  and the commit message the merge will write — and its way on is **Read the presentation ›**, or
  **Review the changeset ›** when there is none.
- **An access request** (ticket 109, § Access) is an item for **every member of the job's project**
  and pushes as a blocking question does; *Later* and the snooze apply to it as to any item (its
  reference is the request's own, `Forge.Queue`'s). Its eyebrow is *access asked · `<state>` #`<attempt>`*
  with its waiting time; its sentence says what it asks in words (*The job asks to read sundive and
  write its documents.*); then *Why, in the agent's words* with the reason, **as text and never
  markup**, clamped to four lines on a phone with *more*; *The whole job ›*; **What it asks for**,
  in the token list's own words (*Reaches game, sundive · Write: documents · Read: tickets, pages,
  build copies, milestones, schedules · Git: read every branch*) with a line on what the job holds
  now; then the ticket's context card and its past, as every item about a ticket has. **Its dock is
  a field for a word to the job above *Later · Refuse · ◆ Review and grant***: *Refuse* decides the
  item and sends the word as its comment, and *Review and grant* opens the grant sheet. A request
  decided elsewhere while it is drawn stays drawn saying so, and what it offers is refused in words
  if sent. **A chat's open request** is an item of its chat (below, and § Access), shown in place of
  the reply as its questions are.
- **A conversation waiting on its reader** is one whose agent's turn has ended with the person not
  having spoken since (`Forge.Conversations.waiting?/1`): words the agent says mid-turn, before the
  command it runs next, are the conversation working and make no item, count nothing and mark no
  ticket as waiting — it becomes one when the turn ends, which is when it starts waiting, so its age
  runs from there. The ticket's page, the project's Tickets list and the conversation's own page
  ask the same rule. It shows its whole last reply, clamped to four lines on a
  phone with *more* as the agent's passage is — or, when the reply asked questions, the question
  card in its place, since those questions are what the item asks and the reply drawn beside them
  would say them twice; *Open the chat ›* leads to the whole of it. When the conversation is a ticket's step, each document the step
  produces that has a version is linked at its latest.

### The question card

`2a`–`2d`, `13b`. A document's questions are **one form with one Send**, wherever they are drawn —
a queue item, a ticket, a conversation's dock. Answering one question locks its answer in; nothing
is sent until Send. The reason is the agent's: a job that stopped with three questions resumed on
the first answer that closed the last blocking one, and read whichever answers had landed by then
— so a person answering in order was racing the resume. One Send makes the answers arrive together
(`job-prompt.md` § Answering a document's questions at once).

**It sits in a split pane** under the content it is about: a 16px handle above it, the card sized
to fit what it holds up to a limit the person sets by dragging, so the context above can still be
read or dragged away. Tapping the handle folds the card to its tabs and Send (`2c`). **The card never
takes the composer's place**: the `.SplitPane` hook also caps it at what the scroller can hold beside
the rest of the dock with a line of the content still showing, and measures again whenever the
scroller is resized — the keyboard, a turn of the phone. **The limit is
kept per device**, in the browser's storage: no part of this redesign asked for it to follow a
person, and a limit that suits a phone does not suit a monitor. On a desktop the split is vertical
at every width and an option is a 34px row (`2d`).
  **A step's conversation with nothing open to answer** has the Accept's bar and sheet, as on the
  conversation's own page; with questions open it keeps the card.
- **One tab per question**, in document order, the order the agent wrote them in. Blocking ones are
  required; non-blocking ones are optional, carry their assumption and an `optional` tag, and are
  in the same card rather than only under *Not waiting on you*, because they were asked in the same
  breath. A version with no blocking question keeps its card under Steps on the ticket, and its
  lines in the queue's *Not waiting on you* (§ Not waiting on you). A tab is marked `●` once its
  answer is locked in, `○` before; a card of one question draws no tabs. The card opens on the
  first question with nothing locked in, and the one last touched stays shown, so locking an answer
  in never moves the card under the thumb. Every question is in the form whichever tab shows, so
  Send carries them all.
- **An option is a choice row**: its headline, the sentence beneath it, and a radio. The
  recommended one wears an outlined `recommended` tag and **starts chosen**, so accepting every
  recommendation is one tap on Send.
- **Free text beside the options**: *add a note, or answer in your own words*. With an option
  chosen it is a note on that option; with none it is the answer. A question with a chosen option
  offers *Clear choice*, so an answer in your own words is reachable when a recommendation started
  chosen. It grows to six lines, and **Enter in it is a new line** at every pointer: only Send
  sends (§ The affordance rule).
- **Send is disabled until the card can be sent** — every blocking question locked, and in a chat
  every question, since a chat reads each as blocking — and names what it will send,
  `Send 3 answers`. Beside it, while it is disabled, one line says what is left:
  `1 blocking question left`, or `1 question left` where every question in the card is required
  and the word would tell nothing apart.
- **The page holds the draft, and only the page.** Reloading, navigating away or opening the item
  on another device starts from the recommendations again. Nobody else ever sees a half-answered
  card, and there is no draft to expire. A dropped socket is not one of those three and does not
  start it over: the card is a form with an `id` and a `phx-change`, so the client gives the draft
  back on the rejoin (§ A reconnect is not a reload).
- **A stale card sends nothing.** When the document has a newer version, or another person answered
  one of its questions, Send is refused whole and the card says so; it redraws with the current
  questions.

### The end of the pass, and *All*

**The pass ends somewhere definite** (`13d`): what was decided in it, what was left for later with
a way back to it — each a row as the *All* sheet draws it, which leads back to the item — then
**Snoozed** (below) and the three quiet groups, **Open tickets**, **Not waiting on you** and **On hold**, which count towards nothing. When
nothing is left, an eyebrow in `--success`, *End of queue*, and a sentence phrased as completion —
*Nothing needs you. Work continues without you.* — head it; the same block, alone, is the empty
queue. **When only snoozed items are left** it is the empty queue's: *End of queue* in `--success` and
*Nothing needs you now. 2 snoozed, the first back at 18:00.* (*…2 snoozed until you bring them back.*
when none has a time), then the Snoozed group. **When items were left for later it does not say done**: the eyebrow is neutral, *End of
the pass*, and the sentence counts them, *4 left for later.* Every other empty state names what
would fill it rather than announcing absence. **Open tickets** is one list, with no halves and no
sentence per half: every open ticket of the viewer's projects that is not on hold and has nothing
waiting on a person, newest change first, each drawn as the project's Tickets list draws an open
ticket (§ A job waiting for a machine). **On hold** is last, after the other two — the person parked
these, so they come after running tickets and assumptions — and holds every open ticket of the
viewer's projects that is on hold **and has at least one decision waiting** (§ What the queue
counts): a held ticket with nothing waiting, a parked idea, is in no group of the queue. One row per
ticket, newest change first, with no cap, each the Tickets list's row as *Open tickets* draws it,
except that its latest line names everything that waits, in the words of the *All* sheet's kicker
(*approval*, *2 blocking questions*, *review ready*, *stuck*, *conversation*) joined by ` · `. Never
amber, with no count and no mark; the row leads to the ticket's page, where the decision is made.
It is `Forge.Queue.held/1`, absent rather than empty. **Snoozed** is the first of the quiet groups, after the
*left for later* rows and before *Not waiting on you* (`workbench` 2A): an eyebrow *Snoozed*, a sentence (*2 snoozed. Each comes back on its own; nothing
counts them until then.*), then one row per item, oldest first — the kind in the kicker with
*back 18:00* (*back Wed 08:00* when not today, *until you bring it back*) where the age goes, the
title cut with an ellipsis, the ticket and step. The row opens the item in the pass, drawn with a neutral band saying
it is snoozed and without joining the pass's order; **Bring back** is a button beside the row, never inside it
(§ The affordance rule), ends the snooze at once and the item joins the end of the pass. Not amber,
no count bubble, counted nowhere, absent rather than empty. **Where the three groups are drawn depends on the width**:
below 1440px, on a phone and a portrait desktop (by width alone: a landscape window narrower than 1440px draws these too), they are drawn once, after the end of the pass,
under its sentence in the item's column, and only when no item is on screen; from 1440px
(landscape) they stay in the left column under the decisions. The *All* sheet links to each —
*Snoozed · N*, *Open tickets · N*, *Not waiting on you · N* and *On hold · N*, in that order, leaving out one whose N is 0.
On a wide screen Snoozed is in the left column with the others, by the rule they follow.

**All N**, the top bar's right end on a phone (where another page links to its parent, which the
queue has none of), opens the whole queue as a sheet (`13e`), so the end is in reach at a glance: every item
in the pass's order, each with its kind, age, title, ticket and step, decided ones dimmed with `✓`,
then a link to each of the three quiet groups. Tapping a row jumps the pass to it. **A row's kicker is the kind
alone** — *2 blocking questions*, *approval* — with its age right-aligned and never wrapped; where
the item is, the document and its version or the transition, is the row's latest line, said once.

**On a wide screen** (`13f`) the whole queue is the left column, always visible so the end is in
view, each row the kind and age, the title, the ticket number with its workflow track and step,
and the latest event in warning when something failed; the item is in the middle at reading width;
the ticket's context is the right column — its track, what happened in order since the person last
looked, and the documents in play. **On a portrait screen** (`13g`) the ticket's context is a band
above the item and the queue keeps its column. *Notify me*, which subscribes this browser to push,
is in the queue's header on a desktop and on the You page everywhere.

**Since you last looked.** The context the queue and the ticket draw names what happened on the
ticket since this person last opened it — the events after their previous look, the newest eight,
in words (a transition, a stick and its reason, a decision, a document written, what was said and
by whom, a job ending), never the job's harness stream. On a phone the queue draws the context
card alone, as `13b` does; from 768px it adds this list and the documents in play.
A look is recorded per person and ticket when the ticket's page is opened, after the membership
check, and the previous one is what is compared against; another person's look never moves mine.
**A socket rejoining the same page records none** (§ A reconnect is not a reload): a rejoin is a
connected mount like the first, and recording it would make the look the first mount recorded,
seconds earlier, the previous one — every mark gone after a phone slept for thirty seconds. So the
page carries the look it was opened with (`#ticket-look`, drawn only by a connected render), the
socket sends it back when it joins, and a mount that receives it for its own ticket draws from it
and writes nothing. A dead render carries none, nor does another page, so a new visit records one.

### What the queue counts

**A ticket on hold never appears in the queue for being on hold, and no push is sent for holding
one.** It is never in the Open tickets group or the project summaries' count of running work (the Tickets list's *Running* shows it only while a run it started is finishing, § Tickets). **Nor
are its decisions items.** A blocking question, a pending approval, a stuck flag, a rest in a human
state and its step's conversation (a reply waiting or a lost one) are what the ticket would
wait on were it not held, and the person parked it: none is in the pass, in any count — the queue
button, the subline, the projects page, the JSON API, the CLI, the digest — or in a push, **neither
while the ticket is held nor when it is released**, so a decision that arose while it was held is
never pushed (the person releasing it knows; one that starts waiting after the release pushes as
usual). They are listed instead in **On hold**, below the pass, and drawn on the ticket's own page as
ever, where they can still be made without releasing it. Released, they are items again at once. Two
things stay as they were: an ordinary conversation a person opened about the ticket is not the
ticket's decision and is an item, and a non-blocking question stays in *Not waiting on you*. A
ticket admitted on hold and never started has no decision to list (`Forge.Queue.for_ticket/1`);
`Forge.Queue.held/1` is what lists the others.

**A proposal item counts like any waiting item** — the queue button, the subline, the projects page, the JSON API, the CLI and the digest (whose *proposed* then counts only the open proposals that are not items) — **for every member of its project, until anyone decides it**, whether or not the ticket it came from is on hold, done or cancelled.

**A snoozed item is counted in none of the places the queue is counted for the person who snoozed it** (§ Snoozing):
the count is the number of items the pass draws, and a snoozed item is drawn in *Snoozed*, not in the pass. The title
menu's *Accounts N* is not one of them: it is the number of people awaiting approval on the node, which a snooze of the
accounts item does not change. **The queue button's count is the number of items the queue page draws** for the viewer: questions
grouped per document version, approvals, stuck tickets, conversations waiting on their reader,
schedules that failed or switched themselves off — and
not assumptions, not an open ticket drawn in **Open tickets**, not a ticket drawn in **On hold**. **For a node admin it also counts accounts waiting
for approval** (`12i`): an account waiting on an admin is a decision, and without it in the count
nobody would know to look. **The queue lists them where the count says they are**: one item,
*2 accounts wait to be approved.*, whose way on is *Review the accounts ›* to Accounts, where each
is decided — a count with nothing in the pass to show for it was the worst of both. The count is scoped
by membership like the page. **The queue's subline counts the same way** — one decision per item,
a document's questions one, plus the accounts — so its *N decisions* and the title menu's never
disagree. On the queue page they are one count, not two that agree: the page hears changes only
through the frame, which reloads it and takes the button's figure from the page's own read
(`ForgeWeb.Frame.follow/3`), so a ticket change reads the queue once.

### Snoozing

**Snoozing is "not now" about an item, for me alone** (ticket 106). Later's menu (and the ticket's
details, § The details) offers: **1 hour**, **4 hours**, **this evening** (18:00, offered only while
it is before 18:00), **tomorrow** (08:00 the next day), **until I bring it back**, and **Pick a
time…** (a date and time). The device reads the named times — forge keeps no time zone for anyone —
and sends one fixed moment, which the server checks is a real moment in the future and stores in UTC;
a picked time that is not is refused in words in the menu and nothing is saved. There is no upper
limit. The menu lists, in order, *Skip for this pass* (*back at the end of this pass*), a divider
*Snooze until*, the times each with the clock time it ends at in mono on the right, and *Pick a
time…*. **The choice last made for that item is first among the times, tagged *last time*** (for a
picked time the tag is on *Pick a time…*, not on a moment); a last choice of *this evening* after
18:00 tags nothing. The menu folds on a tap outside or Escape and changes nothing; on a short phone
it scrolls inside itself, **at most 60 % of the screen tall** (it was 70 until the way forward's bar made an approval's dock taller, which put the menu's first row under the top bar on a 375×667 phone). A reconnect keeps a date and time picked and not sent; a reload folds it
(§ A reconnect is not a reload). **Later is as tall as the dock's other buttons** (the same 48px `lg` outline as *Review the changeset* and the dock's other buttons; a shorter one beside them read as a lesser, different control). **The menu is not a form**: Later sits in the card of questions, which
is one, and a browser keeps no form inside a form. Its rows are the submit buttons, by `form=`, of a
form drawn beside the dock (`Snooze.form/1`), which carries the item, the moment the device writes
and the events.

**What is snoozed is one wait, named by a reference the server builds** (`Forge.Queue`, the `ref` of
every item): a document version's questions, an approval or a stuck or review rest *at the moment it
began* (the ticket's latest state-moving event, so a hold, a release, a usage tick or a retitle never
changes it), a conversation's waiting reply, an access request, a schedule's alert, a proposal (`proposal:<artifact>:<unix since>`; a reopen is a new wait), the node admin's accounts item. **On a proposal, where more than one waits, the menu also offers every choice for *all N proposals in your queue*** (*Skip them for this pass* among them): the proposals in the viewer's own queue at that moment, in every project they are in, one decided meanwhile passed over; a proposal that arrives afterwards is an item and pushes as usual. A proposal's snooze, like a schedule alert's, logs no Activity line: it is not its ticket's decision. The
person's own queue resolves the reference, so another project's item, one that stopped waiting and a
held one are all refused with the same words, *It is no longer waiting on you.* Nobody snoozes or
brings back for someone else, a node admin included, and no job, token, MCP call or CLI does either:
the operations are `Forge.Operator`'s for a signed-in user alone and there is no API for them. **The person is read again
at the act**, not taken from the page's mount, so a suspension or a demotion since the page drew is a refusal, and a
demoted node admin's page cannot write the accounts snooze. A Bring back that ends nothing — another device
ended the snooze a moment before — is refused with *It is not snoozed any more.* and logs no Activity line.

**What a snooze hides, for the snoozer only:** the pass and the *All* sheet's rows, the queue
button's count and the subline, the waiting counts on the Projects page and the project page's
subline, the app icon's badge (`/push/waiting` `count` and `tags`, so a notification about it is
tidied the next time forge is opened or a push arrives) and the daily digest. **What it leaves
alone:** the ticket page's foot bar and sheet and question card (the item can still be
decided there), the project's Tickets list and its counts, a conversation's own page, and every
read that is not the person's pass (`Queue.items/0`, the CLI, and the JSON API's queue, which reads `Queue.waiting_on/1`). **Another member's queue, count,
badge and pushes are as they were.**

**A hold outranks a snooze.** A held ticket's items are listed under *On hold* as ever and are not
items to snooze, and the ticket page draws the hold's band and never the snooze's, even when a conversation
about it stays snoozed. Being put on hold is not an item stopping waiting: the snooze's time keeps running
and one released while still snoozed stays snoozed until its time.

**A snooze ends** at its time, when the person brings it back, or when the item stops waiting
(decided by anyone, anywhere, or the person losing access to the project). What starts waiting later
on the same ticket is a new item with a new reference and is not snoozed; the accounts item, which
grows, stays snoozed when another account starts waiting and ends at none waiting. *Until I bring it
back* ends only the last two ways. Reaching a project again revives nothing. **Nothing is pushed
when one starts or ends.** An ended snooze's item is back in the queue, the count and the badge at
once, with its own age and in its own place; a person in the middle of a pass meets it at the end
of the pass, within a minute, as anything that arrives mid-pass is met. A daily sweep deletes the
rows of items that stopped waiting, **keeping a held ticket's while the ticket is open** (a cancelled one waits on
nobody, and keeps its hold); correctness never depends on it, because a stale reference
never matches again.

**It is recorded in Activity** (§ Activity): *Manu snoozed the approval in their queue until Wed 17:00 UTC*
(the time is drawn in UTC and not as the clock time the menu showed, because forge keeps no time zone for
anyone; *within six days* it is a weekday and the time, beyond that a date) and *Manu brought back the approval*, one line per item, on the ticket's Activity or a conversation's;
nothing when it ends by itself or because the item stopped waiting, and nothing for a schedule's
alert or the accounts item, which have no Activity. It is never a push, never in the digest and
never in *Since you last looked*.

**What is kept:** whose snooze, which item, until when (or until brought back), and the last choice
for that item. Nothing else about it is shown, logged or uploaded.

**Not verified here:** the device's clock and its native date and time field on a real phone, and *this
evening* across a daylight-saving change.

### Not waiting on you

A non-blocking question is an assumption an agent stated and carried on from, so it is not a
decision and does not get a decision's shape. `Forge.Queue` serves it as its own kind,
`:assumption`, so that no reader — the page, the JSON API, the CLI, the digest push — can count it
as a blocking question by accident; the page draws it at the end of the pass:

- **Prose, not items.** An eyebrow, one sentence saying how many assumptions were stated and that
  work continued, then one line each: the question, what was assumed, and the ticket and age as
  identifiers. No mark, no choice rows, no amber — nothing in it is waiting on a human.
- **Only an assumption asked on its own.** One asked in the same document as a blocking question
  is in that document's question card, optional, and not here as well — a second place to answer
  it would be a second answer (§ The question card). `Forge.Queue` still serves it as an
  `:assumption`; which surface draws it where is the page's arrangement.
- **Each line navigates to its ticket**, where the question is answered. A navigation target never
  encloses a control that commits (§ The affordance rule), so this group offers no answer of its
  own rather than a second place to give one.
- **It counts towards nothing.** Not the subline, not the queue button: a number that answering
  nothing ever lowers is not a count of what is waiting.
- **Answering one changes no job's flow.** Its answer joins `answers.md` for whichever job runs
  next on the ticket; a waiting job resumes only once no *blocking* question is open, and a
  non-blocking answer closes none (`job-prompt.md` § Non-blocking questions).

### Push follows the queue

Anything that starts waiting on a human pushes to the phones of the people in its project — a
blocking question, an approval, a stuck ticket, a ticket ready for review, a conversation's reply,
a schedule that failed or switched itself off, **a new proposal** —
and links to the object: a ticket's URL, which opens on the view holding what waits (§ The ticket),
a conversation's Talk, a schedule's row on the Workflow view, and a proposal's own item (`/?item=proposal-<id>`; its text names the project, where it came from and the title, **never the paragraph or the body**). An assumption, which waits on nobody, is digested. **A ticket on hold pushes nothing, and neither
does its release**: what waits on it is taken as seen while it is held and at the release, so a
decision that arose while it was held is never pushed, and one that starts waiting after the release
pushes as usual (`Forge.Push.Watch`). The rule is
`Queue.waiting?/1`, not a list kept beside it, so a queue kind added later pushes or does not for
the same reason.

Each push carries the recipient's own `badge` — their `Queue.count/1` when it is sent, not a figure
for the project — and item pushes carry `item: true` and their tag, so the device can set the badge
and tidy the notifications that no longer apply (§ The installed app). **Nothing is pushed when a snooze
starts or ends** (§ Snoozing), and an item that starts waiting on a ticket where another is snoozed pushes as it does today. **Nothing is pushed when an
item stops waiting**: an iPhone revokes a subscription after three pushes that show no
notification, Chrome shows one of its own when a push shows none, and a replacing push would leave an
entry per answer. Stale notifications are closed on the next push and the next opening instead.

## A job waiting for a machine

A pending job the scheduler could not place says why, in one sentence, where the job is looked at:
under its row in the ticket's Steps, and on a pending conversation's page where the reply will
appear. The sentence is the scheduler's (`provisioning.md` § The gate), in the product's voice —
*Waiting for room: …*, *Waiting for a template: …* — and it is language, so it is sans at body size,
never mono. **A sentence that sends the operator somewhere sends them where the reason is.** A
provider that refused to make a machine left its words on the worker row, so that sentence names the
machines page; a template the platform would not spend from — its provider credential is another
user's, or another provider's — or would not make a machine from, because its image speaks a worker
protocol this platform does not accept, made no worker row, and its words are on the template, so
those name the templates view. Both show the viewer's own rows only, so each sentence names whose
page: the template owner's, who may not be the person reading it. **A job waiting for a worker
image** being built in the provider account of whoever owns its template says so and names that
owner's templates page (its Credentials view, where the build is drawn); a release whose image is not published or not
public says that and names no page, because nothing on the node fixes it. Both are quiet, like every
wait: nobody has a decision to make. It is drawn only while the job is
pending, and only the latest reason since the job last started — under its row in Steps and, in the same
words, in place of the agent's words on the *Now* card (§ Steps); every change stays in the job's own
event stream, where it is a line like any other.

**A job that needs Windows says so, and what to do** (ticket 101, `worker-windows.md`). Five of its
reasons are not waits at all and stick the ticket (§ The queue): *needs a Windows machine, and none
serves this project: a machine's owner can assign one on Machines*; *needs Codex on Windows, and Windows machines
run only Claude Code: choose Claude Code for this state*; *needs a Windows machine that takes this kind of
job, and the ones serving this project take other kinds: their owner can change what they accept on
Machines*; *needs a Windows machine with a newer worker, and the ones serving this project run an older
one: update it by hand with this platform's Windows build*; and *needs a Windows machine big enough for it,
and the one serving this project offers less: its owner can change what it offers on Machines* (the
one serving it, or *the ones*, with several). A **chat step** — a workflow state that is a chat, whose
ticket is not its to stick — waits with the same words instead of sticking, under a code `no_windows_<why>` (`none`, `codex`, `kind`,
`protocol`, `too_small`). The real waits are quiet and say who it is waiting
for: *Waiting for a Windows machine: the one serving this project is busy.*, ending *is not connected.* when
none is connected, and *takes no job until its tools are fixed.* when what the one that serves it
reported fails its minimums (`worker-windows.md` § Prerequisites and their minimums); with several
machines, *the ones serving this project are busy*. The capital and the full stop follow the sentences
around them and are a deliberate, minor departure from the words the person confirmed (*waiting for a
Windows machine: the one serving this project is busy*). Each has a `job.waiting` code of its own
(`windows_busy`, `windows_not_connected` and `windows_tools`, each with a `_many` form for several
machines), recorded once per reason like every wait.

**A command waiting for its ticket's warm machine says so, on the Tickets and queue row too.** It is
the one wait whose sentence replaces *waiting for a machine* there: while the ticket's live job is
pending on the `warm` wait, the row's latest line is *Waiting for the machine that holds this
ticket's warm build: up to two minutes, then any machine with room.* Every other wait keeps the
row's *waiting for a machine*, because only this one resolves itself within a known time.

**It is not amber**, even when the answer is a template nobody has assigned. Amber is the queue's
mark for a human decision, and neither a job running nor a job not yet on a machine is that: the
queue draws a ticket resting on either quietly, in **Open tickets** — the same shape § Not waiting
on you gives an assumption, counted towards nothing and never pushed. The group is **every open
ticket that is not on hold and has no queue item waiting on a person**, and each is drawn as the
project's Tickets list draws it (§ Tickets): the three-line row, with the ticket's number *and its
project* (`forge#53`) and a link into that project, the compact workflow track with the current
step marked, the state, what it is doing with its age (*running 4m*, *queued 2/5*, *paused ·
spend*, *waiting for a machine*), and the agent's latest line as escaped text. **Its usage is
always shown** when there is one, where the phone's project row shows it only past half of its
allowance. It is one list, newest change first, every ticket listed with no cap and no *N more*,
and absent rather than empty when there is nothing to show. A stuck ticket, a question, an approval,
a ticket resting in a human state and a conversation waiting on its reader are items above, not
here, and a ticket on hold is never in either: one with a decision waiting is in **On hold** (§ The end
of the pass, and *All*). It is
`Forge.Queue.open_tickets/2`, read by the page alone; `Forge.Queue.items/1` is what the CLI and the push
digest are built on (the JSON API reads `Forge.Queue.waiting_on/1`, which includes what the person has snoozed), and
none of them has a kind for it.

Two rules the Tickets list and this group share (`Forge.Tickets.Doing.live/1`), each of which the
old group had and the list lacked:

- **The age of a running row is the current run's**, from the run ledger — not `jobs.started_at`,
  which keeps the first run's start for the life of the job. A job answered at 19:00 after
  stopping on a question at 09:10 read ten hours old a minute into its second run under it.
- **The spend cap gates a workflow job and not a command.** `paused · spend` is drawn only when the
  pending live job is a workflow job: `Jobs.assign_command/2` takes no spend gate, so a pending
  command is placed at the next pass whatever the cap says.

**A ticket the day's spend cap holds is in the group**, drawn `paused · spend` and neutral. It is
still never an item, never counted and never pushed (`capacity.md` § Four exhaustions): the group
asks nothing of anyone, which is the reason an item the operator cannot act on stays out of the
inbox. A ticket held by a rate-limited credential pool is drawn *waiting for a machine*, as the
Tickets list draws it; that surface is not built (`capacity.md` § Engine support).

## The ticket

`/tickets/:project/:number`. **Every band under the top bar is one line** (`ForgeWeb.UI.Feedback.band/1`, ticket 107): what it is in **bold**, its facts in quiet text after it as one run, and its one button — *Release*, *Bring back*, *Copy fetch* — at the line's right end, centred on the band. A long text wraps *under the bold words*, and the button stays at the right and centred (a browser test holds both, at 412 and 375); a band is capped at half the frame and scrolls inside itself. Held, snoozed and taken over are the three bands; a refusal is drawn under the line, across the band. **A ticket on hold says so where a status goes** — *on hold* in the
subline, and a neutral band under the top bar with what releasing does (*moves to planning when
released*, *starts refining when released*), **Release**, and **Stop now** while a run of its job or
command is still going. None of it is amber, because nothing waits on you. **Snooze ▴** is in the details' row of actions (§ The details), drawn only while something on the ticket
waits on the viewer and is not snoozed by them: its menu unfolds downward from the row, and it holds Later's times without *Skip for this pass* and
snoozes every item of this ticket that waits on the viewer, setting one already snoozed to the new time.
**While the viewer has anything on the ticket snoozed, a neutral band** under the top bar (where the hold
band goes, never amber) says *Snoozed in your queue · back at 18:00* (the earliest; *· until you bring it
back*), *Only you: the others still see it waiting.*, and **Bring back**, which ends every snooze of the
viewer's on this ticket; the foot bar is unchanged. A hold's band replaces it while the ticket is
held (a hold outranks a snooze, § Snoozing). A refusal is said in the band. **Put on hold** is in the
details' first row, the **title is editable there** by any member in any state — a release's
never, because it is its version and the next release computes what shipped from it — and so is
the ticket's **milestone**. A refusal is said where it was pressed.

**A taken-over ticket** (`outside-work.md`) draws the same band with other words: *taken over by Manu · 2 h
ago* (the person named as Activity names one — *you* for the viewer — and a token as `API · <name>`),
the commits on `ticket/<n>` since it was taken over, said as *3 commits pushed to the branch since; recorded when it is handed back*, **Copy fetch** — the line that fetches the branch (`git fetch <git address>
ticket/<n>`, **no token in it**), carried on the button in `data-copy` and `title` and drawn nowhere
else — and **Stop now** while a run of its state is going. **Hand back is not in the band**: it is
the foot bar's way forward (*Hand back, continue refining*) and its sheet, which lists every state of
the ticket's pinned workflow, preset to the one it rests in, each marked *transition* when a declared
edge from the current state reaches it and *jump* when it does not, naming the document a step needs and
does not have, with an optional **note** (a draft that survives a reconnect, § A reconnect is not a
reload; at most 2,000 characters, a longer one refused *where it was pressed* with the limit stated and
never cut; drawn as text, never as markup). The picker once lived in the band and ran past the bottom of
a short phone with nothing to scroll (§ The phone); it was one of two controls for one act, which is
why it moved. A refusal of a hand-back is said in the sheet and the ticket stays taken over. **Take over** is in the
details beside *Put on hold*; with a run going it asks in place, *Stop it now* or *Let it finish*, neither
preselected.

A ticket and a conversation are both *one piece of work*: a branch, a
record, a cost, and something that may be waiting on you. They are drawn in the same frame from
the same components, so that steering a conversation and steering a workflow are the same gesture
on the same screen.

**The top bar**: the queue button; the ticket's title over its subline — `#39 · ● review`, its
state per § The three axes, then a status that is not `active` — and no *waiting on you*: the
foot bar says that in amber, and at 412px the words were what the ellipsis cut,
taking the state with them (UX pass, B13); the project, `game ›`. **While the ticket's pin was read from its own branch the subline starts with *own workflow***
(ticket 108, `own-workflow.md`), in warning ink, drawn before the mark, on every view (Steps, Changes, Docs, Activity) and at every width,
switch on or off: *own workflow · #39 · ● review*. It comes first because the end of that line is cut on a phone, and what is
cut instead is the end of the step's words — so anyone opening the ticket learns that its merge will wait for them
(option 1B of `workbench`, `archive/108/workbench/`). Tapping the title drops
**the details** (`6d`) — and on a chat step's Talk it drops the *ticket's* details, as on every other view, by
going to the ticket's page with `?details=1` (§ The Accept area). At the foot, in the dock above the strip, **the way
forward's bar** when something waits (§ The way forward). Under the top bar there is nothing but bands.
**The views** are Steps · Changes · Docs · Activity, and Talk while the ticket has a live
conversation or a step's (Talk leads to `/chats/:id`, which draws the ticket's frame — § The Accept
area).

**The view it opens on is the one holding what waits**: Changes for a changeset approval, Docs for
a document approval, Steps for questions, a stuck ticket or a human state; otherwise Steps. A
pushed link, the queue's link and an old link with a view the ticket no longer has all land there.
**It is chosen when the page is opened or navigated, not as the ticket changes**: an approval
arriving while somebody reads Steps, or one decided elsewhere while they read Changes, does not
move the page under them. The next visit, a tap on a view, or the person's own decision lands where
the ticket is then — a rejection made here goes on to Steps, where its ways forward are.
**There is no Decide view.** What it held moved to where the thing is, and nothing it held was
dropped — the table in § Steps says where each went.

**On a wide screen** the document an approval or a step's Accept waits on is drawn, rendered, in
the context column beside whichever view is open (`16i`), so it is read while deciding, at the width the person has dragged it to (§ Three layouts); below 1440
it is a tap away on Docs. A release ticket's band (`21e`) sits under the top bar, above
it when both are there.

### Steps

`5g`. The workflow as the ticket has walked it: a step per visit, on the line-and-dot the project's
Workflow view uses, each step its state, its jobs and commands as rows, its outcome, and the
transition it took. The current step is open; done ones fold. Rows new since the person last
looked are marked.

**An update step's visit is a step of its own**, drawn on the same line-and-dot with the `↻` mark, in
the order the events were written (`seq`, never time: `events.inserted_at` is whole seconds) among the
jobs, commands and step conversations — each placed by the creation event its own kind writes
(`job.created`, `chat.opened`, `command.invoked`, `commands.started`; `Events.job_created_seqs/1`) —
and never folded into a neighbour — a visit that changed nothing is still drawn, so Steps agrees
with the ticket's history. Folded it says in one line what it did: *already up to date with `main` at
`abc1234`*; *moved forward to `abc1234`*; *merged `main` at `abc1234`, bringing in 3 merges*; or
*conflicted with `main` in `a.ex` and 2 more; went to `resolving`*. Opened, it lists the merges it
brought in, newest first, by ticket number and title (*#12 Settings screen*, the title cut as titles
are elsewhere; *a conversation's merge* for a conversation's, drawn by its subject for one that
predates `chat.merged`), at most ten and *and N more*, and under it the re-pin: *re-pinned from
`abc1234` to `def5678`*, or *not re-pinned:* with the reason in words. A ticket on hold resting in a step that has
not run says *brings the branch up to date when released*. Every path, subject and title in it is
a contributor's and is drawn as text.

**The *Now* card heads Steps while work runs** (ticket 107, `ForgeWeb.NowCard`), above the ticket's
text: *what is going on, and since when*. It is drawn while the ticket's live workflow job or
command — `Forge.Tickets.Doing.live/1`'s one running, else one pending — belongs to the state the
ticket is in, and not otherwise: a ticket resting in a human state or a chat step, a done or
cancelled one, has none, and nor has one whose only live job is another state's. It shows the running
dot (pulsing only while the job runs, § Marks), the state, the job's number (`#2`, or `$ name` for a
command), its turns, **how long the ticket has been in the state** (*in refining for 14m*, from
`Forge.Events.entered_state_at/1`: the latest `ticket.admitted`, `transition.taken` — a jump's
included — or `ticket.handed_back`, and not a retry, a stick or a
restore, which begin a wait and leave the state where it was), the agent's latest words and *Open the
job ›*, which goes to the job's page. **The words are the agent's own latest `job.harness.text`**, a
subagent's report to it left out as the Tickets list leaves it out, **drawn as escaped text**, cut
after three lines (`line-clamp: 3`) and never wider than a phone (`overflow-wrap: anywhere`); they
follow the job live, from the events the page already hears (`NowCard.heard/2`). **While the job is
pending the card says why it has no machine instead of words**, in the scheduler's sentence (§ A job
waiting for a machine), or *Waiting for a machine.* before it has said anything; the dot is then
still, and there are no turns to count. The card is quiet, never amber: nothing waits on a person.
**Not verified here:** the card's height on a phone beside a long ticket text (the gate's browser
tests look at the dock and the strip, not at this); a real run's words over days.

**The ticket's text leads Steps** (ticket 80), drawn as Markdown, as a document is (§ Documents):
the *latest* version of the `ticket` document, not the text the ticket was admitted with (a person
may have written a new version since, and Docs and the files named under the text already say
that one), **whole, its leading `# <title>` line included**, so the title is both the page's heading
and the head of the text. A retitle writes no version, so the line keeps the title the ticket was
admitted with. The version is read once: the text and the files that came with it
(§ Attaching files) are one version's. It is the `ticket` row of Docs drawn again, on
`--surface-1` in the padded, rounded block a Docs row draws its body in (`.work-doc-body`), with single newlines kept as breaks (§ Documents). A text that holds
nothing but blank lines and at most one `# ` heading line — every ticket admitted with no body
has `# Title` and nothing else — is drawn as no text: no box (and no *The note* on a release); the
files that came with it are still named. There is no fallback to `tickets.body`.

**A long text is cut short, with a control to show the rest.** The cut is twelve lines of the
document's own line height (`12lh` on `.doc`), at every width. A text that fits shows whole and has
no control; one taller shows its top part and a *Show the whole text* button that opens the rest in
place, and then reads *Show less*. The server draws every text cut and never says which it is: a
hook measures the box and offers the control only when the text is taller than the cut, and the
open state is a browser-side attribute a patch keeps (`phx-mounted` `ignore_attributes`), so it
stays open through every patch of the page and through a reconnect, and nothing is stored for it.
A reload, coming back to the ticket, or switching to another of the ticket's views and back starts
it cut short again, as a Docs row's `<details>` does. A picture below the cut is clipped and lazy,
so it is not fetched until the text is opened. **Not verified here:** the cut, `lh`,
`overflow: clip` and the lazy picture under a clip on iPhone Safari; the gate's browser test is
Chromium.

**Where the Decide tab's contents went:**

| Was on Decide | Is now |
|---|---|
| A document's questions | The question card, in the split pane above the strip, on every view |
| The approval card | The way forward's bar and sheet (§ The way forward) |
| The transition card and *Run again* | **The way forward's sheet**: a choice row per transition and per *Run `<state>` again*, and one button that takes the one picked. Steps draws no list of them |
| A human state's document editors | Under the current step, above the foot bar |
| The merge-queue card | On the current step |
| What an agent assumed and carried on from | Under Steps, unaccented, under no count |
| The not-buildable page | Steps' whole content |

**A ticket whose pin cannot be built** (`workflow-grammar-v1.md` § Pinning) has no steps to draw,
so its Steps view is: a notice that the workflow it was pinned to can no longer be read with the
errors behind a disclosure, the way on — Re-pin when `.forge/` has changed, Cancel (Restore when
cancelled) — then its documents and its history. Every other action on it is refused in words.
This is not a ticket admitted under an earlier release: those open as any other.

**Ways forward are the sheet's, and Steps lists none** (ticket 107; `ForgeWeb.WayForward`, § The
way forward). Whenever the ticket rests where a person may move it — a human state, a stuck ticket,
a job or command state with nothing live in it — the foot bar says where it goes next and its sheet
lists the transitions the person may take, as choice rows that say where each leads and what it
starts, and one button naming the one picked (*Move to planning*). **Run again** is one of them —
`Run refining again` — whenever the ticket rests in a job or command state with nothing live in it
(`workflow-grammar-v1.md` § Running a state again). It is offered after a success as well as a
failure, because redoing a refinement before approving it is a choice a person makes while reading
it. A transition whose approval has nothing to approve is never offered. When the ticket rests in a
human state with exactly one transition offered, that is the forward way (*Move to merging*), and
the bar's button takes it in one press.

**Extend and the Run again forms.** On a stuck ticket whose latest job of the state ended
`budget_exhausted` and left a session (`Forge.Jobs.Extensions.offer/1`, which `retryable?` always
accompanies), **Extend `<state>`** is a choice row directly above *Run `<state>` again*. Picking
either row opens its fields inside the sheet, under the row, so the one button submits them on
a phone and on a laptop alike; *Extend* is preselected, and the bar's button opens the sheet on it rather than extend with the defaults, because it has fields to read. *Extend*: a facts line (which ceiling ran out, what the job has used
across its runs, the state's declared tokens and turns, what the ticket has left of its cap), a
**tokens** box and — only for a harness whose runs have a turn ceiling (Claude Code) — a **turns**
box, each starting at half the state's declared figure, rounded up, a **time** box (*Time for this run*, offered on every extension and for both harnesses) and a **note** box. **The time box starts at the state's whole limit**, not half of it: the limit is per run, and an extended run is a new one. The facts line says the run's time (*…and each run may take 2h.*) and then what the ticket has left of its cap (*The ticket has {left} of {cap} left.*), and a job a time limit stopped says *It reached its timeout.* The box takes a workflow's grammar (`90s`, `20m`, `3h`, with a unit: a bare number of seconds is a number in a workflow file or in the API's JSON, and text typed in the box is refused with the format spelled out) with no maximum; empty, the extended run gets the state's limit, and what it was allowed is recorded either way. **The
figures in these fields are in the grammar the boxes take** (`6M`, `800k`, with the exact weighted
tokens in a title), not in windows: a person types an amount and reads the facts beside it in the
same units (`ForgeWeb.Components.MoreRoom`); the job page's extensions and Activity's lines for an extension and a cap raise say `+6M` and `5M → 6M` for the same reason, and are the places a token figure is not drawn as windows. It says the
figures are what the reopened run may spend *on top of* what the job has spent; nothing on it
lowers anything. *Run again*: the note box. **A raise box** *raise this ticket's cap by* appears only
when the tokens typed (Extend), or the state's budget (Run again), exceed what the ticket has left; it
is filled with the shortfall and names the cap's old and new figures. On Run again with something
left, emptying it says the run will be lowered to what is left. A refusal — a figure that is not a
positive token amount (`800k`, `1.5M`, `2000000`), whole number of turns or time (`90s`, `20m`, `3h`, said in the message), a note over 4,000
characters, a raise short of the shortfall, a job already live again, a ticket that moved — is
drawn under the form with what was typed still in it, and the button is disabled until the answer
arrives. Both forms have an id and a `phx-change`, so a reconnect keeps what was typed
(`ReconnectTest`). A note is text: shown as typed, line breaks kept, wrapping on a phone
(`whitespace-pre-wrap [overflow-wrap:anywhere]`, escaped by the template).
A way that moves the ticket and approves nothing is the same bar and the
same amber button as an approval: what it does is in the button's name, not in a different shape.

**Other states** is a fold below the ways in the sheet, in the same form, listing every state of the pinned
workflow that is not an arrow's target, each a jump (`workflow-grammar-v1.md` § Jumping): a row
*Jump to implementing* with what it starts and *no transition leads here*, on a choice row like
the others and taken by the same button. The arrows are the declared transitions the ticket
offers that route to one edge; a target several edges reach with none the bare one is a row of the
fold, not an arrow that is refused every time. The fold is drawn whenever the arrows are, **and on
a ticket that is done**, which offers none, so that it can be reopened; never on a cancelled
ticket, and not at all when there is no state to list. A row whose job would lack a required input
is disabled and names each — a document: *a ticket chat can write it*; the changeset or the commit
message of a state that merges: the state that writes it. A row into a state that merges is drawn
as the approval it records — *merges, approving the changeset v3 in your name · +12 −4 in 3 files* —
and, once picked, the commit message the merge will write, as an approval of a change shows them.
Whether the fold is open is a field of the same form, kept with the pick, so what the client
replays on a rejoin restores both (§ A reconnect is not a reload). The page draws each press with
the kind it drew (arrow or jump) and the operation refuses one the ticket has since changed to the
other, so nothing is approved that the person did not see. **The queue offers no jumps** (§ The
queue): a jump is a repair, made while reading the ticket. On a phone the fold and its rows are
the same and the sheet's button takes the pick.

**A human state that names a page to open** (`opens: form`) puts *Open `form` ›* at the head of the
ticket page while the ticket rests there, as the queue item does: a link to the page, drawn as *no
version yet* until there is one. It is not a decision and is not counted.

**A human state's documents are written here**, above the foot bar: one editor per name the
state declares in `produces` (`workflow-grammar-v1.md` § Semantics), holding the latest version
when there is one, and a filled *Save* that records what was typed as a new version by the person.
Writing one is not a decision and adds nothing to the count. It sits beside the way forward
because the person deciding where the ticket goes next — a tester sending a build back — is the
person the next job needs to hear from, and a note that lived anywhere else would be skipped on the
way to the button.

**The merge queue** stands on the current step once an approval has queued the ticket
(`workflow-grammar-v1.md` § The merge queue): *In the merge queue · 2nd of 5*, then what is
happening — waiting for those ahead, being merged, being integrated (it keeps its place) — and
**Take out of queue**, behind a confirm that says the approval is withdrawn and that an integration
already running will finish but will not merge. Nothing is hidden by pressing it: the card goes
when the server says the ticket left the queue, and a ticket that has merged, or was taken out by
someone else, is refused in words saying so. A queued ticket offers no ways forward and no
send-to-integration action — the queue does those — and approval is not offered again for what is
approved. The details say *merge queue* with the place, and Steps lists the queue's events —
queued, back in line after an integration, taken out, left, merged — under *Merge queue*, and only
for a ticket that has a queue event. It is called the merge queue everywhere, and never "the
queue", which is the page of decisions.

**A command is a job row like any other** (`commands.md`): the whole row the target, leading with
`$` where an agent job's row has its attempt, the command and its arguments as an identifier, its
exit status where a job's outcome goes — `exit 0` in success, any other in danger, none as the
engine outcome that says why — and its duration where a job's turns and usage go, since it has
neither. One an agent invoked is indented beneath the job that invoked it, in the step that job is
in; a command state's commands are that state's step. A command state's mark is a job state's,
the running dot: entering it starts work that ends in an outcome.

**A failed command of the batch that decided where the ticket is shows the end of its log** under
its row: the last 4 KiB, from a whole line, with how much was cut. The failing line is what a
person looking at `build_failed` wants first, and before this it was behind the log's download.
Only that batch — an older one's failure was answered by the work after it — and never an agent's
own commands, whose logs the agent is handed.

**The conflict route is a step like any other.** The transition it takes is in Steps as the step it
leads to, and Activity says what `ticket.merge_conflicted` means beside its type — the first path
that conflicted, how many more did, and the state that would have merged.

**A release ticket** (`21e`) uses this frame unchanged, with a slim band under the top bar marking
it as the release: not the way forward, so no button and no amber. The release's note and what
has merged since the previous release lead its Steps: the note is the ticket's text drawn as above
under *The note* — the same block and the same cut — and its first line is the heading the release
was admitted with (*Release in progress*, the version being set later), which is drawn like any
ticket's. *Since* is the project's previous release
ticket that reached its terminal state, by its version, and the tickets merged after it; a project
with no earlier release draws nothing there. The platform keeps no git tags to read it from.

### The details

`6d`. **The actions are first** (ticket 107, `TicketViews.details/1`): at the head of the panel one
row of *Put on hold*, *Take over* and *Snooze ▴* — each drawn only where the ticket's state allows
it, as before — then the title and its field, the facts, **a link under the facts that says how many
documents the ticket holds and opens Docs** (*3 documents ›*, drawn when there is one; the panel
lists none, and no chip: what a document is belongs to Docs), then the notices that are true of the
ticket now, and **Cancel ticket last**, in red. A step's Talk opens this same panel (§ The Accept area).

Tapping the title drops the ticket's details: its facts (type, workflow and its pin — **`<12-character commit> · from ticket/<n>`, the second part in warning ink, while the pin was read from the ticket's own branch**, and the commit alone otherwise (ticket 108) — branch,
admitted — and, for a ticket a schedule admitted, *Admitted by the schedule `name`, due 2026-11-23, in
ana@example.com's name*, from its `ticket.admitted` event — jobs and usage in windows, the capacity lines written out for the project's pool —
§ Usage), what it pinned, and its lifecycle actions. **Priority and Depends on stand beside Milestone** (a select; a picker that adds from the project's open and merged tickets and removes each; neither can be changed on a ticket that is not open; a dependency that would make a cycle is refused, naming the tickets). **Proposed by** names the proposal the ticket was admitted from and the ticket or conversation whose job wrote it, and **Proposed here** lists every proposal the ticket's jobs wrote with what became of it — open (a link to its queue item, or to the Proposals reader when it is not queued), declined with its reason, or admitted with the ticket it became. **Under the facts, the own-workflow switch** (ticket 108, `own-workflow.md`; option 1B): a switch reading *Its jobs
and chats may change its workflow*, drawn as the credential auto switch is (`role="switch"`, `aria-checked`), and a
line under it. One tap turns it on or off, with no confirm, also while a job runs; a member of the project may use it, and
whoever may only read the ticket sees its state and cannot change it (the refusal is on the act on the server and not only
in the button). The line, by state:

- **On**: *what they change under `.forge/` on `ticket/<n>` applies before its next step* and, while the ticket runs on a workflow from
  its own branch, *merging into the default branch waits for a person's approval*.
- **Off, still on its own workflow**: *what is changed under `.forge/` is no longer applied*, and *merging into the default branch still
  waits for a person's approval until the ticket is re-pinned from the default branch*.
- **Off, on a pin read from the default branch** (a choice the refinement does not draw): the line is the hint *When on, what its jobs and chats
  change under `.forge/` on `ticket/<n>` applies before its next step.*

Three notices live here, each shown only while
true, and a fourth block, the warm build, only when the workflow declares one:

- **A ticket whose pin the default branch has moved past**, under the `workflow` fact: the paths
  under `.forge/` that changed, and **Re-pin at `<sha>`** behind a confirm
  (`workflow-grammar-v1.md` § Pinning). Nothing is said while `.forge/` is unchanged — a default
  branch that moved on for other reasons changes nothing the ticket runs.
  **When an update step did not re-pin the ticket**, the notice also says why — *The update step did
  not re-pin it: the workflow there does not validate: …. Re-pinning by hand would meet the same
  refusal* where the reason is the file's (it is gone, does not validate or cannot be read), and
  nothing more where it is the step's (the workflow there has no such state, or it is not a step: a
  hand re-pin asks only that the ticket's own state exist there) — until a re-pin, by anyone, comes after it. Once the engine has re-pinned, the pin is the
  default branch's head and the notice is gone by itself.
- **A change that could not be applied** (ticket 108), drawn while the ticket's latest stick is `workflow_refused`: the commit it was
  read at, **the reason** (the validator's error, or the secret it named) as text, never markup, cut at 300 characters with the whole of it a tap away
  (a `<details>`), the commit the ticket stays on, and that running the step again — or a chat's merge into the ticket — can repair it.
  The ticket reads *stuck* as any stuck ticket does, in the queue too, and the drift notice above is not drawn while this one is.
  **A job refused at the push for changing `.forge/` with the switch off** says so on its page (`#push-refused`) and in Activity's line for
  `job.push_refused`, naming the paths: at most 30, each cut at 120 characters, then *and N more*.
- **A ticket a merge has put in conflict**, shaped like the re-pin notice: *`main` no longer merges
  with this ticket's changeset since #12 merged* — or *since a conversation merged*, or *`main` no
  longer merges with this ticket's changeset* when it conflicted already — the paths, and **Send to
  `<target>`** behind a confirm, which takes the conflict route to the merging state's
  `on_conflict` target (`workflow-grammar-v1.md` § Merging). Found after every merge
  (`git-hosting.md` § After a merge, the other tickets) and shown while it is still true of the
  ticket: its latest changeset is the one found conflicting, and the ticket has not taken the
  conflict route since. It offers the action only where the engine would take it — an open ticket
  with nothing live in its state, an edge from there into a merging state, and an `on_conflict` on
  that state; otherwise it is the notice alone, because a conflict nobody can act on from here is
  still worth knowing before the approval. Nothing starts until the button is pressed: the confirm
  says a job will run when the target runs one, since that spends a credential on a ticket the
  person may be about to cancel. **It also says which of two things follows the rebase**, read
  from the record of approvals of the changeset when it is shown, and the notice says the same in
  a line above the button: *Its changeset is approved, so when the rebase ends done it merges on
  its own*, or *its changeset is not approved, so when the rebase ends done it comes back for your
  approval* (`workflow-grammar-v1.md` § Merging, *What follows the rebase*). Nobody can decide on
  the changeset while the rebase runs, so what it says holds when the rebase ends.
- **A ticket's warm build** (`worker-tier.md` § The command copy), shown **only when the ticket's
  pinned workflow has a command that declares `keep_build`**, and nothing at all, not even a
  heading, when it has none. **It lists every kept copy, one row per machine** (ticket 84; before it listed only
  the one the next command goes to): the machine's latest copy, in any epoch, while the ticket's last
  command there is within two days, on a machine that still exists. The copy the next command starts
  from comes first and says *next command starts here*; a cleared one says *cleared*. Each row shows
  its machine (named as a command's page names it), the command that kept it with its arguments as
  `Command.argv/1` draws them, the short commit, when, its size, and **Explore** (§ The explorer),
  with **Clear** under the list, behind a confirm. With no such copy it reads, exactly, *No warm build yet: the first command that keeps
  its build leaves one.* — which is also what it reads when the only copies are on machines that are gone or are past
  their two days (a cleared copy stays listed, marked *cleared*, and Clear is under the list while
  one is still usable). **Clear
  makes every copy of the ticket unusable and deletes nothing at once**; the confirm says that the
  next command starts cold. A long machine name or a command with many arguments breaks at any
  character (`break-all`, `min-w-0`) rather than widening the block on a phone, and the arguments go
  through the template as text, so markup in them is shown, not read. Whoever may read the ticket
  sees the block, and a member of its project (`:use`) the **Clear**; the refusal is on the act on
  the server and not only in the button (`api-and-ui.md`). A clear is a line in the ticket's
  Activity, naming who did it.
- **Cancel ticket**, outlined red behind a confirm, on an active or stuck ticket; a cancelled one
  has **Restore** instead, with a line saying where it is hidden and what restoring leaves
  (`workflow-grammar-v1.md` § Cancelling a ticket). It is rare and undoable, so it sits in the
  details rather than in the sheet of ways forward.

- **An archived ticket** (ticket 114; `storage.md` § Retention and archiving). The facts gain a last
  one, **storage**, in a value that wraps: *archived · 3.1 MB* for a ticket the archive has packed,
  *archived · unpacked until 27 Jan · 248 MB* while it is unpacked, and the bytes its files weigh,
  drawn by the one size label, for a ticket not yet archived. After the conflict notice a notice
  (`#ticket-archive`) says it plainly: the date, what is packed and in how many bytes, how many files were removed, and **Unpack…** — **Unpack
  again…** while it is unpacked, to move the date — drawn where Restore's right is: for whoever may
  restore the ticket (a member of the project, `:use`; the server asks the same of a person, and of a
  token Tickets *write*, which is Restore's guard). **Unpack… opens
  the centred box** (§ Dialogs) and says four things, in this order: how much comes back on the disk, who
  may read it until the date seven days on, that it is removed again then and the pack stays, and
  **that the removed files do not come back** (by count). Its
  buttons are **Keep it packed** and **Unpack**; the refusal of a person who may not is drawn where
  the press was. A link to the notice (`?details=archive`) opens the details at it, and every place that
  says *packed* links there. **Restore on a packed ticket** is a neutral confirm that says it unpacks
  first, and a way forward's jump from a packed done ticket gains the same sentence in its confirm.
  Nothing here is drawn for a ticket the archive has not reached.

What the ticket's own jobs proposed is named here with a link to the project's Proposals, which is
where a proposal is decided (`ticket-proposals.md` § Where it surfaces).

### Changes

**A changed LFS file is drawn as LFS, not as a diff of its pointer** (ticket 65): its row has no
patch and no counts, and reads **LFS · 1.1 MB → 1.4 MB** (added: the new size only; removed: the old
size only), in the index and on a commit's page (`Forge.Git.lfs_changes/3`, `ForgeWeb.Diff`). A
presentation's quote of such a path degrades to the muted *not text* note. A pure rename of an LFS
file still reads `+0 −0`: the rows are read with renames off, so it is a removal and an addition of
one pointer, and the page draws what it reads.

`19d`–`19g`, `18b`, `18f`. **The review page and Changes are one view.** What the branch holds
against its base, bounded per § Semantics that must not be lost, under a segmented switch:
**Presentation · Files · Commits**.

**It opens on the presentation while the ticket is in review and its agent has written one**
(`19d`) — in review meaning that what waits is an approval of the change, one that merges or pins
the changeset; otherwise on Files. With no presentation the option is dimmed and says why (*No
presentation yet*), and Files says it is the work in progress on the ticket's branch (`19f`). The
approval's bar is at the foot of all three, so a person approves after reading either. The sub-view is
in the address (`?tab=changes&sub=presentation|files|commits`, and `&file=…&lines=…&para=…` for a
whole file), so a link and a reload land on it, and what a sub-view reads — a presentation's
Markdown and git, a whole file, the documents' renders — is read only while it is on screen.

**The presentation** is the ticket's `presentation.md`, rendered (§ Documents), drawn as the
presentation kind is everywhere — no approval slot, nothing that reads as verified. It is free
markdown: the platform draws what the project's workflow wrote and gives it no sections of its own.
Where a paragraph quotes `` `path:line` `` or `` `path:start-end` `` in backticks, the matching
source from the changeset's head commit is drawn directly beneath that paragraph — any path in that
tree, which is the repository as the change leaves it and not only the files the change touched —
so the operator reads the lines the prose is about without going into the diff for them. **What is
drawn is bounded, the way the patch is**, and the prose is an agent's, so every bound is on what the
page draws rather than on what the document says: a fixed number of quotes drawn per presentation,
counted over the whole of it and not per paragraph, since the same quote in forty paragraphs is
forty blocks; a fixed number of lines and bytes per quote; a fixed number of bytes read out of git
for the whole presentation, asked of git — and of the *blob*, not of whatever a path resolves to —
before any of those bytes are; and a fixed length of prose rendered, past which the page draws the
beginning and says the rest is in the source. Each bound that stops something says so where it
would have drawn it — how many quotes it left out, or to read that one in Files. A path or a range
that does not resolve at that commit degrades to a muted note naming what was asked for, and **so
does a path whose file is not text**: the diff prints `Binary files … differ` rather than those
bytes, and a page that drew them would not survive being encoded for the browser. None of it can
fail the page.

**Images and links resolve, and are not bounded.** `![queue](screenshots/queue.png)` in the prose
is drawn as that image, pinned to the version current when the presentation was written, and
`[the plan](plan.md)` opens the document's page (§ Reading an artifact). The bounds above stay for
quotes and prose, but **images are the exception to "what is drawn is bounded"**: every resolved
image is drawn and each is fetched only when scrolled near (`loading="lazy"`), so a presentation
naming a hundred files costs the reader a hundred requests only if they scroll past a hundred. An
image past the prose bound is absent because the prose it was in is.

**An excerpt is coloured as the file it was cut from** (§ Colour in the browser), numbered from where it
was cut, with the lines the change added tinted — **at any size of change**, because the tint is read
from the hunks of the quoted files alone (`Forge.Git.hunks/4`, the headers of `git diff -U0` for one
path from the ticket's base to the changeset's head), and not from a patch of the whole change. **Every
excerpt links to its whole file** (`19e`): the file as the changeset's head has it, read a slice at a
time with no size limit (§ Reading a change file by file), the lines the change added tinted and the
excerpt's lines marked in the margin, its neighbours in the change at the foot, and *‹ Presentation*
back to the paragraph it came from. **Its head — the way back, the path and its `+ −` — stays at the
top of the view while the file scrolls**, and the file opens three lines above the first marked line,
under that head, so the lines arrive with their context and their name. The file is the changeset's
commit's and no other's: a path the branch gained later, or one outside the tree, says it is in
neither of the two commits. **On a wide screen** the presentation reads at 680px on the left, its
excerpts become links, and the right pane shows the whole file the paragraph in view points at, those
lines marked, following as the reader scrolls; a file tab switches it by hand (`19g`).

**The presentation ends where it ends.** It once ended in *What next*, the approval's two choice rows
and a button of its own — a second control for the act the row beneath the top bar held, and a third
once a stuck ticket's *Pick a way forward* was added (ticket 107). It is gone: the way forward's
foot bar is on screen on every view, so a person who read to the end decides from where they are, and
the sheet it opens asks for the note a rejection needs.

**Files** is the file list with each file's `+ −` (`DiffStat`), never truncated; a row opens its
patch in place — read when it is opened, not before (§ Semantics that must not be lost) — rows tinted for added and removed lines (16 % in dark, where 10 % was a few percent
of lightness, about 10 % in light) with a 2px edge in the line's own colour, numbered on their own
side, lines wrapping rather than scrolling sideways. **An open patch keeps its file's row at the
top while it is read.** When the approval
merges, what it will commit is drawn first, its subject in bold (`18b`); a ticket with no
presentation yet leads instead with the sentence that says the list is the work in progress. **While an approval of the changeset waits, the
change drawn is the commit that approval pins**, not the branch's head, which may have moved on;
a pinned version that names no commit says so rather than showing the branch. Beneath it, **what the merge approval needs beside the diff**
(`decisions.md`): the documents the change was built from, the questions answered on the ticket,
and the ticket's usage. **Commits** is the commits on the branch since its base: short sha,
subject, age. **On a wide screen** the approval row carries the commit message inline and the file
list moves to the left of the diff (`18f`): the list carries each file's `+ −` and marks the file in
view with the inset edge, the first patch opens by itself, and the patches beside it do not repeat
the counts — the two columns are not the same list twice.

**Ask about this** is on each file row and each hunk header: a control beside the row, never inside
a navigating region (§ The affordance rule). **A row's names the file by its path alone**: the hunks are
not read until the row is opened, and the first hunk's line is not the file's. While a file's patch is open
it is the hunks' alone (`path:line`) — two of them 30px apart asked the same thing. On a chat it puts `path:line` into the composer's draft
and switches to Talk. On a ticket there is no composer, so it goes to the ticket's most recent live
conversation with the reference in its draft, or to `/chats/new` for the ticket with it in the
first message when none is live — the reference travels in the URL and nothing is sent until the
operator sends it.

**What the merge commit will say** is drawn wherever a merge is decided — in the approval's drop
panel, the queue's approval item, a chat's merge, and above the files on Changes — from one
component (`WorkScreen.commit_message`: its version in the eyebrow, then the subject in mono
13/500 and the body after a blank line, as git keeps them, on `--surface-1` with no border and no
*view only*, the body without front matter), so they cannot disagree about whether the operator
saw it, nor about what git will write: Changes once ran the body into the subject's sentence. It is the `commit-message` document, an
agent's text used as written, so it is drawn **read-only**: **it is never an editor**, and no
surface offers to change it. **Where the approval would merge and no version exists**, the row
says there is nothing to merge yet and the panel **draws no Approve**, as a chat draws no merge.
**A ticket pinned before the document existed** has no state that could write one, so the panel
draws a sentence in the message's place — pinned before merges carried a written message, so the
merge says what earlier releases wrote — with the subject line, and **does draw Approve**. A ticket
whose pin has a producer and no version is the case above, with no Approve.

### Docs

`6a`, `18d`. Every artifact on the ticket but the changeset, which is Changes — documents and
files alike — **grouped by what each asks of you**: *Waiting* first (a document an approval or a
step waits on), then *Built from* (what the ticket was built from), then *Produced* (what its jobs
wrote). A row is the type's tile (§ Artifact types), the name, who wrote it and where it is
pinned, approval marks only where approval is possible, and the version at the row's end; earlier
versions fold under it, each opening where it is (§ Reading an artifact). What the last turn wrote that was not
recorded is listed beneath, with why. A document waiting for approval takes the foot bar, and
its `◇` goes once it is approved. (The handoff turns it into `◆` there, which is already the mark
for *waits on you*; this note does not.)

**A document is collapsed until it is opened.** Its row is a `<details>` whose body is the document
**rendered** per § Documents — or its text as written, when its name says it is text, a log or code.
Open, one long plan pushed every row after it a screen down, and the view is read for what is there
before it is read for any one thing in it. An opened row stays open while the view is patched
(§ Motion and structure). Its **Raw** is at the body's foot, under what was read, and the version
beside the summary is a number, not a control: the row is a control of its own (§ The affordance
rule). The diff between two versions is not drawn: nothing computes one, and the earlier versions,
each read in place, are the way to each.

**A closed row fetches nothing.** A document that refers to an image draws it with a lazy `img`
inside the row's `<details>`, which a browser does not request until the row is opened.

**What the archive has taken is drawn as taken** (ticket 114). A **packed** row does not unfold and
carries no *Raw* and no link — it says it is packed, the words linking to the ticket's
archive notice (§ The details) — and a **removed** row says it was removed and the date (an
image, a video or a build is not text and is not kept); long names wrap rather than widen the row. The
list asks the archive once per render for every row it draws (`Archiving.states/1`), never one row
at a time. A page's row is the same. Unpacked, a packed row is an ordinary one again; a removed one
stays removed. A document that refers to a removed or packed image draws the words in the image's
place (a note) and a link to one keeps its words with the note after them.

**People's files are listed here** (`attachments.md`), as file rows under *Built from*, with who
attached them; earlier versions fold under the row as for any artifact. A withdrawn version says
*withdrawn*, and a row's *Withdraw* action — shown to the person who attached it and to project
admins — unfolds a form on the row (not the sheet of § The confirm) with: this version or every
version, an optional reason, and what withdrawing cannot recall, said before it is pressed. A
refusal is drawn above the rows, where the press was. A project chat's Docs does the same for that
chat's files, and a ticket's and a document's text name the files that came with their latest
version under the row.

**A row opens where it is.** A document's row unfolds its body, with **Raw** — the version's
bytes at its address — at the body's foot; the version beside the summary is its number, not a
link. A text file's row (a log, code, a `.txt`) and every earlier version that is text expand in
place the same way (§ Reading an artifact). A file that is not text keeps its link.

**A page is one row** (`pages.md`, § Pages): under *Produced* — or, for a project chat, in the chat's
Docs — with the `page` tile, its name as text (cut with the whole name in its `title`, as other names
are), who wrote it (*agent · `<state>`*, or *chat*) and its version, and the row opens the page
(a link, not a body). The files of a page are not drawn as rows of their own: earlier versions
fold under the row as links that **download** — each earlier version's own files, not only its
`index.html` — and are never run, because the store is shared
across versions and an old page may not fit today's data. A page that has no version yet has no row.

**A file has no body until it is opened**: its row is drawn at the same height with nothing read,
and a text file's body is read from the store when its row is tapped and not before (§ Reading an
artifact). Reading every one of a build's outputs from the store to draw its row would be a store
read per row per patch. A file that is not text is a link to its bytes, one tap away at its
address.

### Activity

`5d`. The event stream of the ticket's current job, with its earlier jobs linked to their pages, or
of a conversation's job — newest first, notices behind their count, rows new since the person last
looked marked. A rejection is drawn with its note. Its tool calls are drawn with the action lines of
§ Talk, each carrying its result — a result is not a row of its own — the same component, so an
edit, a command and a failure read the same whether a conversation or a workflow job made them,
and the job page draws them the same way. **An event with a form in words is drawn in it**: a
version written is `wrote commit-message v1 ›`, linked where Docs links that version; a person's
message is `you: Yes, try it.`; a turn's end is a thin divider, `turn 1`, not a row; the agent's
words are headed `agent`; a proposal's fate, logged against the job that proposed it, is
`proposal-1 admitted as #44`, `declined` or `reopened` (review fixes 7, L3). **An update step's events are said the same way**: a visit is its sentence and what became of the pin (*moved forward to `abc1234`; re-pinned from `0123456` to `def5678`*), the engine's re-pin is *workflow re-pinned by the engine, `a` → `b`*, a base that moved *base moved `a` → `b`*, and a conversation's merge *a conversation's work merged as `abc1234`*. **Access is said in words too** (ticket 109, § Access): a request, a grant with what it covers and how it was decided, a refusal with its comment, a replacement and a withdrawal, each with who did it, and an act done through a grant reads *Ana · via implementing #2* (*via this chat*). **A usage limit is said in its window and reset** — *five-hour limit, resets 14:00 UTC*, *weekly limit,
resets Mon 14:00 UTC* for `seven_day`, *usage limit* when the type is unknown, no reset when none was
given — and **a swap as *moved to another credential***, the same words for every member on a ticket's
Activity, a job's stream and a chat's Activity, never a credential's id, name or owner. Never a
`version_id` or a payload's keys — the raw form is the job
page's raw log. Every other event keeps the job page's row, a `memory`
row with its type in warning. **A row wraps rather than truncating**, and a line longer than 200
characters — an agent's paragraph, a command on one long line — shows its first 200 and expands in
place to the whole of it. A command's line, a URL and a query do so wherever they are drawn, the
transcript's included, since it is the one component; a call drawn as its name and input is already
cut short before it gets there (`Forge.Events.tool_summary/2`, 160 characters of its input), so it
is never long enough to clip. The whole is already on the page: an agent's text is drawn in full
here, where a list or the CLI's log draws `Forge.Events.summary/1`'s bounded line. **Live while the
job runs** (§ Motion and structure). With nothing waiting, the job running now is a quiet info chip
in the strip's right slot that opens its job page (`5d`; it is drawn in the dock above the strip for
now, § Not built yet) — on Changes and Docs only: Steps and Activity lead with the job's own row,
and the chip there said it again a line away. A conversation's job is not opened on the job page;
its Activity is where it is read.

**A snooze is two lines** (§ Snoozing): *you snoozed the approval in your queue until Wed 17:00 UTC*, *ana@example.com
snoozed the approval in their queue until they bring it back*, *you brought back the approval*, drawn on the ticket's
Activity and on a conversation's, one per item. Under the stream, **On the ticket** lists what happened to the ticket itself rather than in a job
— a decision and its note, a transition, a stick, a merge-queue event, a rename, **an admission by a
schedule** (*admitted by the schedule `weekly-cleanup`, due 2026-11-23, in ana@example.com's name*; a person's
own is the ticket's first line and not repeated), **a job extended, a
state run again with its note, a cap raised** — newest first. Each of the last three says who did
it, and so does every other row a person acted on now but a jump: their address, or `API · <token name>`.
**A jump reads as one**: *jumped from planning to reviewing, with no transition*, by whoever made
it as its row on Steps says it (*you*, *a member*, or the token's name), *(reopened)* when the ticket
was done, and the comment, bounded; a jump into the merge queue says so. On Steps it is a row of
its own between the visits either side of it, which a jump breaks into two steps even where it
returns to the same state. **That row is a sentence, not a visit**: set in the body face, since it
carries the comment a person wrote (mono is never for that, § Type), and with no chevron, because
it opens nothing.
**A take-over, a hand-back and a kept job's work are said in words too**: *took it over in planning to work
outside forge (via page)*, *handed it back to implementing (from planning, via api), 3 commits pushed
meanwhile: the short sha and subject of the first three — and the note after a dash* (the note is text, cut
only where the summary is bounded), and *kept the work of a job whose branch had moved*. Never the payload's
keys. **A push to a ticket's branch is recorded (`branch.pushed`) and not drawn in Activity**; the stuck
item of a moved branch names who pushed.
**Read a page at a time** (`ForgeWeb.JobStream`, `Forge.Events.Stream`): the newest 50 entries when the
view is opened, and the next 50 when the reader reaches the old end — the bottom here — which loads
on its own, without a press, under a quiet *Loading earlier…* line until it has arrived. *Load 50
more* stays under the stream as the fallback for when reaching the end does not load, and loads the
same page; at the start of the stream neither is drawn. A call and its result are one line
whichever pages they fall on. The Activity tab's count and the harness notices' count are counted
by the database, not taken from the rows held. The ticket's Activity holds its stream in a bounded
box of its own, so that loading more does not push *On the ticket* and the earlier jobs away for
good. **A job swept when its ticket was archived** (`storage.md` § Retention and archiving) shows one line, where the sweep stands among what was kept (the newest end, for a job not
reopened) — *Tool calls and harness notices were removed when the ticket was archived on 3 Dec 2026* — with
a link to each of its transcript files, each of which says *packed* (and links to the ticket's Unpack) or *removed* once the
archive has taken it, or *No transcript of it was recorded*. A job swept before the archive existed
(a `job.swept` with a number of days and no `archived`) keeps its older words, *… were removed 30 days
after this job ended*. It is drawn only
once the sweep has recorded that the rows are gone, never while it has not (a job reopened after its
sweep draws it beside its new rows). The conversation's Activity tab is this stream.

Activity also says what the platform's own events mean beside their type: the statuses a command
batch decided and its outcome, why the ticket stuck, which edge it took, and what each merge-queue
event means.

## The job page

`/tickets/:project/:number/jobs/:job_id`, `6e`, `21a`, `21b`. **A drill-in from Steps or Activity,
inside the ticket's frame**: the title is the ticket, the subline the job, and the strip the
ticket's, so the way out is the strip. The live chip still points at the job running now while
the person reads one that failed.

- **The outcome is the headline** — the declared outcome at the largest size on the page, the
  engine's beside it in smaller mono with a caption naming which is which, `budget_exhausted ·
  turns` per § The three axes — and under it, only when memory was the trouble, the warning line
  `capacity.md` § Memory describes.
- **Three figures on one line**: turns, usage in windows (the exact weighted tokens in its title),
  duration.
- **Where it ran**, where the page names its machine: *machine 4c2e91a0*, and *machine 4c2e91a0 ·
  windows* when the job's `os` is Windows (`jobs.os`, fixed when the job was created), in all three
  places the page draws it. A Linux job's line is as it was.
- **A command's page** (ticket 84, `worker-tier.md` § Looking into a copy), shows under
  its figures its **steps**, in order, each with its duration, the script among them and the uncovered
  time as *other*, so that they add up to the command's time on the machine; the longest is
  emphasised, and a step that did not happen says why (*no copy to start from*, *nothing kept*), never
  as a zero. A command with no step events says why: *not recorded: build-2's release predates step
  timings*, or *ran before forge recorded steps*. **Its log is shown live while it runs**, each line
  with its time since the command started in a narrow column, newest at the bottom and tailed as the
  stream is; opened mid-run it shows the output so far and then follows it, and a reconnect continues
  where it was. **A silence of 10 seconds or more between two lines is marked** (*+42 s*); on a phone
  the time is said once a minute, as the stream does, and the silences are still marked. After the
  command ends the page reads the same lines from the log and the blob of times beside it (the
  newest 1,000, with *▸ N earlier*), and the log file itself is unchanged. When the command's build
  was kept and the copy is still on its machine the page links **Explore this build**.
- **Stream · Manifest · Wrote**, a segmented switch, because the strip's tabs belong to the ticket.
  It is the page's one switch. The stream is the harness's events drawn as the transcript draws
  them, newest at the bottom, a bounded pane tailed while the job runs; its head says how far it got,
  and holds a quiet `raw log` toggle and — while the job has a failure — a mono button in
  danger ink, `✗ 2 failed · first ↑`, that loads back to the first (when it is older than what is
  held) and scrolls to it. **The stream is read a page at a time**: the newest 50 entries on
  opening, and the next older 50 when the person scrolls to the top (the old end of a stream that
  reads newest at the bottom), with *▸ N earlier* beside it as the fallback (*Load 50 more* on Activity); the raw log is paged
  the same way. Everything the page says about the whole job — its plan, the memory warning, the
  secrets it held, the failure count — is a query of its own and not taken from the page held.
  A swept job draws its one line (§ Activity) at the newest end, after what was kept. **On a phone the time is said once a
  minute**, as a small divider over the row that opens it, rather than on every row, where the
  same `21:50:56` nine times took a fifth of the width. The manifest is the pinned input manifest,
  led by **the prompt the job was given**, folded: it is an input like the rest. Wrote is what the
  job produced, each with its type's tile, opening its exact version where it is (§ Reading an artifact; a
  file that is not text is a link to its bytes) — a page's one row opens the
  page, and its member files are not listed beside it.
- **Its plan** — the agent's latest `TodoWrite` — **and its facts**, and **the earlier attempts at
  this state in this visit**, each linked. The facts name **the harness with its model**, `Codex ·
  gpt-5` (a command has none), and its usage, *converted from dollars* where the migration made
  it; **its runs** are listed under the plan, each in windows with the exact weighted tokens in its
  title. **A run lists its tokens per model** (ticket 120, option A of the page `workbench`): beneath
  its head line (`run 2`, its figure) each model has a head line of its own — its name, cut to the
  line with the whole in its title, and `· opus` where it has a class — with that model's share of the
  run in windows on the right (`0.45 windows`, `<0.01 windows` for a share of no whole weighted token,
  never `0 windows`; the exact tokens in its title) and, beneath it, its tokens by kind (`120k fresh
  input · 0 cache write · 3M cache read · 90k output`). The shares are the run's figure split by the
  parts' weight and add up to it exactly (`ForgeCore.Usage.split/2`). What no model name accounts for
  is a part of its own, last, *model not recorded*. A Claude model in no class has no class on its
  head line and, beneath its tokens, *in no model class: counted at the common weights* in warning;
  a Codex model never has it, nor has the unrecorded part. A run with no tokens per model (recorded
  before ticket 120 and not restated, or by an older worker) is today's single line of tokens by
  kind; a converted run has none and says so.
- **Access** (ticket 109, § Access), above *This job*: what the job reaches, may do and may push, who
  granted it and how, **Grant access** or **Change it** for every member and **Withdraw** for the
  granter and the project's admins; with an open request, what it asks and **Review and grant**.
- **Extensions**, oldest first, only when the job has any — no empty heading: who, when, the tokens,
  turns and time given (`+6M, +40 turns, +4h`), the cap raise that came with it, and the note drawn as text. Each run in the runs
  list says `extension N` when one started it and `started without its session` when the worker
  reported that a later run of a job an extension reopened ran cold (a job's first run has no session to
  resume and is never said to have started without one; **an extension's own first run no longer does**,
  it ends the job `error` and the page says so, § How a return starts). A restarted attempt's note is its arrival comment, which the
  *Manifest* pane draws under *How it arrived* (`#job-arrival`: where it came from and who took it,
  then the comment as text with its line breaks); a job that arrived from nothing — the ticket's first
  visit to its first state — has no such block, while a first state run again with a note has one
  (from itself, by a person). `extension N` names the run the extension was given to, and no later run of the job. **The ticket's allowance** is drawn as the figure in force once a person has raised it,
  `120 windows · raised from 100 windows` (`ForgeWeb.Format.allowance/2`), in the ticket's details and
  Changes' usage; the forms say the cap in the token grammar of their boxes.
- **The credential, to its owner** (ticket 105; option J-B of the `workbench` page): *this job*'s facts
  gain a `credential` row after *model* — **the name of the credential the job is on now**, drawn only
  to its owner, anyone else seeing no row, and a job with none (never started, or from before
  credentials) none. **Each run in the runs list says what it ran on**: *on {name}* for that
  credential's owner, *on another member's credential* for anyone else, nothing for a run recorded
  with no credential; a run a usage limit ended — whether a swap followed or the job went back to
  pending — says *stopped by its usage limit* (the warning icon before it is the stylesheet's) to everyone (read from the job's `job.rate_limited`
  events by their `run_id`, so runs from before 0.33 carry no label); a run that continues one an
  extension reopened carries that extension's label as well. **A swap's run starts at the swap**, so
  the page's *started* readouts show the swap's start. A credential revoked since is still named to its
  owner on the runs it paid for: what was spent is history.
- A job whose runs held project secrets has a *secrets* fact, a line per run — *`STRIPE_TEST_KEY`
  v2, `SENTRY_TOKEN` v1* — by name and version, **never a value**.

**On a wide screen** (`21a`) what it did is on the left and where it stands — plan, facts, earlier
attempts — on the right; **on a portrait screen** (`21b`) plan and facts are a band under the title
and the transcript takes the rest of the height. **On a phone the stream's pane hands the scroll on to
the page at its end** (as the command's log and the raw log do): the pane is most of what shows there,
with the plan and the attempts under it, and a pane that held the scroll left a thumb on it no way
down to them (December 2026: three turns of the wheel at the stream's end moved the page by nothing).

**A running job's page has Stop** (ticket 107; it reverses the earlier rule that there was none,
written when no operation stopped a run — *Stop now* has since been one). `#job-stop` sits under
the headline of a workflow job's page and of a command's, behind the in-place confirm in the
neutral tone, and is drawn only for a run of the ticket's current state that is running, on an open
ticket: not for an earlier attempt, a finished job or a done or cancelled ticket. Its sentence says
what it does: the ticket is put on hold, the run stops, and the state runs again when the ticket
is released. **It is a hold and a stop, nothing new**: `Operator.hold/2` unless the ticket is on
hold already, then `Operator.stop_now/2`, each a member's write read again for the person pressing,
recorded in Activity as what they are (`ticket.held` and `ticket.stopped`, with who). **A press names the run it was drawn
on**: the job is read again, and if it is no longer running — it ended, or a retry has since
started another attempt of the state — the press holds nothing and stops nothing, and is refused
in words by the headline (`#job-stop-refusal`, never a flash), so that a stale Stop on attempt 1
never stops attempt 2.
It stops what *Stop now* stops: ticket 89 (a stop never stops the job's systemd unit) is open and
is not fixed by it.

**The way forward's bar is on the job page** when the ticket waits on a person (ticket 107, `place:
:job`): the same bar and sheet as the ticket's own pages, drawn from the same facts
(`ForgeWeb.Operator.Ways.read/2`, which the ticket's page does not call because it holds them
already) and pressed through the same operations, each with the guard it has. It sits in the dock,
above the chip that points at a run going now. A job's page reads no diff, so an approval it draws
has no size in its words, and it is not a conversation, so it never draws *Talk* or an Accept.

**A command's page** is the job page with what a command has: its exit status as the largest thing
on it, the script as it ran, the argument vector as JSON — it reached `exec` as a vector, and
joined with spaces two arguments would read as one — the commit it ran at, its timeout, the job
that invoked it, and its log. **Beside its duration and timeout are two facts about its tree**
(`#job-figures`): where it came from — this ticket's warm build, naming and linking the command
that left it, the ticket's volume, the project's seed, or a fresh clone — and whether its build was
kept as the ticket's warm build, with the reason in words when it was not (`ForgeCore.WarmBuild`).
They are stored per command, so they outlive an unreadable log; a command run by a worker that does
not report them shows neither, which reads differently from *a fresh clone*. **While it waits for
the machine holding its ticket's warm build, its page says so** — *Waiting for the machine that
holds this ticket's warm build: up to two minutes, then any machine with room.* — and so does any
other wait the scheduler has recorded for it (a command's page showed none before).

## Access

Ticket 109, option C of the `workbench` page (`archive/109/workbench/`, the person's choice): **the
request is summed up where it is met, and the form is always one sheet from the bottom.** What an
agent may ask for and what a person may lend is `tokens.md` § A job's access; this is how it is
drawn. A conversation has the same, and what is different for it is said where it is.

### The words

One module (`ForgeWeb.AccessWords`, pure, as `TokenWords` is for the token list) words everything
below, and generalises `TokenWords`' capability and git sentences so that a grant and a token read
alike: **Reaches** (*its own project*, the projects chosen, *every project you are in*), **Write:**,
**Read:** (areas grouped by level, in the token list's words) and **Git:** (*its own branch*, *read
every branch*, *write one ticket's branch*, *push any open ticket's branch*, *also push main*). *What
the job holds now* is *Today it reads game only. Granting replaces nothing: it holds no grant yet.* or
*It holds Bo's grant: …*. Names a job wrote for a project or a ticket are drawn **as it wrote them**,
tickets as `#12 in sundive`; **every value a job or a person typed — a reason, a project name, a
refusal's comment — is text through the template and never markup**, and a reason longer than the
field allows is refused to the agent at its request and never cut on the screen.

### The grant sheet

Opened by **Review and grant** (queue, Talk), **Grant access** and **Change it** (job page, chat
details). Titled *Grant access to `<state>` #`<attempt>`* (*to this chat* for a chat). One form,
`grant-form`, in three groups:

- **It reaches** — *its project*, *chosen projects*, *every project*, with a picker of **the
  decider's own projects**. A grant has no ticket reach: a request that names tickets is drawn in
  words and marked *asked:* on this row, and is granted as projects or not at all.
- **There it may** — the seven areas, each *none · read · write* (Decisions *none · write*), with the
  token form's hints (§ Tokens).
- **Git: it may** — five rows: *Nothing beyond its own branch*, *Read every branch*, *Write one
  ticket's branch* (with a select of the open tickets in reach), *Push any open ticket's branch*, and
  *Also push main*, with its warning that it can merge to main and **that it applies only where the
  decider is a project admin**.

**No name and no expiry**: the job's end is its expiry, and the sheet says so. The sheet is filled
**from what was asked** when it is opened from a request, and **every row the decider moves away from
the request is marked *asked: `<level>`***; from **Grant access** with nothing asked it starts from
what the job holds now; from **Change it**, from the grant in force. The decider may change a request
in either direction and is limited only by what they may do themselves.

- **Grant and Cancel sit at the sheet's foot and stay in view while the form scrolls inside the
  sheet**, on the short phone (375×667) and with the keyboard up as well.
- **A requested project the decider is not in** is listed by the name the job wrote, unchecked,
  disabled and marked *you cannot grant this*, **in the same words whether the project exists or
  not** (`tokens.md` § A job's access): a request reveals nothing about projects the viewer is not
  in.
- **A grant past what the decider may do is refused in the sheet**, in words naming what they may
  not grant, and nothing is granted; the sheet stays as it was.
- **A half-filled sheet survives a reconnect** (§ A reconnect is not a reload), the form carrying an
  `id` and a `phx-change` as the token form does; **a second Grant of the same sheet grants once**
  (a nonce the sheet holds). **A reconnect restores the sheet for the request its form names**, only
  while that request is still open (decided meanwhile, it opens nothing and says so), and a form that
  named none stays unasked.
- **Any grant made while a request is open decides that request**, as asked or as changed.

### In the queue, and in Talk

An access request's item is § The queue › What each kind shows: **Later · Refuse · ◆ Review and
grant**, a field above for a word to the job (which a refusal sends as its comment). In a chat the
agent's turn has ended, and **Talk draws the request at the end of that turn**: the agent's reason,
*What it asks for*, and **Refuse** and **Review and grant** (§ Talk). The chat is then a queue item
waiting on its reader as any ended turn is, and its item shows the request in place of the reply.

### The job page's Access section

`#job-stand`, **above *This job***, visible to every member who can see the job, in a chat's details
the same (the sheet of the details on a phone, the right-hand column on a wide screen):

- **Reaches**, **may** (grouped by level, in the token list's words), **git**, and **granted by** —
  the person, when, and *as it asked*, *changed from what it asked* or *unasked* — with a line saying
  that what the job does through this is recorded as that person via this job, **and that it ends
  with the job**. A long value wraps and is never cut.
- **With no grant** it shows what every job starts with (*game, its own project · Read: everything ·
  Write: nothing · its own branch*) and **Grant access**. **With an open request** it also shows
  *asked `<time>` ago, parked until someone decides* with what it asks for and **Review and grant**.
- **Grant access** and **Change it** are offered to every member; each opens the grant sheet.
  **Withdraw** (danger, behind the in-place confirm of § The confirm) is offered **only to the
  granter and the project's admins**, and the next use of the job's credential is refused.
- **A parked job says why where a waiting job says why it waits**: *waiting for access*, on its page
  (`#job-wait`), in its step's line and on the ticket, from the one source that says a job waits on
  questions or on access.
- **The line a person must be able to read before granting**: while one grant is in force the job
  holds what that grant says and nothing else through MCP and the API, so *if the granter leaves the
  job's own project, the job loses its reads there too, until someone changes the grant or withdraws
  it* is said in the section.

### A chat

A conversation has the same Access section in its details and the same sheet. **A workflow step's
conversation, which has no details panel of its own, has one that holds Access and the link to the
ticket's details**, so that a phone can reach *Withdraw*. A grant to a chat lasts until the chat
closes, across idle and reopen.

### In Activity

The ticket's Activity, and a project chat's, draws **a line for each request, grant (with what it
covers, and *changed from what it asked* or *unasked*), refusal (with its comment), replacement and
withdrawal, with who did it**. An act done through a grant reads **`Ana · via implementing #2`**
(*via this chat* for a conversation), as an act through a token reads *via token*
(`ForgeWeb.Format.via/1`). These events are kept for good (`storage.md` § Retention and archiving); none has the
token's secret.

## Chats

### The list

**An ended chat is archived 30 days after it ended** (ticket 114; `conversations.md` § Lifetime).
Its page keeps its name, its messages and Talk, and draws a notice that its files are packed or removed
(the same words as a ticket's, § The details) with **Unpack…** for a member of its project (`:use`),
which opens the dialog of § Dialogs. A chat of a ticket is archived with the ticket and unpacked
with it, and on a ticket that is packed the *New chat ›* row says **packed · unpack to open a chat**,
linking to the ticket's archive notice: a conversation needs its files, so a packed ticket's chat
cannot be opened or spoken to until the ticket is unpacked.

`/chats`, `12c`. A top-level page: its title is the switch. A conversation that waits on a human is
already in the queue; `/chats` is for finding one again — the one about the parser last week, the
one still running whose page was closed.

**A list of conversations is ordered by when each was last used, and the project plays no part.**
That is the last thing said in it, by the person or the agent, newest first; a conversation where
nothing has been said yet — a workflow step's chat waiting for a machine, whose agent speaks first —
is placed by when it was started. It is one rule for `/chats`, a project's Chats and a ticket's,
because all three read it from one function (`Forge.Conversations.summaries/1`). `/chats` and a ticket's are one component,
titled by `Conversations.title/3`; a project's Chats (`7c`) draws its own rows, titled by the last
thing said in each, which is what tells one project's conversations apart. The **live** ones — holding a machine, waiting for one or running
on one, the set that gets *End* — are a section above, headed **Live · N**; the rest follow under
**Earlier**, drawn only when a Live section is. With nothing live there is neither heading and the
list is just the list; a section with nothing in it is absent, not empty, and with no conversations
at all the page says so in its own words. A row is the title (§ A chat), the project and the ticket step it
belongs to, its last line, and the time it is ordered by — a live row's in the colour of running,
with the running dot. The subline counts them: *1 live · 14 in all*. The list follows what is said without a
reload, woken by conversations it can show (`Events.subscribe_chats/0`: a message names its project
and ticket, and a list matches that before it reads anything) and, on a project's Chats, by a
change to a ticket of a project the viewer is in, which is what draws a workflow step's chat the
moment its ticket enters the step. A row moves as things are said, and a conversation starting,
ending or going idle moves it between the sections. **Nothing on a row says a conversation stopped**:
one whose machine was released — idle, the spend cap, a lost machine — is under *Earlier* as an
ordinary row, and one that was ended with *End* says *ended*. Because a row can move under a finger, *End*
names the conversation it will end — its project where the list names projects, its ticket, and
the start of the last thing said (`End parser #12 "why does…"?`) — and confirming ends the row that
was tapped, whatever has moved since. *End* is drawn on a live row that is not a workflow step's — a step conversation cannot be ended
— and is a quiet word in danger ink at the row's top right,
beside its time, not a button on a line of its own; asked, its sentence and buttons take the row's
width under it.

**The list's composer starts a chat in place**, in the dock, with a project picker beside it — this
is the one surface with no project to carry, so the one place a create affordance has to ask. The
picker offers the viewer's projects only (the one used last first), the event looks the name up
among those and nowhere else, and the operation refuses any other; a started chat opens. On a project's
Chats the composer is the same with the project fixed.

**A list row that navigates may still carry a control, beside it and never inside it.** The list
ends a live conversation from its row, because a live row is a machine running and the alternative
was opening it first. What a list may never offer is deleting a conversation: they are kept for
ever (`conversations.md` § Lifetime), and the affordance that exists is the one that stops it
costing something. Ending one does delete its *branch*, unless the branch would not merge cleanly,
so its confirm says so — the same rule, in the same words, on the list and on the conversation's
details, from one definition, so neither can understate it.

### A new chat

`/chats/new`, `12d`: the project (fixed when opened from a project or a ticket, which states which
and asks nothing — there is not even a hidden field, the view holds it), the secrets, **the
harness**, a switch defaulting to the project's and never folded, since it decides which model
and effort are offered (Claude Code's from the workers and credentials; Codex's model typed, its
effort from the levels the machines offer for Codex), then the model, effort, memory and cores
folded to one line — *Machine · 8GiB · 4 cores*, the platform's
figures until one is typed — because they are rarely changed; the fold opens on its own while any
of them holds something, and **last the first message**, directly above *Start the chat*: it is the
field a person finishes on, and Enter sends from it. *Start the chat* is the dock's. *Ask about this* on a ticket links here with the reference in the first message.

**A conversation's secrets are chips, none picked**, only when the project has any: each secret's
name, and two sentences saying what picking one means — *Set in its environment by name. Anyone in
this project can ask it what they are* (`secrets.md` § Conversations). A name deleted between
drawing the page and submitting it is refused by name, and the conversation is not started without
it.

### A chat

`/chats/:id`, `15a`–`15f`, `18e`. The top bar: the conversation's title over its subline (its
state, *responding · turn N*, *waiting on you*, *idle*, *waiting for a machine*, or *ended* — never *stopped*),
and its project or ticket on the right. **A conversation has no stored title**: it is called by the
first line of what the person opened it with, a workflow step's by its ticket, and one with nothing
said yet *Chat* (`Forge.Conversations.title/3`) — on its page and on every list. **One opened with
files alone is called by its first file** (`Screenshot_20261121-222859.png`, not *Chat*): the first
line of what was said is the first message's text, or, when that is blank, the name of the first
file that came with it (`Forge.Conversations.opening_words/1`), as text like every name on these
pages. Tapping the title
drops **the details** (`15e`): its facts, **the machine it holds** — its provider, memory and
cores, to every member; linked to the machine's page only for the machine's owner, because the
machines pages are the owner's (`identity.md` § Workers); none when it holds none — the usage
lines written out, what it has spent, the secrets it holds by name (*holds `STRIPE_TEST_KEY`*, and
for one picked when it was opened and deleted since, *`GONE_KEY` was deleted and this conversation
no longer holds it* in warning, from its latest run — `secrets.md` § Conversations), **Access**
(ticket 109, § Access: what the chat reaches now, a request waiting, **Grant access**, **Change it**
and **Withdraw**), and **End it**
with its confirm and the ending rule in its words — on an ordinary conversation that has not been
ended, and never on a workflow step's, which ends with its step or its ticket. Views: Talk · Changes · Docs · Activity.

**The details gain a `credential` row after *spent*** (ticket 105; the details sheet on a phone, the
facts of the right-hand column on a wide screen): **the name of the credential the chat is on now**,
drawn **only to that credential's owner** (`credentials.user_id`) — a node admin who does not own it
is not its owner here, as on the usage panel — and no row at all, not an empty one, for anyone else
and for a chat on no credential yet. The name is text, never markup; one up to the 100 characters a
name may have is cut with an ellipsis at the column's edge and given whole in the element's title
(`credentials.md` § Swapping a credential in place). Option C of the `workbench` page
(`archive/105/workbench/`).

**The merge is a neutral decision row** (`18e`): `⑂` the branch, its size and commits, Merge in
outline, because nothing is waiting on anyone. Its panel shows the commit message read-only and
Merge. **Where no `commit-message` version exists the row says there is nothing to merge yet and
draws no button**, since the merge would be refused (`conversations.md` § Commits). **Where the
branch does not merge cleanly**, the row's meta says so in red and its button reads **Resolve ›**
and goes straight to Changes — no panel, since a panel with Merge disabled and a link onward was two
taps more for an act that would be refused — where the conflict is drawn with its two ways out as
rows (`15c`): *ask it to rebase* fills the composer with the request and the paths, so what is sent
can still be edited, and sends nothing; *take it by hand* is the `git fetch` of the branch from the
project's clone URL, with a copy button. The composer is drawn on Changes as well as Talk for that.
**On a wide screen** Changes stops being a view: the branch, its commits, its commit message,
*Merge into main* and the facts sit in the right column beside the conversation (`15f`), the
Changes tab and the merge row are not drawn there, and a merge refused from that column says why in
it; on a conflict the column draws the two ways out where *Merge into main* would be. End it stays in the details. The column is
as wide as the person has dragged it (§ Three layouts).

**A chat about a ticket whose own-workflow switch is on offers a second merge, in the same row** (ticket 108, option 2A of `workbench`;
`own-workflow.md` § A chat merges into the ticket) — **never a second row**. The row's meta says that the branch merges cleanly into
`ticket/<n>` and into the default branch (*merges cleanly: ticket/<n>, main*), or which one it does not. With two targets those
facts come before the count of commits, so that what a phone cuts from the end of the line is the count. **Merge** drops the panel, which asks where and ends with two buttons:
**Into main** (secondary) and **Into ticket/<n>** (the row's colour). It costs no height on a phone. **On a wide screen** the right-hand column has
**Merge into ticket/<n>** under **Merge into main**. Where the merge into the ticket is refused (a job or command of the ticket live, the
ticket queued, merging or waiting for an approval, done or cancelled, the merge conflicting; a step's own chat does not count against itself), the
panel says why in a line and **Into ticket/<n>** is disabled while **Into main** still works; a refusal the server makes after the press is said in
the panel (or the column) the same way. **Resolve ›** replaces Merge only when neither target is clean. **With no `commit-message` the row still offers
Merge while the switch is on**, with **Into main** disabled and a reason line (a choice the refinement does not draw: the merge into the ticket needs no commit
message), where today it draws no button. With the switch off the row, its panel and the column are exactly as above.

### Talk

`15a`. The transcript, pinned to the bottom per § Motion and structure, then from the bottom up:
the composer, the now line, the plan band, and any open question's card.

- **A request for access is a card at the end of the turn that made it** (ticket 109, § Access): the
  agent's reason as text, **What it asks for** and **Refuse · Review and grant** (the sheet is the
  one the details open). It is drawn from the conversation's fold as a role of its own, not a
  message, so it is there after a reload and on another device; once decided it reads *granted* or
  *refused* with who and the comment, and the decision reaches the agent as a message sent in the
  decider's name and beginning `[Access]`, because `Forge.Conversations` has no message authored by
  the platform: Talk draws it as the decider's (`conversations.md` § Asking for access).
- **Talk is read ten turns at a time.** It opens on the latest ten, pinned to the bottom, and loads
  the next ten older when the person scrolls to the top, under a quiet *Loading earlier…* line,
  with a button as the fallback; the first turn shows neither. A turn is never split across pages
  and the open turn is always whole. What Talk draws from outside the turns it holds — the plan
  band, the now line, an open question's card, the heading — is a query of its own. A swept
  conversation's line (§ Activity) stands after the last thing said.
- **A usage limit that was gone round is one line** (ticket 105): where a usage limit cut an answer off
  and the chat went on, on another credential, the Talk draws one line in warning ink at the point it
  happened — after what the cut-off part did, before what the continuation does — *usage limit ·
  continued on {name}* to the new credential's owner and *usage limit · continued on another
  credential* to everyone else (the warning icon before either is the stylesheet's, as for every
  warning-coloured word, not part of the text). It is a line and not a message: the messages re-sent to the agent
  are not drawn a second time. It is drawn from what is recorded (`job.credential_changed`), so it is
  there after a reload and on another device, and it is in the chat's Activity as *moved to another
  credential*. **While the worker waits for an answer the now line reads *limited · switching
  credential* (led by the warning icon, which the stylesheet draws for every warning-coloured word)** instead of *rate limited, resumes …*, and reads as before when the answer is *no
  credential* or the wait ends; the words fit the now line beside the plan count and Stop at 375
  pixels.
- **The transcript is the turn in the order it happened**, not one message per speaker. A turn
  is its text blocks with the agent's actions between them, read from the event log in sequence.
  Each text block is its own bubble — the person's and the agent's told apart by side and ground,
  a run of one speaker's bubbles headed once (*you · 3m*, *agent · turn 4*) — and two blocks are
  two things said on either side of some work: joining them ran the last sentence of one into the
  first of the next.
- **A question the agent asked is said in its bubble, not shown as its block.** Each ` ```question `
  fence is drawn as a quote of what it asks and its options' labels; the answer is the question
  card in the dock. A fence the document's parser does not read as a question (one inside another
  fence) stays as written.
- **Actions sit between the bubbles**, unboxed, one mono line each, in info per § Colour:

  | Call | Line |
  |---|---|
  | `Edit`, `MultiEdit`, `Write`, `NotebookEdit` | `✎ path +n −m`; expands to the change as a small diff |
  | `Bash` | `$ command` and `✓` or `✗`; a failure shows its excerpt's first lines unasked |
  | `Read`, `Grep`, `Glob`, `LS` in a row | one line for the run — *read 6 files · searched 2×* — expanding to the list |
  | `TodoWrite` | the plan band, redrawn in place rather than repeated |
  | `Task` | `⤷ description`, the subagent's own calls (by `parent_tool_use_id`) folded under it |
  | `WebFetch`, `WebSearch` | `↗ url`, `? query` |
  | anything else | `name` and its summary as the job page draws it |

  Any result with `is_error` is in danger with its excerpt shown. A retry or a rate limit is not a
  line: it is what the now line says (below). Notices, `control` and `delivered` are not drawn, per
  § Motion and structure.
- **A line of the platform's own, where the turn it is about stands.** The transcript is what the
  two sides said, with one exception: a turn whose work did not reach the branch
  (`conversations.md` § Commits). One warning line, the warning icon and a sentence, unboxed, after that turn's
  last bubble — and wearing **neither speaker's heading**, because the platform said it and a turn
  that only acted has no bubble of its own to put it under. It is not a harness `notice` event,
  which is still not drawn. It can only appear on a turn that has *ended* — it is what closing the
  turn found — so it never interrupts a reply being spoken; and it ends the agent's run, so whatever
  the agent says next is headed again.
- **Live, every line; finished, each run folded.** While a turn is open its action lines appear as
  their events arrive. When it ends, each run of actions between two text blocks folds into one
  line — *11 actions · edited parser.ex, lexer.ex · mix test ✗→✓* — that expands in place. An error
  in a folded run keeps its line visible, so a scroll back through the transcript is the
  conversation plus whatever went wrong.
- **A message keeps the line breaks it was written with.** A chat message is not a document: a
  single newline is a break, where Markdown would join the lines into one paragraph. On a phone,
  Enter is how a line is ended, so a transcript that drops single newlines drops the shape of every
  message typed there. This is a rule of the transcript's styles (`.msg`); § Documents says the one
document that keeps it too, the ticket's text.
- **The plan band**, while a turn is open: the agent's latest `TodoWrite` list folded to its current
  item, with a progress track, so where the agent is in its own plan is visible without scrolling;
  it opens to the whole checklist. While it is drawn it is the plan: the open turn's `TodoWrite` is
  not drawn in the transcript as well, and an ended turn keeps its own.
- **The now line**, while a turn is open: the call that has no result yet, in words — *running mix
  test*, *editing lexer.ex*, *reading router.ex* — or *retrying (2 of 10)*, or *rate limited,
  resumes 14:00 UTC*, or what memory is doing when that is the latest thing the turn reported —
  *a process was killed for memory (1 OOM kill · peak 2.0 GiB of 2 GiB)*; with no call in flight,
  while the agent is writing, an ellipsis. Static text, nothing pulsing, with **Stop** on the line.
  **Send never changes its name and never interrupts**: a message sent while the agent works waits
  for the turn's end, whatever it carries, and the form has no `interrupt` field
  (`conversations.md` § Turns). The redesign's *Interrupt and send* is gone. **The plan
  and the now line are one row** above the composer at every width — `3/5 ▾ running mix
  assets.build … Stop` — the band giving its current item's words to the now line below a wide
  screen, where both drawn in full were two bands for one fact (`15f`).
- **A queued message says so, and carries the way to interrupt.** A message the agent has not taken
  yet is drawn at the bottom of the conversation, and its bubble is headed *you · queued* (every queued
  bubble, not only the first of a run), and **it stays under the agent's reply until the agent takes
  it**, then stands where it was taken. **The oldest queued message carries one button**, *Interrupt
  to send now*, while a turn is in flight: it stops the agent's turn, keeps the partial reply, and
  every queued message is then taken together, in the order they were sent. Its words say what it costs — it
  stops the agent's turn — and on a phone it is a target of at least 44px. Later queued messages
  carry none, because the button takes all of them; a message waiting for a machine to start has no
  turn to interrupt and carries none; and the button is gone once the bubble no longer says
  *queued*, which is read from the event log (`job.harness.delivered`, or the next `job.started`), so a
  reconnect or a reload draws it again. A tap acts only on a message still queued: if the agent has
  taken it by then, it interrupts nothing. **Stop** is as it was and discards nothing that was sent.
- **A message may be files alone**: a bubble holding only its *Attached* line, the names linked to
  their versions as under any message (§ Attaching files).
- **The question card** for the last message's questions docks above the composer while it is open,
  so the answers are under the thumb: every question the reply asked and one Send that posts them
  as a single message (§ The question card). The composer stays for anything the card does not
  hold. **A chat's card draws no way to attach**: files go in a message from the composer under it
  (§ Attaching files), where the dock used to draw two.
- **The composer** is the `Composer` primitive in the 64px dock: a 48px field, fully rounded, that
  grows from one line to six and then scrolls inside itself, with send as a 40px round icon button
  inside it — never a filled button — labelled for assistive technology — **and, on the left, a
  round paperclip of the same size that attaches files** (§ Attaching files), mirroring send, so a
  thumb reaching for a corner cannot hit the wrong one. With nothing attached it adds no height: the
  dock is as tall as it was before files, and only the list of files chosen (just above the field,
  three rows and then scrolling) makes it taller. **Enter sends where the
  primary pointer is fine; on a coarse pointer (`(pointer: coarse)`) Enter is a new line and only
  send sends**, because a phone keyboard has no shift-enter and a composer that cannot take a second
  line cannot take a message. The hint names the gesture that applies and is drawn only for a fine
  pointer. This holds everywhere a message is typed. A box that is one field of a form holding more
  — a question's own words, a decision's note — is the same box with Enter a new line at every
  pointer and no hint (§ The affordance rule). **The composer only replies**: no decision is ever in
  its row.
- **A conversation whose machine was released** (`15d`, a deviation from the vendored screen,
  which draws a stopped conversation with Reopen) **is drawn as one holding a machine**: its
  composer stays, its transcript is not dimmed, and nothing says it stopped. Sending is how it is
  carried on, and while it waits for a machine it says so with the scheduler's reason. **There is
  no Reopen anywhere.** The one exception to *nothing says it stopped* is a machine that stopped
  to update (`worker-tier.md` § Updating a permanent machine): while the update is the last thing
  that happened to it — a person's message since, or a machine lost since, ends the note, because the
  update's own `chat.ended` stays in its events for good — its subline adds *— its machine stopped to update; a message carries it on*, because nobody
  chose that and the person would otherwise not know why the agent went quiet.
- **An ended conversation** is read-only for good: the transcript, a line (`#chat-ended`) saying
  when and by whom it was ended and what became of its branch — deleted, or kept, with *Merge*
  where it was kept — and no composer, no answer rows and no Reopen. A message sent to it anyway is
  refused in words and records nothing.
- **A reply lost with its machine** is one quiet line (`#chat-lost`) after the last thing said —
  the person's message, or an agent's reply no turn had ended — *The reply was lost with its
  machine; send again to carry on.* — and the composer stays.

## The Accept area

A chat step's Accept, `16e`–`16i`. A ticket resting in a **chat step** (`workflow-grammar-v1.md` § Chat steps) says so in
its Steps — *This step is a conversation* — with a link to it, and **the conversation's page draws
the ticket's frame**: its title is the ticket (and opens the ticket's details, § The details), its foot bar the step's Accept, and its strip the
ticket's, with Talk the conversation and the other views leading to the ticket's (`?tab=`); the
conversation's own `?tab=` is not read there, since those views are the ticket's, and its subline is
the ticket's own — number, the state's mark and name, its status when not active — with the step's
visit after it. Both
pages draw Accept from the same component and the same state: `ForgeWeb.Components.StepAccept`
drawn from one read model, `Forge.Steps.view/2`.

**Before the step's document has its first version there is nothing to accept** (`16e`): no bar,
nothing amber, the screen is the conversation. **Once v1 exists the bar appears** (`16f`), on every
view of the ticket — Steps, Changes, Docs, Activity and the conversation's Talk — **beside Talk**
(ticket 107: *Talk*, **Other ways ▴** and *Accept, go to planning*, the button on Talk itself having no *Talk*
beside it, since it is there). With one outcome open Accept is the forward way and is one press; with
several there is none forward and none preselected, and the bar is *Pick a way forward ▴*, which
opens the sheet to pick the outcome. It updates to each new version. **Accepting with questions open
opens the sheet on the outcome** (`16g`), since the warning must be read, and the question card
folds away behind it, since answers no longer count once the step is accepted.

The sheet lists each document the step declares, and any an outcome approves that it does not, with
its latest version, whether it is written, and whether this visit's conversation wrote it or it is
from an earlier visit (or, for one the step does not declare, an earlier step). A step with one
outcome shows no picker; a step with several shows each outcome as a choice row saying where it
leads and whether it counts as approval, **with none preselected and Accept disabled until one is
picked** — and until then the sheet's button reads *Pick a way*, saying why it does nothing rather than naming
an act it cannot take. The handoff preselects one; this keeps the earlier rule, because the outcome decides
where the ticket goes and a default is a decision taken for the person. With questions open it
warns *N open questions will stay unanswered* and offers *Answer first* (§ The way forward). The
form carries the version number of each document as it was drawn, in hidden fields, so what is sent
is what the DOM showed; a newer version since refuses it and redraws.

States, each saying what to do rather than going blank:

| State | The bar and sheet say |
|---|---|
| Nothing produced yet | no bar; the Steps line names the documents expected, and that they appear as the agent writes them. **In a phone's dock the sentence is not drawn** (*Nothing to accept yet. Expected: … They appear as the agent writes them.*, which took two lines of a screen the conversation needs); above the phone layout it stays |
| A turn in flight | the bar, its button disabled, and that it is waiting for the reply to finish (at every width) |
| Ready | the documents with versions, the outcome rows, Accept |
| Refused | why in words, inside the sheet (no version of X, the step has moved on, the outcome has no edge or its `max` is spent, a newer version arrived) and what to do |
| Every way out blocked | no outcome can be taken now, and for each one why: no edge, `max` spent, or an approved document nobody has written; no button |

The outcome pick and an open confirm live in a form with an `id` and `phx-change`, so they survive
a reconnect (§ A reconnect is not a reload). Outcome, state and document names are text, cut to the
line where they stand alone and wrapped (`overflow-wrap: anywhere`) where they sit in a sentence. A
step waiting for a machine, a slot, a credential or a missing secret says why on both pages: under
the step in Steps, and in the conversation where the reply will appear. Steps draws an accepted
step's outcome as a job's row does.

**On a desktop** (`16h`) the bar is at the foot of the content's column, the
question card keeps the split pane at the bottom with its own Send, and the two never touch.
**On a wide screen** (`16i`) the document opens beside the conversation instead of over it, with
the passage behind an open question highlighted, and Accept's sheet is drawn from the foot of the frame. **Both pages draw
the same document beside the view** (`StepAccept.aside_doc_name/1`): the first of the step's
documents that has a version — its own ones come first, then those an outcome approves — at its latest version on the ticket — so going from Steps
to Talk never adds or removes the column. **Only while the step has its bar**: a visit that is over
(accepted, moved on) draws no column on either page. The column is the person's to resize (§ Three layouts).

## The project page

`/projects/:name`, `7a`–`7h`, `21c`–`21e`. The project's own page: its top bar is the project's
name over *12 open · 2 waiting on you*, with **`+ New`** in the right slot; tapping the title drops
**the details** (`7f`); the views are **Tickets · Backlog · Merge · Chats · Workflow · Proposals**. **Backlog is a page of its own** (§ The backlog page), reached from the same tab; on the wide layout (≥1440), where no view tabs are drawn, the action row has **Backlog ›** and the side column no longer holds milestones.

**There is no board.** `/board` — every project at once, a column per state — is gone, and so is
the project page's own board. What the board answered is answered by Tickets, which says what each
ticket is doing, and by the Workflow view's map, which puts the open tickets on their states. Its
four-row cap, its lanes and its "N more" went with it.

### Tickets

`7a`. **Every open ticket, as one list: what waits on you first, then the rest by last change.**
A row is three lines with 14px around it: the number, the title and how long ago it changed —
left out when what the ticket is doing already carries an age (*stuck 25m*, *waiting 12m*,
*running 4m*), so one age is never said twice; a compact workflow track, the state, what the
ticket is doing and — on a phone only once it has spent more than half of what its workflow allows
it, in the warning colour — its usage so far (a figure the same on every row was noise, and what
spilled a row onto a fourth line); and the most recent thing that happened, in words — the agent's latest line, or the decision a waiting ticket
needs, at full strength. Colour follows meaning only: amber waits on you — a stuck ticket included — and info is running; the row of a ticket waiting on you carries the amber edge. A paused ticket says
`paused · spend` where its activity would be (`capacity.md` § Four exhaustions). A queued ticket
says *queued 2/5*. History — done and cancelled tickets — folds beneath, led by a `▸` that turns
when open. The switch above is **All · Waiting · Running · On hold** with counts in bubbles, and *Running*
means a job running now — not a ticket queued to merge or waiting for a machine, which the map
draws with the running ones; a ticket on hold is in it only while a run it started before the hold
is still finishing. **A ticket on hold is drawn below the rest, quietly** (*on hold*, in the muted
ink with a dashed mark, never amber and without the waiting edge), **whatever waits on it**: a held
ticket's decisions are not queue items (§ What the queue counts), so one with a blocking question,
a pending approval or a stuck flag is no more under *Waiting* than one with nothing, and a held
stuck ticket reads *on hold* and not *stuck*. Its latest line says what waits, in the queue's
kicker words (*approval · 2 blocking questions*). It is in *Waiting* only for an ordinary
conversation about it, which is an item. **The list is unchanged by a snooze**: a ticket the viewer has snoozed an item of keeps its *Waiting*
row and the filter's counts (§ Snoozing), and only the project page's subline count drops. A row names the ticket's milestone where
it has one, marks a **high** or **low** priority (a normal one is not marked) and says **waits on #N** for each dependency not yet done. The table's usage is a right-aligned figure.

### The backlog page

`/projects/:name/backlog` (ticket 127, option A of the `workbench` page; it replaces the Milestones
view, whose address `?view=milestones` now leads here). **One long page, a full page and not a view
squeezed beside Tickets** — the Milestones view sat in the side column from 768px and its rows'
buttons and select left a title one character wide (`grafik.png`). It has the project's title row
and tabs with Backlog selected, then: *New milestone* at the head; **every open milestone as a
full-width card**, the current one first and the others in their order; the tickets in no
milestone; the closed milestones folded at the end, each reopenable.

A milestone is a named goal of one project — a name (at most 80 characters), an optional description
(at most 2,000) and **no date**: nothing would act on one, and a date nobody maintains is wrong
without anyone noticing. It is first-class rather than a label, and **gets no state of its own**:
open, closed and *current* already give the mechanic. A card shows its name (a link to its page),
*current* where it is, its description, **a progress bar** with today's figure under it — merged
tickets out of its open and merged together, cancelled counting towards nothing (*14 of 19 merged ·
4 on hold · 1 in flight*) — its open tickets under **High**, **Normal** and **Low**, a count each
(a group with no ticket is not drawn), and its merged tickets folded beneath. A milestone is never
deleted, only closed: closing moves its open tickets to the bottom of the no-milestone list, keeps
its merged and cancelled ones, and unmarks it if it was current; reopening brings nothing back. At
most one open milestone is *current*, marked by a person and independent of the order.

**A priority groups every priority order** — each milestone's and the no-milestone list's: high
before normal before low, then the person's order within a group. A ticket whose priority changes
goes to the bottom of its new group; moving or dragging one changes its place within its group only
(`Forge.Milestones.move_ticket/3` refuses a `before` in another group). Priority does not touch
which job gets a machine first.

**A ticket's row is one title and one line of facts.** The title is two lines at most, then cut; the
line under it is the state, *on hold*, what waits on a person, and **waits on #N** for each dependency
not yet done — with *#N is placed below it* when it is (the order is
never rearranged). The row's actions are **Release** (on a held ticket; disabled, with the reason,
when it never started and waits on another; a taken-over ticket reads *taken over · Manu* and
**Hand back** instead) and **⋯**, whose menu holds **Top**, **↑**, **↓**, **Move to**, **Priority**
and **Depends on**; the drag handle stays. **No action ever narrows the title to less than its own
line**, at any width (below 768px the title has the row's whole line and the actions stand beside the
facts under it), and `phone_fit_browser_test.exs` measures it. Each priority group is its own
sortable list, so a drag cannot leave its group, and **Move to** is how a ticket changes milestone.
A drag ends in one event, and the server's reply says whether the order stands: where it was refused,
or changed nothing, the browser puts the order it drew back.

**The top ticket of a milestone** is the first in its priority order that is on hold, not taken over,
and either started or waiting on no dependency — the first such high one, else normal, else low. It is
what *Release the top ticket* on the milestone's page releases.

**A finished milestone offers to close**: with no open ticket and at least one merged, its card
draws a band, *Everything in it is merged.*, with **Close milestone**. Nothing closes it by itself; one
with open tickets, or with none at all, offers nothing.

*With nothing to show*: a project with no open milestone says what one is for and offers to create
one, above its tickets in no milestone; where every one it has is closed, it says so and that one can
be reopened below; one with no current milestone says none is marked and how to mark one; a
milestone with no open tickets says how a ticket is put in it. *Two people at once*: the page
updates for its own project's milestone writes (`Events.subscribe_project/1`) and for the queue's
`{:queue_changed, project_id}` of its own project only — it never answers the global tickets topic, so
it is not another page that rebuilds on every ticket change; a move is relative to the order read
under a lock. A half-typed name or description survives a reconnect, and a drag cut off by one
moves nothing.

**The drag is a colocated hook on pointer events**, not HTML5 drag and drop, which is poor on touch,
with no dependency; it pushes one event on pointer-up and cancels and restores the order when the
socket drops. The move buttons are not a fallback: the person chose both ways of ordering.

### A milestone's page

`/projects/:name/milestones/:id` (option M), reached from the milestone's name wherever it is drawn;
an id that is not this project's answers Not found. Its name and *current*, its description, its
progress bar and figure **with the tokens its tickets have spent so far** (drawn as `capacity.md`
draws usage), **Release the top ticket (#N)** — absent when there is none —, its open tickets grouped
by priority with the same rows as the backlog page and its merged tickets folded. A finished
milestone draws the close band. Rename, describe, mark current, close and reopen are here as on the
card.

### Merge

`7b`. **The merge queue**, in order, under its own name (never "the queue": that is the page of
decisions): the place as a quiet 13px rank numeral, then the ticket's number and title (wrapped
and cut at two lines, markup shown as text), its state in mono (so *integrating* while it is) and
what is happening to it or what it waits for in a sentence — not the place again, which the rank
says — and **Take out** behind the same confirm as on the ticket. Beneath, **recent
merges**, which answer "did it land?" without opening each ticket, each sha plain mono. Empty, it names the edge that
would fill it when the repository's workflow queues one, and otherwise says only that nothing is
waiting.

### Chats

`7c`. **The project's conversations**, in the order and the sections of § Chats, every one drawn:
nothing folds away. A row is named by **what the conversation was opened with** — the string the
Proposals view names it by — with its last line beneath (a row named by its last line could not
be told from another that ended the same way; one with no opening yet is still named by it), and
its proposals are counted on it — every proposal the conversation wrote, decided or not. Turns and
spend are left out while they are zero. The composer starts a chat in place with the project fixed, and the page then
opens it. A plain conversation has no state, so without this a chat would be a thing you
can start from the page and then cannot find from the page.

### Workflow

*A ticket on hold is drawn on its state as a ring in the muted ink (`:held`, with its legend entry),
not a filled dot.*

`7d`. **It shows the workflow and never edits it.** A workflow is `.forge/workflow.yml` — or one
file per ticket type under `.forge/workflows/` — in the project's own repository, read at the
ticket's base commit and pinned at admission, so it versions with the code it governs and there is
nothing for a form to edit (*Edited by pushing, not here*). What the view shows is the
*repository's current* workflow — the one the **next** ticket will pin — which is not necessarily
the one an open ticket follows, because every ticket pinned its own at admission. On a project
whose workflow has just changed those differ, and saying which is which is the point rather than a
detail.

It is headed **How a new ticket moves**, with the pinning said once as small print under it.
**An update step is the platform's own work**: its flow row says *brings the branch up to date with
`main` · conflicts go to `resolving`* (or *a conflict sticks the ticket*), and its map box is drawn
with the `↻` mark and a dashed border, saying *up to date with main* and *conflict → resolving* with
the whole sentence on hover; its conflict edge is drawn as a merging state's is.
**A vertical flow on the line-and-dot Steps uses**, so the two read alike: each state with its
topology mark — in ink, not the running blue, since a workflow's states are not live — how many
open tickets rest there (the phone has nowhere else to see it), its job in words (*runs
triage.md · writes triage.md*), its budget in turns, windows and the time each run may take (`240 turns · 1.5M · 2h`, the engine's two hours where the workflow names none; nothing for a chat step, a command state or a person's), and where it goes on
which outcome, with approvals and queueing in the link colour. **A state whose job runs on Windows says
so first in the words that say what its job is**, on the map's box and in the phone's flow: *on Windows
· runs parity.md · writes parity.md* (`WorkflowMap.job/2`, `job_words/2`; the state's `os` resolved
nearest-first, `workflow-grammar-v1.md` § Operating system). **A command state says it the
same way when every one of its commands runs on Windows**; when only some do, each of those is marked
`(Windows)` beside its name and the state is not. **A state with no job is never marked**, whatever
`defaults` say: a person's step and an end have nothing to place. **The mark stays first in the box**, as
looked at on the fixture (`bin/look --setup windows`): the box cuts its line at 24 characters, so a Windows
state's *→ parity.md* is cut and *on Windows · runs parity.md · writes parity.md* is its `<title>` (the
phone's flow has the whole sentence); the budget line is already full (*20 t · 0.20 windows · 2h*), and a
mark at the end of the line would be the first thing cut. Commands an agent may invoke are not drawn on this
view, and ticket 101 does not add them. **Types are a segmented switch**
with each type's open tickets counted in it, **showing first the ordinary type with the most open
tickets** (the first alphabetically drew a map of two dots on a project with six tickets of
another type), each under its name and description, a type that does not parse showing its reason; what
`.forge/workflows/` holds that is not a type is listed with why, since it blocks nothing and would
otherwise be invisible (`ticket-types.md` § The project page). The release workflow is one of the
types, and says it is the release.

**Schedules** are drawn in each type's section, under its name and description and above its flow
(`docs/design/schedules.md` § The pages): one row per schedule the file declares — its name, its
cron line with what it means in words (*every Monday at 06:00 UTC*), its title, **the next time it
fires in the reader's own time** (a `<time>` the browser's hook rewrites, with the UTC text as the
fallback and *in 2d 3h* beside it), *on* or *off* and, when on, *Switched on by ana@example.com, 3 days ago*,
the ticket it last admitted (linked), what it admits as a disclosure — **the body drawn as Markdown**
(§ Documents), single newlines kept, sanitised as a document is and resolving nothing (§ References),
on `--surface-2`, one step up from the `--surface-1` card it sits in, since on `--surface-1` it could
not be told apart — and its problem in the warning notice. **A project admin sees the switch** — *Switch on* behind a confirm in the neutral tone (§ The
confirm), and a plain *Switch off*; a member sees the state and none. A refused switch (no longer an
admin, the schedule left the file meanwhile) is drawn in place, under the row it was about, and
nothing changes. **A type whose file declares none says how one is added** — *No schedules. A
`schedules:` key in `.forge/workflows/chore.yml` would admit a ticket of this type on a clock.* —
and the release type says nothing of the kind, since it may not have one. **A file that does not
parse** lists the schedules that are on, by name, with the file's reason in the type's own notice.
A long name, title or cron line wraps, and markup in any of the three is shown as text. An alert's link carries
`type=`, so the page opens on the type holding the schedule.

**On a portrait and a wide screen the workflow is a map** (`7g`, `7h`): a box per state with its
job and budget (`240 t · 1.5M · 2h`), states joined left to right in declared order, skips and loops drawn as arcs, and
the open tickets as dots on their states, counted in figures in the box and each dot named on
hover — which is what the board used to show at a glance.
Clicking a state filters the tickets table. It is drawn on the server, as SVG, from the parsed
workflow.

**How the arcs are drawn** (ticket 48; the handoff drew one skip and one loop, which is why a real
workflow's overprinted). **Each pair of states is one edge**, however many outcomes lead along it,
labelled `on a, b` with every one. **A loop back is an arc below the boxes and a skip forward one
above, each at a depth of its own wherever its span overlaps another's**: a 20px band apiece, a
shorter arc inside (shallower than) a longer one it overlaps, so nested arcs never cross. **An
arrow to the next state is the straight, unlabelled one only when `done` is its sole outcome**; with
any other outcome — `reviewing → presenting` on `done` and `budget_exhausted` — it is a low arc
above, among the skips, and no straight arrow as well, because its label cannot fit the 40px gap.
**A state's transitions to itself are not arcs**: its box says `retries on 2 outcomes` and names
them on hover. The labels, `back` and `skips` dropped (the side says which), sit inside their own
arc, are never over another label, an arc or a box, and one too long for the room its arc has is
cut with “…” and named whole on hover. **The map grows taller, not wider**, and scrolls sideways
past the page, boxes at their size, as before.

### Proposals

`7e`, `8a`–`8g`. **Proposals are the project's decisions** (`ticket-proposals.md`). A proposal recorded after ticket 127 is
decided in the queue (§ What each kind shows); **this view stays, and lists every open one**, queued
or from before the release, and a decision made here leaves every queue. Its reader and bulk bar gain
**Priority** (the proposal's suggestion, else normal; the bar's select is preset *As each suggests*),
and the reader **Depends on** (the valid suggestions, changeable; the bar admits each with its own).
Start now is refused for one that waits.

- **Grouped by where they came from** (`8a`), newest batch first: a chat that ended with three
  ideas, a ticket split into four. A group is the **job** that wrote them, so two runs of one
  ticket are two batches. Each group names its source — a chat by what it was opened with, or a
  ticket by number — in words, *From the chat “…”*, *From ticket #44 · …*, with no state mark (a
  `▸` there read as a running ticket) — and its proposals are indented under it on a 1px rail. A
  row is the title and the first two lines of the body.
- **The reader** (`8b`) shows one proposal at reading size, where it came from above its title, and
  **Admit** (with the type to admit it as, on a project with types), **Skip** and **Decline** in
  the thumb zone — on a phone they stick to the foot while the proposal scrolls, and the list's
  tabs and *Select* give way to the reader's own *‹ Proposals*; each moves to the next proposal.
  **Admit is a decision** (amber, `◆`, no `›`: it writes a ticket), and where there is a type to
  choose it waits, disabled with the reason beside it, until one is chosen — the suggestion is
  chosen for you when it is a type here. One box takes a **note, optional**: kept with the
  decision either way, a reason when declining. Skip writes nothing: it is the page's. The composer sends a question **to the source chat**, so a vague proposal can be
  sharpened before it becomes a ticket; a proposal a ticket's job wrote has no chat to ask, and
  draws no composer.
- **Selecting** (`8c`, `8f`): *Select* beside the list switches on selection (a long-press, which
  `8c` draws, is not built; dragging a row or a card in Milestones is the page's one gesture code), and each row becomes a
  checkbox rather than a link; a group's header gains a box
  that selects or clears the whole group, showing a dash when only some are picked. A bulk bar with
  the type, one reason and the two verbs sits at the foot, above the strip. **Declining several takes one shared
  reason**, optional as it is for one (an empty box declines them with none), and is refused
  whole — nothing written — when any one of them is not the actor's to decline. *Admit N* waits
  for a type as the reader's does.
- **History** (`8d`): admitted proposals link to the ticket they became and show where it is now;
  declined ones keep their reason (`○ declined` in ink-3: a person's decision, not a failure), and
  **can be reopened** (`ticket-proposals.md` § Deciding says who may and what it returns to); one
  reopened since says so instead of offering it again, drawn faint, and **is not counted under
  Declined** — it is open again, and counted in both it was in two lists at once. The three
  lists' counts are the switch's grey bubbles.
- **On a wide screen** (`8e`) the list keeps the sources and the reader sits beside it; **on a
  portrait screen** (`8g`) the reader stacks under the list. Not built: the open tickets a proposal
  touches (nothing relates a proposal to a ticket's files), and the portrait divider's drag.

### The details, `+ New` and the release

**The details** (`7f`): the project's facts, its clone URL with a copy button, its mirrors' state
(a failing one says so), and links to Settings, Repository and **Releases** (§ A project's
releases), with the latest release as a fact in one line when there is one. The worker seed is a
fact only when there is one. **No raw event names**: a list of *artifact.version_written*, *job.harness.text*
said nothing an operator could read, so it is gone until the activity sentences a ticket's own
Activity is written in can say it (UX pass, C7).

**It says which forge release the project was written for** (`changelog.md` § The project page).
The details always have a *forge release* fact beside *default branch*: the release recorded in
`.forge/forge-release`, e.g. `0.17.0`, or *not recorded*. It is read from the tip of the default
branch, the same commit the Workflow view reads, and redrawn whenever that is, so a push to the
default branch is not drawn live, as it is not for the workflow. The fact and every notice say
**forge** in words, so neither is read as the project's own releases. A notice is a `warning`
notice at the head of the page, above every view — on a phone, where one view is drawn at a time,
it is never hidden behind another — with nothing in it folded away. Five cases, by the rule in
`changelog.md` § The one list:

- **Behind** (older than the release the node runs): *Written for forge 0.17.0. This node runs
  forge 0.19.0.* It shows whenever the project is older, even when every newer section says there is
  nothing for projects.
- **Not recorded**: the project records no forge release, so it counts as forge 0.1.1, then the
  node's release.
- **Newer than the node**: written for a newer forge than the node runs, both named, and features
  it uses may not work here.
- **Not a release**: the file does not name a forge release, with what it holds quoted as plain
  text, cut short (or, over 64 bytes, said to be too large).
- **Current**: the fact alone, and no notice.
- **No default branch** (nothing to read from): the fact says *not recorded* and no notice is
  drawn, because the Workflow view's "cannot take a ticket" notice already speaks for that
  repository.

*Behind* and *not recorded* carry a link, a full-size target, that opens a new chat for this project
with the upgrade request already typed in the message box and naming the release the node runs.
Nothing is sent until the person sends it, and a warning nobody can act on is a lie (§ Semantics
that must not be lost). Every member who can see the page sees the fact, the notice and the link,
since every member may open a conversation; nobody outside the project sees the page. There is
nothing typed on the page, so a reconnect redraws the same.

**`+ New`** opens a sheet (`21c`). On a phone it is the top bar's right slot, a link to the page's
own address with `?new`, which opens the sheet when the page mounts; from 768 the page draws
*+ New ticket*, *+ New chat* and, for an admin, *Release…* above its sections. The sheet holds
**New ticket**, **New chat**, and for a project admin **the
release block**. **A project admin sees the release block, and nobody else does**
(`ticket-types.md` § Releases). It is in one of five states (`21d`): *ready*, headed *Release* over its file, a form holding one
optional note box (held across a rejoin, and sent with `phx-disable-with`) and **Start the
release**, an outline button because starting a release creates a ticket and approves nothing;
*open*, a link to the release already open and no button; *none*, the sentence saying no workflow
in the project sets `release: true` and where to set it; *several*, naming both files and saying
to unset one; and *broken*, the file and why it does not parse, with the button disabled. A refusal
is said in words inside the sheet and keeps what was typed; where the sheet has since lost the box
(another admin's release is open, the flag has moved) the note is shown as unsent text beneath the
sentence. Success is a toast — *Release started as ticket #46* — and the page opens on that ticket.
A member who is not an admin is drawn nothing, and the server refuses the event whatever the page
showed.

**On a portrait screen** (`7g`) the views are the title row's tabs, as a ticket's and a chat's
are, and one view is drawn at a time across the whole column: the tickets as a table whose title
column takes the room the rest leave, the map on Workflow, and the facts in the title's details.
`7g` drew everything stacked beside a rail of facts; at 1080 that left the title column 80px and
every title three lines tall (UX pass, C1 and A32). **On a wide screen** (`7h`) there are no views
(the tabs are not drawn): the map is on top, the tickets table takes the left with the facts
under it, and the right column holds what needs a decision (proposals in brief, each opening the
reader, rather than admitted in place), what is landing and the conversations; a view the address
names is scrolled to, so a link to the workflow lands on it. `+ New chat` is the action row's
alone, and *Release…* is an outline like its neighbours. The Proposals view is the page by itself, back to the project from its title row. **It keeps the project's
title and `+ New`** — it is one of the project's views, as the strip says, and a title that
turned into *Proposals* with the project in the right slot made the person wonder whether they
had left it; the subline says what it holds, *8 proposals · 3 sources*.

## A project's releases

A release that ended `done` leaves a record (`ticket-types.md` § The record, the tag, the history),
and three surfaces draw it. **Nothing on them is a form and none of them writes**, so a reconnect
has nothing to lose and the page redraws the same records (§ A reconnect is not a reload). Who may
see them is who may see the project, and the guard is the project page's own
(`ForgeWeb.Access.project_by_name!/2`): its members. A node admin is not implicitly a member
(`identity.md`), so to a node admin who is not one, as to anyone else, each address is "not found",
exactly as the project page is. Both pages are in the project's frame: its strip of views leads back
to the project page, the context is the project, and the back is the project (the list) or the
list (a release).

- **`/projects/:name/releases`** lists the records, newest first, reached by `Releases ›` in the
  project's details beside `Repository ›`; its subline counts them. It shows the newest 20 and a
  *Show more* control that is a link to `?shown=40`, then 60, and so on, so the count survives a
  reconnect and a reload, and every record is reachable. While the project has a release ticket
  open, one line above the list names it as in progress and links to its ticket; it is not a record
  and has no page. With no records the page says a release appears once one ends `done`; when no
  workflow of the project sets `release: true` it says that instead, since that is what would fill
  it.
- **An entry** shows the version as its heading, linking to the record's page (a plain "no
  version" when there was none); what became of the tag, in words; the date, the commit, short,
  linking to the repository's commit page, and the ticket it came from, as facts; the notes,
  rendered as a document is on the Docs view (`ForgeWeb.Markdown`, never raw HTML); the files,
  each a download with its name and size at the address of its artifact version (§ Addressable
  artifact versions: a large or binary file is a download and never rendered); and the links, each
  shown by its label.
- **What became of the tag** is one of four sentences, the same on all three surfaces
  (`ForgeWeb.ReleaseComponents.tag_words/1`): *Tagged vX.Y.Z*; *vX.Y.Z was already taken by
  another commit (abc1234) and was not moved*; *Not tagged: <why>*; *No version, so no tag*.
- **`/projects/:name/releases/:id`** is one record, at its own id, which never changes and is
  unique when two records share a version; its title is the version and its subline the project
  and the date. It shows everything the entry shows. An id that names no record, names another
  project's, or is not an id at all is "not found".
- **The project page** shows the latest record as a fact in its details — its version, its date
  and what became of its tag, linking to its page — and nothing when there are none. The
  `Releases ›` link is there either way.
- **Live.** A release that concludes appears on an open releases page and project page without a
  reload, by the ticket-changed event both already listen to.
- **The phone.** One column; every download, link and *Show more* is a full-size tap target
  (`--target-min`, § The phone). A long version, label, name or URL wraps and never stretches the
  page. Markup in a version, a label or a file name is text. A record with 100 files lists 100.

## Creating things

**Every way of admitting a ticket asks the same two things, and the person's forms answer the first
for them**: *Start now* or *Put on hold*, as **one split submit button** whose face is *Start now*
and whose menu offers *Put on hold* — on the ticket form, on a proposal in the reader and on the
bulk bar — an optional **milestone**, an open one of the project, an optional **priority** (normal when none is chosen) and, on the form and the reader, optional **dependencies** (the bulk bar takes each proposal's suggested ones) — **a ticket that waits on another cannot be started, so Start now is refused naming the tickets, and Put on hold is not**. (Ticket 79 reversed an earlier
rule that chose neither for the person: a person who opens a ticket almost always wants it to run,
and two equal buttons made every admission a decision.) **The ticket form alone also offers *Outside
work*** in that menu (`outside-work.md` § Outside work): it admits the ticket already taken over by
the person, and shows an optional **commit to start from** field, a full commit id. The proposal
reader and the bulk bar do not offer it — a start commit for N tickets means nothing. The API, MCP
and `mix forge.admit` still take the choice as an explicit parameter and refuse without it. **Enter
in the title does not start the ticket**: a browser clicks a form's first submit button for it, and
the first would be *Start now*, so the ticket form begins with a hidden submit button that sends no
choice, which is refused with the sentence that says to use the button. A ticket
admitted on hold has run nothing and asked nothing until it is released.

**The ticket form carries the own-workflow switch** (ticket 108, option 3A of `workbench`, *the same look as the toggle in the ticket's
details*): under Milestone, a switch and not a drawn checkbox, off by default, with a hint saying that what its jobs and chats change under
`.forge/` applies before the ticket's next step and that merging into the default branch then waits for a person. It is a checkbox input with
`role="switch"` drawn as the switch, so its state survives a reconnect with the rest of the form (§ A reconnect is not a reload). A ticket a
schedule admits and a proposal a person accepts start with it off; the proposal reader and the bulk bar do not offer it. At 375px everything above is
reachable and readable. A release
started from the project page's release block starts at once.

**A project** is made rarely and from nowhere in particular, so it is offered on the projects page
— in the dock while there are none, beside the list otherwise — and from the title menu's Projects.
**A ticket** is always made *for a project*, so it is offered in that project's `+ New` and on the
create view that has just made one, and nowhere else: the queue is an inbox and has no project to
make a ticket for.

**A release is never offered in the ticket form's type select** (nor in the proposal type select):
the form behaves as though that type did not exist, and a project whose only type is the release
says so the way a project with no workflow does (`ticket-types.md` § Releases). The release block
is the one way to start it.

**A ticket form reached from a project does not ask which project** (`12e`). It says which one, as
an identifier, and the select appears only on the bare `/tickets/new` — a route nothing links to,
kept so the address works and so the no-projects-at-all case still has somewhere to say so. **The
form names the first step and its budget before you admit**, from the chosen type's workflow:
under *First step*, the state by its mark with its turns and windows beside it, and its job (the
prompt and what it writes) in small print. The type's description is the type select's hint.

**A conversation is the same shape** (§ A new chat): reached from a project or a ticket it asks
nothing; the chats list, the one surface with no project to carry, asks.

A project and a ticket are made in the product. **A workflow is not** (§ Workflow). The create views
are pages with a back row.

**A new project cannot take a ticket yet, and the product says so rather than failing** (`11c`,
`11d`). The repository it just made has no workflow, so admission would fail on a parse error
naming a file the operator has never seen. Instead:

- **The form is two fields**, its errors under the field each belongs to, with **a preview of the
  clone URL the name will make**, which catches a typo before it becomes the repository's name. The
  naming rule under the field is the one the platform enforces, and **it is checked as it is
  typed**, by the changeset the submit runs: a name it would refuse says so under the field as the
  whole rule in a sentence, and the preview is struck rather than presenting it as the address you
  will get. The preview is drawn from the first render, `<name>` standing in while the name is
  blank, so it never appears under the finger and pushes *Create it* down. What happens to the
  empty repository is said once, as small print under the button; the next screen says the rest.
- **Creating a project ends on what to do next, not on a redirect**, with its routes in this
  order: **a conversation that writes the workflow**, offered as the primary action; working in it
  by hand, with the clone URL and a link to issue a token; and a line saying the first ticket is
  admitted from the project's `+ New` once the workflow is merged, linking the project — not a
  button to the ticket form, which until then can only say it is not ready. **While the project
  can run nothing** — the projects page's own answer, no template or machine, or no credential —
  the routes are led by saying so, with where each is added (the templates page, the credentials
  in your settings), and the chat is an outline that says it runs once there is somewhere to run.
- **It used to say to clone the repository and push a `.forge/workflow.yml`, and at the time that
  was not possible.** `pre-receive` accepted a write to the default branch from the platform's own
  merge and nothing else, and every credential was scoped to one branch which was never that one.
  Work still reaches the default branch that way — a branch, read and merged — and bootstrapping a
  *workflow* is not an exception to it, which is why a conversation is the primary action here
  rather than a special case in the hook.
- **Importing a repository that already exists is the exception**, because there is no branch to
  merge and no conversation that can produce one. That is what the default-branch token is for,
  and the create view says so beneath the clone URL rather than sending the operator to a terminal
  to find out. See `git-hosting.md` § The default-branch token, and what it costs.
- The ticket form resolves the chosen project's workflow *before* the operator types anything,
  and says plainly when there is none — a warning notice linking a chat to set it up (or fix the
  type), with Title and Body disabled until it can take one. A form that accepts a title and a body and then rejects them
  for a reason in a third place is the failure being avoided.
- **A project with more than one ticket type is asked which, and nothing is preselected**
  (`ticket-types.md` § Admission). The chosen type's description and the state it starts in are
  said beneath it; a type whose file does not parse is offered marked as such and says why when
  chosen, beside the types that admit. One type is stated rather than asked, and the single
  `.forge/workflow.yml` asks nothing about types at all.

Both are checked again on submit — the repository is a shared surface and a check is a moment,
not a guarantee — but the operator is never the one who finds out.

**The clone URL belongs on the project's details, on the create view and on project settings, and
nowhere else.** Those are the moments an operator needs it: when the repository has just been made,
when they have come to change the workflow and have found that they cannot do it here, and when they
are minting the credential to use it with — settings names the URL a token is for, and shows it once
with the token in it. A git URL anywhere else is an invitation to a surface that is not the product.

## The projects page

`/projects`, `11a`–`11e`. A top-level page. It lists the projects the viewer is a member of, one
row each, and nobody else's (`identity.md` § Read scoping).

**A row leads with what needs you and what runs**: how many items wait on the viewer in that
project — the amber count and edge, matching the queue, counted as the queue button counts them (an item
the viewer has snoozed is not among them, § Snoozing) —
and how many of its jobs are on a machine now, then the latest thing that happened: its most
recently changed open ticket and the state it is in (*#41 is implementing · 4m*, *#118 is stuck in
review · 1h*), or with none open, when it last merged (*nothing running · last merge 3d*). **A
row with a count names what has waited longest instead**, and how many more (*#40 is stuck in
review · 1h ago, and 2 more*): the count is amber because of those, and the latest-changed
ticket hid them. It is read from the same queue the count is, in the same one read; on a phone a
project that can run nothing still says that in its place (below).
**Projects that wait on you sort first**, by name within each group, and the subline under the
title adds their counts up (*4 projects · 4 waiting on you*). Beneath, its figures: its
open tickets, the templates assigned to it, the permanent machines assigned to it, and the
credentials in its pool that are not revoked. **A project that cannot run anything says so in
danger**, in place of its latest line — "no template or machine", "no credential", or both — for
the same reason a permanent machine that serves nothing does on the machines page: it is the state
that looks fine everywhere else and takes no work. A project runs on a template *or* a permanent
machine, so either one is enough.

**Every figure is counted in one query over every project on the page, never one query per row**:
the waiting counts from one read of the viewer's queue, grouped by project; the running counts from
one grouped query over running jobs in the viewer's projects; the four figures one query each. The
page reloads when a ticket of one of its projects changes, filtered to those projects before
anything is read; an assignment is not announced, and shows on the next visit.

**None yet** (`11b`) says how to get one: make one, or ask someone in one to add you by the address
you signed in with — which it shows, because that is what the person adding them types (§ Project
settings); New project is then the dock's one button, not the top bar's. **From 1024px** — a
portrait screen too, where list rows stretched across 1030px put the count 950px from the name
(`11e`) — the projects are one table: the phone's fields as columns, every zero drawn the same
quiet way, *runs on* holding the figures or, when nothing can run, *nothing can run* in danger
with the reason in its title. **On a wide screen** New project (`/projects/new`) is that table with the
form in the column beside it, where after *Create it* the next steps (`11d`) take the form's
place. Below a wide screen `/projects/new` is the form alone.

### Reading a change file by file

*Ticket 117; it holds for a ticket's Changes, a conversation's Changes and a repository commit alike.*

**Files** opens as a list and nothing more: every file with its `+ −`, read from `git diff --numstat`
with renames off, and no patch (`ForgeWeb.Diff.build/3`). **A row is a `<details>`** the reader owns (a
patch of the page leaves it as it was left); opening it asks the list's component
(`ForgeWeb.Diff.Files`) for that one file's patch at the pair of commits the list was drawn at, and
closing it forgets the patch. An `open` that names another pair — the branch moved after the tap — does
nothing, and the page asks again at the new pair; when the pair of a list moves, every open row is read
again at the new pair, and one no longer in the change is dropped. A row that is open and has no patch is
asked for on every patch of the page, which is how a reconnect and the wide screen's first row (opened by
`.FilesIndex`) end with their patch. A binary file and a Git LFS file have no patch to read and their
rows are as they were.

**Past a file's bound** (5,000 changed lines or 1 MiB of patch; § Semantics that must not be lost) the
row has no `<details>` and says *Too large to show here · Read it whole ›*; a patch over the byte bound
found only when it is opened says the same in its place, with how large it is.

**The whole-file view** (`ForgeWeb.WholeFile`) is where that link, an excerpt's *Whole file ›* and the
commit page's `?whole=` lead; the repository page draws a file in one piece, up to 512 KB, and does not use it. It is a stream of rows read 400 at a time, in either direction, as the
reader scrolls (an `IntersectionObserver` on the two ends with a screen's margin; the server answers
`next` and `prev` for the window it drew), at most 1,600 in the page — loading past that drops the rows
at the other end — and it opens at the place the address names: the line the reader was at (`at`, with
`off` the pixels the line was from the head), an excerpt's lines, the first change on the Diff side or the
first line. A file of 250,000 lines opens with nothing sent or drawn but the slice around that place
(`Forge.Git.blob_lines/5` stops reading the blob after the slice — from its top, git cannot start in the
middle of one — and `Forge.Git.hunks/4` reads the whole of git's diff of the file to keep only its
headers). **A line is cut at 4,000 bytes** (`Forge.Git.max_line_bytes/0`) and ends with
*… [line cut here]*, at a character: only that much of a line is ever *held* by the process that reads it, so a
minified file of one line of 300 MB is not copied, coloured or sent whole (its bytes still pass through the
read, so a window of it takes the time git takes to write them: memory is bounded, time is not).
**No limit on the file's size.** A name git quotes (a tab, a quote, bytes that are not UTF-8) is carried by
its row as `Forge.Git.printable_path/1` writes it and read back to what git has (`unquote_path/1`), and a
name that begins with a dash is a path after `--` like any other (`{:path, …}`, `Forge.Git.Cli`). A binary file, a Git
LFS file and a path in neither commit say so and have no rows; a deleted file says the change deletes it
on the File side and has its lines on Diff; a file that is not UTF-8 is drawn with U+FFFD and says so.

**File · Diff** is a two-link switch beside the path, changing nothing else: **File** is the file as the
change leaves it, the lines it added tinted; **Diff** is the same file with the lines the change removed
put back in place, each hunk's removed lines before the lines it added, as `git diff` prints them, tinted
as a patch's removed lines are, with their own numbers and a `−` in the sign column. The address names
the side, the pair of commits (`base`, `head`, read once and never looked up again, so a branch that
moves under a reader changes nothing they are reading), the lines to mark and the line the reader is at,
so a reload or a shared link shows the same place; the hook adds the line the reader is at to the
switch's link when it is followed, so the other side opens at the same line within a few pixels.
`ForgeWeb.WholeFile.Rows` is the arithmetic (pure, from the hunks of `git diff -U0`).

**Assumptions written down because the refinement left them to the implementation:** the Files row's
words are *Too large to show here · Read it whole ›*; the non-UTF-8 note is *This file is not UTF-8; what
could not be read is shown as �.*; the removed lines on Diff are tinted with the removed-line tint of a
patch and carry the number of the old line; a row's *Ask* names the path alone; the whole-file view
inherits its head, back link and foot from the host page, which says whether *Files* or *‹ Presentation*
is back; the colouring of the removed lines of Diff is by runs of consecutive removed lines, each from a
fresh grammar state — approximate where a removed run opens inside a comment or a string, never wrong text.

### Colour in the browser

*Ticket 117. Reverses "highlighted on the server" (§ The project's repository).*

The server **colours nothing**. It draws code as numbered plain rows (`ForgeWeb.Code`) and names the
block's language as `data-code-lang`, the id of a grammar forge serves (`ForgeWeb.CodeLanguage`: whole
names, an extension table written by hand — `.cs` is C#, `.vb`, `.bas`, `.cls`, `.frm` and `.vbs` are Visual
Basic, `.heex` and `.eex` are HTML — and a shebang's interpreter; for a fenced block of a document, the
info string's first word against the grammars' ids and the aliases they declare, so `cs`, `c#` and
`csharp` are one). **The browser colours the lines near the screen** with Shiki (`assets/js/shiki.js`,
loaded the first time a block needs it; its regular-expression engine is WebAssembly, so the page's
Content-Security-Policy gains `'wasm-unsafe-eval'` and nothing else), by `assets/js/code_colour.js`:

- **Only near the screen.** A block is coloured in pieces of 200 lines when one comes within 800px of the
  viewport, a block at a time with a yield between blocks, so a file of any length costs what is on screen; the grammar's state is
  carried from piece to piece, learnt from at most 2,000 lines (256 KiB) before a place the reader jumped
  to (the whole-file view asks the server for them, `context`), and, in the whole-file view's stream, a piece coloured again from a changed
  state when the state after it differs from what the next piece was coloured from.
- **Four kinds of block** (`data-code-kind`): *lines* (a file or an excerpt), *patch* (a file's patch:
  each hunk on its own, the removed lines as the old file and the rest as the new), *stream* (the whole-file
  view's rows, by line number) and a document's *fence*.
- **The colour follows the file, not the element.** The repository page draws each file it opens into the
  same element, and the presentation's follow pane is one whole-file view whose path changes, so a block's
  `data-code-lang` is read each time it is seen: a block whose language changed is a new block (its grammar,
  its states and its colour dropped), and a line whose text changed under an element the browser already
  watches (which fires no intersection of its own) queues its block again with the states it kept thrown
  away. A Visual Basic file opened after a C# one is coloured as Visual Basic.
- **Colour can only be added.** An unknown language, a grammar that does not load, a line of 2,000
  characters or more, a script that fails: the code stays as the server drew it, numbered and tinted, and the
  failure is a `console.warn`. A coloured run is applied only when the element's text is still what was
  tokenised and the runs spell that text, and a row's own line break (a patch row of a CRLF file once held
  one) is tokenised as a break and kept as plain text, so the colourer's lines are always the rows' lines
  (ticket 125). `LiveSocket`'s `dom.onBeforeElUpdated` keeps the colour of an element whose text a patch
  did not change, so a redraw never leaves coloured code plain.
- **Everything is served by forge itself**, never a CDN: the runtime is bundled into
  `priv/static/assets/js/shiki.js`, and the grammars are the 361 files of `priv/static/shiki/langs/`
  (9 MB; alias files re-export their grammar), vendored by `bin/vendor-shiki` from five pinned npm packages
  whose integrity hashes the script checks; `bin/vendor-shiki` is the only thing that reads the network.
- **Colours** are forge's own theme: seven marker colours the tokenizer gives and `code.css` maps to
  `.syn-keyword`, `.syn-module`, `.syn-function`, `.syn-string`, `.syn-atom`, `.syn-number` and
  `.syn-comment` over the `--syntax-*` tokens, at chroma 0.08 at most.

## The project's repository

`/projects/:name/repo`, `10a`–`10f`, reached from the project's details. The project page says what
the repository *contains* for the platform — the clone URL, the default branch, the workflow it
holds — and answered nothing about the code: what landed last week, and what the tree looks like
now. Reading either meant cloning.

It is membership-scoped like every other project read, through the same
`ForgeWeb.Access.project_by_name!/2` guard the project page uses, and a non-member gets the miss a
project that does not exist gets (`identity.md` § Projects and members). There is no admin
distinction: a member may already clone the whole repository with a read token, so a page that
shows them less would be a lock on the window beside an open door.

**One 56px bar holds the branch and the view**: the branch picker and a Commits · Files switch. The
branch, the view, the page, the file open (`?file=`) and the path whose history is shown
(`?path=`) are the only state the view holds that is not read from the repository, so all of them
are in the query string and every control patches it — the page is bookmarkable at any depth and
survives a reload. A list or an empty value in any of them is the same as none.

**The branch picker is a sheet** (`10b`), from `refs/heads/` and nothing else — the platform's own
refs under `refs/forge/*` are bookkeeping, not somewhere to look: the default branch first with its
newest commit and age, then each open ticket's branch **of this project** with the ticket's number
(drawn as its step's mark), title and step, then the others, with a search field that matches a
name, and a ticket's number and title. The tickets are read through the project, so another
project's ticket carrying the same branch name labels nothing here. The current branch is marked;
the default branch is the one on first load. An unknown branch in the address falls back to the
default rather than failing, so a stale link lands somewhere real. Choosing a branch is all the
picker does — a row patches the address and the sheet closes — and nothing here creates, moves,
deletes or merges one. Moving branch drops the open file and the history's path.

- **Commits** (`10a`) is the branch's own history, newest first, thirty to a page, each row the
  subject, then the short sha, **the author** and the age, opening the commit (a subject or author
  that is not UTF-8 shows with a � in place of each run of bad bytes). **Newer and Older are
  a fixed foot**, with the range between them (`1–30`). Thirty because a repository with thousands
  of commits must never load them all, and paging because every commit still has to be reachable.
  The page is by position (`--skip`), not by a cursor: a commit landing between two loads shifts
  what a page points at by one, which is the cost of not holding a cursor the ticket did not ask
  for. **With `?path=` it is one file's history** (`git log -- path`, *History of this file*), its
  head saying so and *All commits* going back to the branch's.
- **Files** (`10c`) is the selected branch's head as a tree. A directory is read when it is opened
  and not before, so a repository with ten thousand files costs the same as one with ten until
  somebody goes looking; reopening one already read draws it from what the page holds rather than
  asking git again. It is **plain identifier text** — mono, no colour, no icons — the way the rest
  of the product draws a path; a folder is told from a file by its `▸` and a trailing slash and
  nothing else, folders sort first, and each level indents 18px.

**A file is its own screen** (`10d`), by a patch of `?file=`: a back row to the tree, the path with
*Copy*, its size and line count, *History of this file*, and its lines. The tree stays in the page
while the file is open, so going back finds it as it was left; a file opened from the address —
a link, a reload — opens the directories it sits in, so the tree shows where it is. **One file is
open at a time**, so the page holds directory *names* and exactly one file's content, which the
512 KB bound below then bounds in full. **On a wide screen** (`10f`) the switch goes: the tree on
the left, the open file in the middle with 40px line numbers, and the branch's history (or the
file's) on the right. The branch picker and, beside it, the branch counts and the clone URL with
*Copy* sit in a row above the three columns rather than in the title row, which is the frame's.
**Portrait** keeps the phone's arrangement under the desktop's title row.

The repository's strip is the project's views (§ The bottom strip), each leading to the project
page on that view; none is this page, so none is active, and no counts are drawn — each is the
project page's figure, read there.

**A file is drawn only when it is small enough and is text.** Its size is asked of git before its
content ever is, so a file at or over **512 KB** says so instead and is never partially loaded.
That is this page's rule (`ForgeWeb.Blob.read/3`); **the whole-file view Changes opens has no size
limit** and is read a slice at a time instead (§ Reading a change file by file). A
**binary** file is listed by name and its content is never rendered — not garbled, not previewed,
not offered as a download. **A file whose content is a valid Git LFS pointer** — under 1024 bytes and one git-lfs's own decoder
accepts (`ForgeWeb.Blob.read/3` answers `{:lfs, size}`) — is listed with a muted **LFS · 2.3 MB**
after its name in the tree and, opened, says it is stored with Git LFS and its content is not shown here, with that size (the repository page: *This file is stored with Git LFS. Its content is not shown here.*; Changes: *<path> is stored with Git LFS (LFS · size); it is not shown here.*);
its pointer text is never drawn, and the content is not read from the object, rendered or offered as
a download. **A file that only looks like a pointer is the ordinary file it is.** A commit's page
lists an LFS file the same way. Neither limit is a failure the page reports: both are the row saying
what the file is. Lines wrap rather than scrolling sideways, numbers take 28px, ligatures are off.
A wrapped line's rest **hangs under its own indent and two more** (`ForgeWeb.Code.hang/1`), so it
never starts back at the code's first column, where it read as a new line of code.

**Binary here means `ForgeCore.Document.text?/1`** — valid UTF-8 with no NUL, over the whole file —
and not git's own "a NUL in the first 8000 bytes". git's rule is right for git's output path and
wrong for this one: what the page draws goes out as JSON over the socket, so a latin-1 source file
with no NUL in it at all was drawn garbled, and one whose invalid byte reached the rendered HTML
made the socket's serializer raise and took every LiveView on that connection down. The product
already wrote this rule down, for this reason, where a document is read and where one is served.

**Code is coloured, in the browser.** *Reverses "code is highlighted, on the server" (ticket 117), which
itself reversed an earlier decision ("no syntax colouring, by language or by anything else"), settled
on the repository's ticket by the person who answered it, on the grounds that § Colour gives a hue only
to something about the work and "this word is a keyword" would be a seventh meaning. The redesign's
refinement reversed that, and kept the reasoning's point by the palette: syntax colours are chroma 0.08
at most, so code never reads as status, and they are spent on nothing else. The server's highlighter
(Lumis, a NIF per language, a 100 KB bound and no C# or Visual Basic) is gone; § Colour in the browser
says what replaced it.* A file the page draws is plain text the moment it arrives, in the language its
name says (`ForgeWeb.CodeLanguage` — a shebang where the name says nothing, as for `bin/check`).

**Opening a commit is its own page** (`10e`), `/projects/:name/repo/commits/:sha`: a back row,
the commit's subject, short sha, author and age, the parent it is read against (a link to the
parent's own page, carrying the same origin; *root commit* when there is none) and the size of the
change, then the files it changed in the same file list a ticket's Changes draws
(`ForgeWeb.Diff.file_table/1`, each row reading and opening its wrapped patch when it is opened, and linking to the file read whole — `?whole=<path>&side=diff` — when it is too large to open), so a binary file in a
commit already reads *binary* with no attempted content. A commit is shown against its first parent, and a
root commit against the empty tree, so the first commit in a repository opens like any other. Two
arbitrary commits are not diffed against each other; only a commit's own change. The back row
carries the branch, the page and the file whose history it was opened from, and on a wide screen
the file open beside the list and the view it was open on, so returning lands where the reader was
rather than at the top.

**Nothing here writes to the repository at all.** The reads are `for-each-ref`, `log`,
`rev-parse`, `ls-tree`, `cat-file` and `show` on the branch page, and `log`, `rev-parse`,
`hash-object` and `diff` on a commit's: no worktree, no checkout, no ref touched and no object
written. `hash-object` is in that list without `-w`: a root commit's diff is read against the empty
tree, which git carries whether or not the repository holds it, so the tree is *named* rather than
written. (`Forge.Git.empty_tree/1` still writes it for `create_root_commit/2`, where a commit will
reference it and `git fsck` would otherwise report it missing for ever.)

The test that holds this records the repository *directory* and not its refs, because the first
version of this page could write a file into it while every ref stayed exactly where it was.

A path or a branch name from the address is resolved by git against its own trees and refs, never
against the filesystem, so `..` in either does not escape anything: it matches nothing and the page
reads it as not found, like any other typo. **That is true of a path and a branch and was not true
of the sha**, which is the harder half of the same question: git reads any argument beginning with
`-` as an option wherever it sits, and `log --output=<file>` writes a file, so
`/projects/:name/repo/commits/--output=config` truncated the project's own `HEAD` with one GET and
`--output=../../x` wrote outside the repositories directory. Two guards answer it now. The general
one is `Forge.Git.run/3`, which refuses a value the caller was handed when it begins with a dash,
marked `{:data, value}` wherever one is passed as a whole argument (a path after `--` is `{:path, value}`
instead, ticket 117: git reads no option after `--`, and `argv/1` accepts the mark only after a literal `--`
in the same call, so a file named `-dash.txt` opens). **The mark is fail-open and
that is a known trade-off, not a claim about safety**: a future caller who forgets it gets a hole
and no error. The alternative — `run/3` refusing *any* dashed argument unless it is in a
module-level allowlist of the flags this module uses — replaces an obligation at every call site
with one list, and is the better shape if a third site of this ever appears. What keeps the current
rule honest is that it is greppable: a value in `Forge.Git` that is not a literal and is not marked
is visible in review, and the two that are flags' own values (`--skip=`, `--max-count=`) are guarded
as integers instead, because a flag's value is not a position git reads an option in. The
particular guard is this page: the address names a commit, so only a hex object name is read out
of it, and anything else is the ordinary miss before git is reached at all.

**A name that is not text is drawn in git's own escaped form.** A repository may hold a file called
`caf\xE9.txt`, and the platform asks git for paths exactly as they were written — which is what
makes `résumé.md` readable instead of `"r\303\251sum\303\251.md"`. Those raw bytes in a page are the
same crash as a non-UTF-8 patch, one layer down and reachable from a *filename*, so every path
leaves `Forge.Git` through `printable_path/1`: as git printed it when that is text, and C-escaped in
quotes when it is not. `unquote_path/1` is its exact inverse, so such a file still opens and such a
directory still expands — the escaped form is what the browser holds, and it is read back before
git sees it.

## Project settings

`/projects/:name/settings`, `9a`–`9i`, `21h`. Where a project's credentials are issued and its
people and defaults are set. It exists because the product sent the operator to a terminal: the
project hands out a clone URL and says to push a workflow, and `mix forge.git.token` was the only
way to get the credential for either.

**An index of sections**, one row each with a one-line state, by `?section=`, grouped as the
design groups them — Access: Tokens, People; Agent: Harness, model and effort, Secrets; Repository: Branch
and mirrors — with the clone URL and its Copy at the index's foot. **Warning marks something to
look at**: a token about to lapse (live, not a job's, and ending within three days), a secret
nothing receives — *ask an admin* after it for a member, who cannot fix it (UX pass, D26) — and a
failing mirror, named, **in danger**, as its row says it (D17). A row's state wraps to a second
line rather than cutting off the very words that warn (D10). Tokens, people, mirrors, the model and the effort are
drawn only for a project admin; **a member who is not an admin sees only Secrets and Repository**
(the default branch, without the mirrors), and a section asked for by name that is not theirs is
not drawn. Every write is refused without the admin capability by the operation, not the form,
and no form is offered to anyone the operation would refuse.

**One render, three arrangements**, decided by CSS. On a phone the index is the page; a section
replaces it, with `‹ Settings` at its head; and a section's form — Issue a token, Set a secret,
Add a mirror (`&add=1`) — replaces the section, with `‹ Tokens` and so on, while People's *Add
someone* sits at the foot of its rows. **On a wide screen** (`9i`) the index is a 272px column,
the section a table in the middle, its form always in the right-hand column; **on a portrait
screen** (`21h`) the index stays on the left and the form moves under the table, in two columns. A
bare `/settings` on a desktop draws the first section beside the index, since there is room for
both and nothing to choose between. **A section stops at a measure** — 60rem with a table, 40rem
without one (People, Model and effort) — so a field and its button are not 1300px apart (D8). The handoff puts the clone URL in the desktop's title row,
which the frame does not offer a page; it is at the index's foot on every width.

### Tokens

`9b`–`9d`. **A token is shown once and then only described.** Only the hash is kept, exactly as for
the worker token and the operator's API tokens, so the row afterwards can say what a token may do
and when it was last used but never what it is.

**One kind of token, one form, two pages** (`tokens.md`, ticket 96). Project settings issues, lists
and revokes **a project's** tokens (a project admin's alone, and the only place a project's token is
made); You (§ Account settings › Tokens) does the same for **the viewer's own**. Both draw the same
form, rows and issued band (`ForgeWeb.Components.Tokens`, in the words of `ForgeWeb.TokenWords`), and
both read a submitted form through `ForgeWeb.TokenParams`, which refuses a key the page did not offer.

The form's choices are visible because each decides what the token can touch, and **a fresh form
grants nothing** — no shortcut fills several of them:

- a **name**, required, at most 60 characters;
- **reach**, on You only: *every project* or *chosen projects* with a picker of the viewer's projects
  (at least one); on project settings the project, which is not a choice. Ticket reach is offered on
  no form;
- the seven **areas**, each a segmented *none / read / write* switch (Decisions *none / write*),
  stacked as rows on a phone;
- **Register projects**, yes or no, on You and only while *every project* is chosen;
- **what git may do** as five choice rows — nothing, read, write one ticket's branch, push any open
  ticket's branch, or also the default branch, named after the branch itself and carrying its warning
  inline. On You *one ticket's branch* picks among the open tickets of the projects in reach, and the
  default-branch row says it applies only where the viewer is a project admin;
- **expiry**: a stepper of days from 1 to 365 (7 to begin with), or *never*, drawn in warning.

A token that allows nothing is refused with *allows nothing*. A hidden per-render nonce makes a second
submit of the same form a no-op, so a double click makes one token, and a half-filled form survives a
reconnect (§ A reconnect is not a reload).

**Issued** (`9d`) is the one moment the secret exists on screen — never in a flash, a toast or the
URL: a notice, because the person has to act on it; each value with a Copy; the `curl` line **and the
connect command beside it** (`claude mcp add --transport http forge <base>/mcp --header
"Authorization: Bearer <secret>"`) only when any area is on, and the clone URL only when git is not
nothing — on You as `…/git/PROJECT.git` with a line saying to put the project's name in place of
`PROJECT`. It takes the form's place — the whole screen on a phone, the form's column on a desktop —
and the dock's button, *I have copied it*, is the only way out.

A row reads top to bottom (`9b`): the name (whole, wrapping: a phone has no hover for a `title`) and
its expiry — *in 5 days*, or *never expires*, led by the warning icon, in warning; its **reach** — *every project*, the
chosen projects by name, *#12, #14 in forge · #3 in sundive* for a ticket token made in code, *a project
you are no longer in* for a chosen project the viewer has left or one that is deleted (it counts for
nothing), and *reaches nothing* when every chosen project is gone; what it may do **grouped by level**
in the form's own words — *Write: tickets, pages · Read: documents · Git: read every branch*, then
*· Register projects* — with git said as the form says it (*read every branch*, *write #1's branch*,
*push any open ticket's branch*, *push any open ticket's branch and main*); when and through which
door it was last used (*used 2h ago via mcp*); who issued it (*issued by you*, an address, or *issued
on the host* for one made there); and Revoke, behind a confirm. **A token minted for a job is not listed**
(`Tokens.list/1` leaves it out; the engine revokes it when the job ends). Expired and revoked rows
stay, folded: they are the audit trail. A token converted from an earlier one is drawn the same way as
a new one.

**Who acted** reads *addr · via token <name>* wherever a person's act through a token is drawn
(Activity, the job page's extensions and restarts, a take-over band, answers in Changes); a project's
token stays *API · <name>*.

### Secrets

`9e`. **Listed for every member and set only by an admin** (`secrets.md` § Surfaces). A member
reads the names, because a workflow's author needs them. A row is a name, its version and age, then
**who receives it in words** — the commands and states of the default branch's workflows that name
it, each with its ticket type when there are types, how many live conversations hold it, and when a
run last held it. **A name nothing receives is in warning**, because it may be a misspelling. No
value is ever drawn, to anyone, because none is ever loaded — the value field is write-only, sent
once and rendered empty again after a save. *Set* is the section's form — name, value, and the note
that setting an existing name replaces its value — on a phone a screen of its own like *Issue a
token*'s rather than the handoff's sheet, so the four forms here arrive one way; *Delete* is on the
row, behind its confirm, and so is **Replace value**, which opens that form with the name filled and
locked (UX pass, D18). The value is a textarea, for a key of several lines, **drawn as dots until
shown** (D19). The setter reads *set by you@…*.

### People

`9f`. A row per member — **you first, then the admins, then everyone else by address**, an order
that does not move between loads (UX pass, D23) — their address, **their role as the add form's
`member | admin` switch on the row** (A14: it was a menu, popping over the next row), and a 40px
`×` behind a confirm. Changing a role no longer means removing and re-adding someone. Picking a
role commits it (a role is not a draft), except **granting admin and making yourself a member,
which ask first in place**, under the row. The role is changed only on someone already in the
project. **The last administrator's switch and `×` are disabled, with the reason in words**, and the operation refuses it whatever the
page drew (`Projects.put_member/4`). **Adding is at the foot**: an address, as `member` or `admin`.
There are no invitations, so an address needs an approved account: one with no account and one
whose account is still pending get the same answer, *No approved account for that address*, and a
suspended account is named as suspended. The error stays next to the field.

### Model and effort

`9g`, titled *Harness, model and effort*. **One form, one Save**, for the project's default harness
and each harness's own model and effort (`codex.md`), all written in one transaction with an event
each, or none. **The harness comes first**, a switch of Claude Code and Codex: what a state naming
none runs on, and what a new conversation starts on. Then **Claude Code**'s model and effort, as
below, and **Codex**'s: a model typed (nothing lists Codex's models; empty is Codex's own default)
and an effort from the levels the connected machines offer for Codex, a box while none does. A
project that sets one harness's dials never changes the other's jobs. The index row says the
harness and its own model and effort. A workflow state that names its own harness, model or effort
keeps it; a saved change applies to jobs that start after it. **The model's options are the models the
project's credential pool offers** (`credentials.md`) — a machine holds no account and offers none —
beside the aliases the connected harnesses resolve, with a text field when there is nothing to
offer. **Beside *the machine's* the page says what it resolves to only from what was observed**:
the model the project's newest job with no model of its own actually ran on, read from its
harness's init event, labelled as observed — and only since the project's model last changed,
because before that such a job ran on the project's model; nothing when no such job ran, and
nothing while the project names a model. With no model set, a worker passes no `--model` and the
harness picks, which the platform cannot know in advance, so it never claims to. Effort has no
observed value and shows none; it is a switch of the levels the connected workers offer, the
machine's first, rows when more than four, and a box while none is offered. *Discard* puts back
what is stored.

### Branch and mirrors

`9h`. The default branch as a fact, for every member. **Mirrors come first among the repository
facts, because this is the only place one is set or removed**: a table of what each last push said
(`git-hosting.md` § What the mirrors say about themselves), a failing mirror leading with its
status, the remote's own error and when it last succeeded. Add opens a form with five fields, the
token write-only.

## Machines

`/workers`, `/workers/:id`, `/templates`, `12f`, `12g`, `12o`, `14a`–`14f`. A top-level page,
titled **Machines** in copy; the routes stay `/workers` and `/templates`, and code and notes keep the
word *worker*. **Views: Machines · Templates · Credentials**, where Templates and Credentials are
`/templates` with `?view=`. Nothing on any of them waits on a human, so nothing on them is amber;
a template's slots when full are in warning, a limit reached (§ Colour), where `14a`'s caption says
amber.

### The machines view

`/workers` lists the machines, and it exists for one reason the CLI cannot serve: **whether a
worker is connected lives in a registry inside the running platform.** `mix forge.worker.list` is a
different node and so has no column for it — a LiveView runs inside the platform and does.

Two facts that look like one and are not:

- `status` is what the database last recorded: `creating`, `ready`, `busy`, `idle`, `destroyed`.
- **connected** is whether a channel is held right now, read from the registry.

A row that is `ready` and not connected is the state that cost this project a day — a machine that
looks healthy on every surface and cannot take work. The page puts the two side by side so that
reads as what it is. **A row that is busy or ready and not connected draws its dot and *not connected* in danger**,
and its status in ink — never in the running colour or the quiet grey (UX pass, D14). The status
itself is not the problem: on a node that lost its workers every row was red from dot to *busy*,
and *busy* in red read as "busy is an error" (UX re-check #17). A row says
nothing that contradicts it: no *idle* while busy, no release-predates line on a machine that has
reported nothing yet, no *free* figure on a destroyed row or one that never said what it has, and
the harness by its display name (*Claude Code*).

**It lists the viewer's own machines and nobody else's.** A machine has an owner, and a row says
which projects it serves — a permanent machine's own assignments, with a control to add one and an
`×` on each, or for a machine the platform made, the template it serves through and that template's
projects. **The control is one in all three places that assign projects** — a permanent machine,
a template, an inference credential on You (`ForgeWeb.ProjectAssign`): a chip per project with its
`×`, and a select that offers **only the projects not yet assigned**, starting on a disabled *add a
project…*, beside a secondary *Assign*; with nothing left to offer, the form is not drawn (UX pass,
D5 — the select used to open on a project already assigned, and *Assign* then changed nothing). A project a person is not in is not one they may learn exists, so another person's row is
not drawn at all. A permanent machine that serves nothing says, in danger, that it takes no work: it
is the machine-shaped version of the row that is `ready` and not connected (`identity.md`
§ Workers). So does a machine whose release predates a job carrying its credential — it is given no
agent job, and the row says to update it (`credentials.md` § What a worker offers now) — and, before
that, one below protocol 11, which takes **no job of any kind** because tokens are counted during a
run there (`capacity.md` § Spend caps): *takes no job: it speaks protocol 10 and counting tokens
during a run needs 11; update it*. The harnesses a machine offers beyond its first are listed
under it, each with its version, in error colour the `problem` of an install that answers
`--version` and cannot run a command (*codex-code-mode-host missing beside …*; that machine takes no
job for it), and the outcome of its own update (`codex.md`).

**A row leads with its connection dot and what it is doing, in words** (`12f`): the job and its
ticket (*implementing #2 · game#41 · 4m*), the chat (*chat · game · 3m*), or — for a machine the
platform made — when it will go (*goes in 43m unless work arrives*, *goes now unless work
arrives*): the end of its period or of a claim on it, or on a provider billing by the hour the
leeway point of an hour it has paid for (`worker-tier.md` § The hour already paid for). Otherwise
*being made*, *waiting for work*, or *destroyed 2h ago*. **A job's ticket or project is named only
when the viewer is a member of that project**: the machine is its owner's, the work it runs is a
project's, and an owner who has left the project may not learn what it is doing there — such a job
is its step alone. The head carries the short id, `other build` in warning when the release is not
this platform's, the status (a running dot and *busy* in the running colour, `gone` for a destroyed row), and a
mono line naming where it comes from: the template and its projects, or `permanent` and its own
(*hetzner-cx22 · site*, *permanent · no project*). The head is the link to the machine's log;
nothing that commits is inside it. Under it, in this order, each only where it applies:

- **Its identifiers**: the short id; provider and provider id; `status`; `managed` or `permanent`;
  the release it last joined with, in muted mono, and beside it `current` or `other build`, an
  outdated one in warning (below).
- **A refusal line**, when the machine's last join spoke a protocol this platform does not accept,
  in danger: *refused: protocol 3, this platform accepts 4–8 — update it*. It is drawn from the
  protocol the row recorded and the range the platform accepts now, so it cannot say something the
  next join would not. **On a permanent machine "update it" is replaced by what will happen**
  (`worker-tier.md` § Updating a permanent machine), from one `WorkerUpdate.ending/2` that also ends the
  *takes no job … update it* lines: *it is updating itself* when the switch is on and an update
  can run; *press Update now* when the switch is off and the machine is connected; *turn on automatic
  updates and it updates when it next connects* when it is off and not connected (a refused
  machine is not); on the old layout the reinstall sentence (below). A managed machine keeps
  *update it*: it is replaced.
- **One update line, in words, under the identifiers**, when the machine's build is not the
  platform's or an update is under way — permanent machines only, and on a node with a release.
  It names the target by its **release version** (*0.23.0*), never the build hash, and speaks in
  steps, not percentages: *update to 0.23.0 waiting: automatic updates are off* with *Update now*;
  *updating to 0.23.0: downloading* / *installing* / *pausing: 2 jobs paused, 1 chat ends after
  its turn* / *restarting* / *trying 0.23.0: kept once the platform accepts it*; in danger,
  *update to 0.23.0 failed while downloading: <reason>: tries again at 15:20 UTC (2 of 3)* or
  *stopped after 3 tries*, with *Update now*; in danger *0.23.0 was not accepted within 15
  minutes; back on 0.22.0*; and in warning, on a machine on the old layout, *cannot update itself:
  its boot partition holds one system; reinstall it once from the current image* — no switch is
  drawn there. Every reason and step the machine sent is text from the machine: drawn escaped,
  clipped to one line with the whole of it in `title` and in the log, and a value of the wrong
  type is left out rather than raised on (`harness_text/1`'s lesson).
- **The switch**, *Update automatically*, a `role=switch` row as on credentials, on a permanent
  machine's row of a node with a release and nowhere else. It saves when flipped (no draft, so a
  reconnect loses nothing) and the page re-reads the row. **Update now** is offered on a connected
  permanent machine whose build is not the platform's and that has no update under way, whichever
  way the switch is set; its confirm is one definition, `update_confirm/2`, so the sentence cannot
  drift: *it pauses its N running jobs, which resume afterwards, ends M conversations after their
  current turn, and restarts the machine*. A machine that is not connected, including a refused
  one, offers no button, and no request is kept for it. Only the owner sees any of this, and each
  write reads the row scoped to the viewer first, as *Retire* does (`identity.md` § Sequencing):
  a node admin does not, and somebody else's id posted by hand is *not here*.
- **An unhealthy line**, when the machine said its systemd stopped answering, in danger: *unhealthy
  since 14:02 UTC: <its reason>*, then what happens next — *told to reboot at 14:02 UTC; takes work
  again when it rejoins healthy*, or for a managed machine told within the hour *rebooted within
  the hour, so not again: destroy it, or wait for it to rejoin healthy*, or for a permanent one
  *not the platform's to reboot: restart it, and it takes work again when it rejoins healthy*
  (`worker-tier.md` § A machine whose systemd stops answering). Nothing is placed on it while the
  line is there, so it says so rather than leaving a `ready` row looking assignable. There is no
  control to clear it: rejoining healthy is what clears it.
- **Three meters — CPU, RAM and disk** — each a mono figure over a thin bar, from the machine's own
  last report (`worker-channel.md` § Live figures), re-read on the page's five-second refresh. The
  bars are **neutral and never amber**: a full machine is not waiting on a human. A disk at 95 % or
  more also says so in danger, because a full disk is how a job fails rather than slows. A
  connected machine that has sent no figures reads *no stats — update it* when its join spoke no
  protocol, since a release that predates them is the reason, and *no stats yet* when it did — such
  a release sends its first figures one tick after joining, and every machine rejoins at once after
  a deploy. A machine that is not connected draws no meters at all, because a disconnected
  machine's last figures are a guess about now.
- **The disk breakdown, under the disk meter**, the one thing a disconnected machine **does** still
  draw (ticket 54): each kind's size (Nix store, ticket volumes, seeds, job directories, the rest),
  each cleanup rule's last run and what it freed (*ticket volumes swept 2h ago, freed 3.1 GiB*, or
  *not run since boot*), and how long ago it was measured, neutral and never amber like the
  meters. *not measured yet* before its first report; *no breakdown: update it* from a release
  that sends none. The last report is kept on the row and drawn while the machine is away, with
  its age (*measured 3 days ago*), because it says what was there when measured, not what is
  happening now — which is what an owner needs to see what filled a machine that stopped
  connecting. Totals per kind only: no ticket, project or path is named, since an owner who has left
  the project may not learn what it is doing there.
- **What it offers the gate**: memory and cores, each free against offered, with the kinds it takes
  beneath; a machine that never reported cores says so rather than showing an invented figure, and
  one whose own report disagrees with its row shows the report in danger — the row governs, so a
  machine reporting less than its row is one the platform will overcommit. A permanent machine's
  `accepts`, memory and cores are operator-set here (`provisioning.md` § What a worker offers, and
  who says so), behind *Set what it offers* rather than a hover, because an editable field must look
  editable; a managed row offers none — it is replaced, not corrected.
- **A row whose create failed carries the driver's reason.** Until it was drawn, a refusing driver
  was invisible on every surface the operator has.

**Destroyed rows stay, dimmed**, because their log is read after they go — hidden until *Show
destroyed*. The subline adds the fleet up (*3 busy · 1 idle · 1 updating · 1 template at its limit*, a template
being at its limit when it has made as many machines as its maximum); the page counts machines
(`N live · N connected`) beside a row of slots — one per machine that exists, busy ones in the
running colour, then one per machine the viewer's templates may still make, at most 24 — and the
foot says a job is scheduled against what it asked for in memory and cores and against the kinds
a machine takes, and what a job that declares nothing is given. With no template of the viewer's,
a notice says the platform can make no machine for them and offers **Templates** filled: the one
state in which nothing will appear by waiting.

**A Windows machine's row** (ticket 101; option A of the workbench page the person chose, with B — a
tag beside its name — and C — a block with a download button — not chosen) is the same row, with four
things that differ and **no tag, badge or block of its own**:

- **Windows is in the grey mono line that says where a machine comes from**: *permanent · windows ·
  bv* — the kind, the operating system, then its projects. A Linux machine's line is as it was.
- **Its tools are listed beside Claude Code, where and as a row lists a machine's harnesses today**:
  Git, Git LFS and bash, each by name with the version the machine reported in the muted colour. A tool
  that is missing, below its minimum or that failed is drawn in danger, and **the row says the machine
  takes no job and which one**, in danger, `id="worker-<id>-prerequisites"`: *takes no job: git lfs 3.1.4 is
  below 3.4; install a newer Git for Windows*. The fix is composed per name — Git for Windows for Git, Git
  LFS and bash; Claude Code to install or to update. **A core limit that failed** reads *the core limit
  could not be set: <its reason>*. Every value the machine sent is drawn escaped and a value of the wrong
  type is left out rather than raised on; each tool's version is on one line, clipped with `truncate`, with its
  whole in `title`. **The *takes no job* line and the update line with its link wrap** instead of being
  clipped: the look at a phone's width cut them at *install a newer Git for …* and *download the Windows
  build*, which is the instruction. Each entry's detail is clipped to 120 characters when it is read
  (`Prerequisites`), so a line is long but not unbounded, and `overflow-wrap: anywhere` keeps a long path
  inside the row.
- **Cores are drawn as for any machine**: the limit set on the PC (`FORGE_CORES`) is what the machine
  reports as its cores, the row's own figure governs the gate, an owner's edit under *Set what it
  offers* survives a reconnect, and a row that differs from the machine's limit shows the machine's
  figure in danger as a mismatch is shown today. CPU, RAM and disk meters and the disk breakdown are drawn
  as for any machine, **without a kind that does not exist there** (no *Nix store 0 B*).
- **No *Update automatically* and no *Update now*.** One line under the identifiers instead
  (`WorkerUpdate`): in warning when its build is not the platform's Windows build, *update to 0.32.0 by
  hand: download the Windows build, sha256 3f9c41…a71e, and restart the worker* — the link to this platform's
  release's build, the checksum shortened, the whole line in its `title` — and otherwise, muted, *updated by hand · on
  this platform's release*; on a platform with no Windows build, *updated by hand · this platform carries
  no Windows build*. The head keeps today's *other build* flag, in warning, which compares a Windows row with the
  Windows build and not the Linux image's.

**New machine asks nothing new.** The note shown once with the machine's `worker.env` gains a sentence
for a Windows PC: put the same file beside the Windows worker, downloaded from the link it gives for this
platform's release when it carries one, and start it as `worker-windows.md` says. The environment is the
same for both. **Only the owner sees any of this**, as every row is, and **no warning is drawn for a
Windows machine that serves several projects**: the note is enough (`worker-windows.md` § What a job here
can reach). All of it is on the phone.

**`managed`** is shown because it is the only thing that differs between a machine the platform may
destroy and one it may not; the second reads `permanent`, and its row stays until somebody retires
it — from its row here, or with `mix forge.worker.retire`. It holds no `max_workers` slot: that
ceiling is a template's and counts the machines made from it, and a permanent worker came from no
template.

**+ Add a machine** makes a permanent machine for the viewer — the form headed *A machine you boot
yourself*, its submit *Make it* (UX pass, D11) — (`identity.md` § Minting a permanent
machine). It asks one thing — the project it serves first, or none yet, from the projects the viewer
is in — and names no owner, because the machine is the viewer's. What it mints is drawn once, in the
shown-once block project settings uses for a token — one component, `shown_once`, for both: the
machine's whole environment, one `NAME=value` per line, with a sentence saying where it goes — a
file named `worker.env` on a disk labelled `forge-config`, or the provider's user data — and that
only its hash is kept. *Done* dismisses it; the row it made is already in the list, *not connected*
and *last seen never* until a machine boots with it.

**Ending a machine is the owner's decision.** A managed row offers **Destroy machine** and a
permanent one **Retire**, each outlined red behind a confirm that says what will happen, from one
definition each so the sentence cannot drift between uses: *the machine is deleted at the provider,
and its N running jobs are requeued*, or *forge forgets the machine, the machine itself keeps
running, and its N running jobs are requeued*. The id is the client's, so
`Workers.retire_by_owner/2` reads the row scoped to the viewer before anything happens, and
somebody else's id posted by hand is *not here*, exactly as for the other decisions
(`identity.md` § Sequencing). A driver that refuses leaves the row, with its words, and the error
names `mix forge.worker.retire --force` — force is not on this page, and why is `provisioning.md`
§ Whose account. It does not promise a retry: the sweeps retry a destroy only for a machine that is
unreachable or idle, and a machine somebody just pressed Destroy on is usually neither.

**The release is what the machine said, and the hint beside it is what the platform knows.**
`flake.nix` builds the platform release knowing the build of the worker release it ships with
(`worker-tier.md` § Updating a worker); a row whose build is that one reads `current`, and any
other reads `other build`. **Not "older build"**: a build is a hash and hashes have no order, so the
platform cannot tell a machine that lags it from one made from a newer checkout than the platform
itself — which is exactly what building a snapshot before deploying produces. In the usual order of
things it is older, and *other* is the word that is true either way. A node built outside Nix knows
no build and draws no hint; a row that has not joined since the release was on the wire has nothing
to compare and draws none either.

**Each row links to the machine's log**, `/workers/:id` (`12g`): what the platform saw happen to it
and what the machine itself reported — joined, refused, jobs accepted and finished, seeds fetched,
swept, destroyed and by what — newest first, each entry its date and time, source and type over its
message, an error in danger across the whole entry. A job id links to its job page, or a chat's to
the chat, **only in a project the viewer is in**, for the reason a row names a ticket only there;
elsewhere it is its short id as text. It is the machine's history and not a job's: what an agent
did is on the job page. `worker-log.md` is the standard for it. Its title is the machine's short
id and its subline how it stands and where it comes from (*destroyed 2h ago · hetzner-cx22 ·
site*); its identifiers head the content. Its top bar has the queue button like every other inner
page, and the context button back to Machines.

**On a wide screen** (`12o`) the row heads line up as a table — machine, status, doing, template ·
projects, release, the release in warning when it is another build — under column names, with each
row's lines and controls beneath its head; templates and credentials sit in the right column, where
their forms open.

### Templates and credentials

`/templates` lists the recipes machines are created from (`14a`–`14c`, `14f`) and the provider
credentials they spend (`14d`) — one person's own, never anybody else's. The view is in the URL:
`?view=credentials`, `?template=<id>` for one opened, `?new=1` for the new one; a template id that
is not the viewer's opens nothing. An opened template or the new one is drawn beside the list on a
wide screen (`14f`) and on its own below 1440, where the list steps aside.

**A template leads with its ceiling in money**: its `max_workers` times the price per machine, in
**the currency the provider's catalogue reports** (`€0.044/h`, three places; a currency with no
symbol here is written after the figure), because the maximum count is the only ceiling on machine
spend and it belongs beside the price. A template whose price or currency the catalogue does not
report, or whose size it does not sell, draws *no price from the provider*, rather than a zero.
Sums are per currency and never across two. Then how many of the maximum it runs now, as slots, in warning when
full; its identifiers, what each machine is, and the projects that may use it — a template with no
project says it is never used. **A disabled template** carries its flag and its failure in danger,
with Enable. The page's subline adds up every ceiling it can. **The catalogue is read once per
credential per mount** — ceilings, liabilities and the form's sizes share one cache — never per row,
and the images only while a form is open.

**A template** (`14b`) shows its ceiling large — and under it what that comes to over a month,
*≈ €118/mo at the ceiling*, since a provider bills by the hour and a person budgets by the month
(UX pass, D24; a month is 730 hours) — its slots and what happens when they are full, the
machine it makes with its image's build compared to this platform's — the outdated case in warning
— and the projects that may use it, assigned and unassigned in place. Remove keeps its confirm
(*Machines already made from it keep running*). **Editing it shows the form alone**: no ceiling
card above it — the live one in Limits is the one that changes — no Projects and no Remove under
its *Save it*, and Cancel an `xl` outline beside Save (UX pass, D16). **A snapshot says what it carries**: beside a
template's image, and in the image select, the snapshot's worker build — with the same `current` or
`other build` hint — and the protocol it speaks, read from its provider labels (`provisioning.md`
§ A snapshot that speaks the wrong protocol); a snapshot made before the labels existed reads
*unlabelled*.

**A new template is steps in the order the provider needs** (`14c`): account, then machine, then
limits, then what it takes. Before an account exists, the later steps are locked with the sentence
saying why. Size and image are selects filled from the provider's catalogue, with the price and
build in each option; picking a size fills memory and cores, which can still be edited; the limits
step shows the ceiling as it changes. The name is asked above the steps. Max machines is a stepper;
idle minutes stays a number field, because blank — the platform's default — is a value a stepper
cannot say. Only one form is open at a time, because both read one catalogue: opening the new one
puts an edit away.

**Credentials** (`14d`) are the viewer's, write-only: each says how many templates name it and the
ceiling it is liable for, so removing one has a visible cost; Remove keeps its confirm (*Templates
that name it stop being able to create*). The secret fields come from the provider's driver.

**A credential's row carries its image builds** (`?view=credentials`). The platform builds the release's worker image
into an account when a template naming `latest` needs it (`provisioning.md` § Putting the release's
image into an account), so the row of the credential — its owner's only — holds the switch *build
worker images automatically* (a `role=switch` row, as You's push switch) (on for a new credential and every existing one, saved when flipped),
a *Build now* button with what it costs beside it (a few minutes of a small machine on this
account, no confirmation), and the account's last five builds, newest first: when it started, which
worker build, what started it (a template by name, or *build now*), and how it stands — running
since when, built, failed with the provider's or the builder's words, or abandoned at the time
limit. **A build whose builder could not be deleted when it ended says so after its words** (*its
builder could not be deleted and is being tried again*) until a later try deletes it, and then reads as
any other. **Removing a credential** that leaves a builder says which, by the name the provider
knows it by, and that the credential is removed anyway (ticket 93). *Build now* is offered only when it would do something: when the current build is already in
the account or one is running it is not, and the row says which. On a node that does not know its
own release build there is neither switch nor button, and the row says so. With no builds the row
says what would fill it. The words are text, never markup, cut to one line on the row (an ellipsis, the whole in its title) and
in the log. The list is read from what is stored and the switch is saved when flipped, so
a reconnect loses nothing; the row wraps like the rest of the page, and both controls stay reachable
on a phone.

**None yet** (`14e`) gives the empty page to the most important sentence on it: the three things
that make a project able to run — a provider credential, a template, the template assigned to a
project — with what is already done ticked (a credential, or no provider here needing one), the
projects with neither a template nor a permanent machine named in the third step, and the next step
in the dock: *Add a credential* while there is none, *Make a template* after.

**On a wide screen** the machines view's right column (`12o`) lists the viewer's templates — slots
as `2 of 4`, in warning when full — and credentials with how many templates name each, leading to their
views; below 1440 it is not drawn, since the views already lead there.

## Accounts

`/accounts`, `12i`. **Not a top-level page.** It is reached from the title menu's foot and from the
You page, shown only to a node admin, because account governance is not a place work happens and
most accounts never reach it. It needs *a* way in all the same: it is the only surface the approval
perimeter has, and the queue button's count is how an admin learns somebody is waiting
(§ What the queue counts). See `identity.md` § Approval.

Two lists: **waiting first**, with Approve as an outline — two waiting rows would be two
primaries side by side, and the way here is the queue's item — Refuse, and Delete, which frees the
address and keeps its confirm — the difference said once under the eyebrow, *Refuse keeps the
address blocked; Delete frees it to sign up again* (UX pass, D22); then everyone else. **Each row says how the person signed in** — the
identity's issuer and subject — because an identity is the issuer and subject, never the address
alone. The issuer is drawn as the configured provider's name when one names it and as its host
when none does (a provider since removed), the subject as the issuer sent it; an account made on
the host has none and says how it signs in as You says it — *password*, or *email link* with
neither (`SignIn.ways/2`; it said *local*, which You never did — UX pass, D20). Beside the address: how long a waiting account has waited,
*admin* and *you* on those rows, and how long ago a suspended one was suspended. The title's
subline counts the waiting and the accounts.

**Suspend and Make admin ask first** (§ The confirm), naming the account, and so does **Remove
admin on your own row**, which takes away the page you are on; on anyone else's it is one tap.
**Your own row offers no Suspend**, and `Accounts.suspend_user/2` refuses it anyway: a suspended
account is signed out at once, every open page of it disconnected (`identity.md` § Approval), so
it would leave you unable to reinstate yourself (UX pass, D2). *Remove admin* is offered only
while another admin **who can act** is left — a suspended one does not count — which is the rule
`set_node_admin/3` refuses by (review fixes 7, M1). An act from a page whose admin has been
suspended or demoted since it opened is refused in the row: *You can no longer govern accounts.*

## You

`/users/settings`, `12j`. Reached from the account in the title menu and the desktop header. It
holds what is about **this browser**, then what is about **the account**:

- **This browser**: notifications — subscribe this browser to push, which used to be the bell on
  the queue — and **the theme**, a segmented switch of system, light and dark.
- **Account**: how the person signs in — each identity as the accounts page draws it, and
  *password* when the account has one — the email and password forms, and **inference
  credentials** (below), whose form is headed *Add a credential* and submits *Add it*; a credential
  whose provider listed no models says *models not listed*, not *0 models*.
- Then, **after what is yours to set** (UX pass, D20): for a node admin, **Accounts** as a row with
  the number waiting, and **Usage**, a row with the two windows' figures, leading to `/usage`.
- **Sign out**, last.

The push row is drawn only on a node that has push configured, and its switch is the browser's
own subscription, read by the browser: the server does not know whether this browser is
subscribed, so it never draws the switch on or off itself. On an iPhone that is not running from the
Home Screen the switch's refusal says to add forge to the Home Screen first (§ The installed app).

The page is behind sudo mode, which is right for the one place a token is typed.

### Account settings

The caller's **inference credentials** are here because they are the caller's in the same sense as
the email and password: nobody else sees them, a node admin included (`credentials.md`).

**A token is typed once and never shown again, not even back into its own field.** The form is
re-rendered on every change, and a password input's value is rendered like any other, so the field
is written out rather than drawn by the field component and is never given a value by the server.
It is `phx-update="ignore"` so that re-rendering does not wipe what was typed, and it is replaced by
an empty one when an add succeeds. **The form names the harness first** (`codex.md`): Claude Code's
kinds, or Codex's *ChatGPT login (Plus or Pro)* — the folder's `auth.json` pasted into a box of
several lines, so a phone can add one, with how to make a login for forge alone above it — and
*Codex access token (Business or Enterprise)*, with an optional expiry date. The kind is in the
box's id, since an ignored element is never patched and another kind's box has to be another
element.

A row is an identifier line — name (cut to the row, whole in its title), harness and kind, what
the last check found — then what this kind says of itself: for a ChatGPT login its account, plan,
when Codex last renewed it and *in use* / *free* (its owner only); for an access token the days
left before the expiry its creator chose, in warning from seven days, warned about and never
enforced. Then what it has used today, in windows with the weighted tokens counted behind it, the
daily limit beside it if one was set (typed in the same notation, `4M`), and the tokens by kind
behind the figure, **one line per model class its runs used today** (ticket 120: `opus: 41200 fresh
input · …`, heaviest first; a model in no class under its own name, cut to the row with the whole in
its title and, on a Claude credential, flagged as on the job page; runs with no tokens per model, and
what no name accounts for, summed into *model not recorded*). Then **its windows**, five-hour and weekly,
each its usage line, its utilization when one was given, its reset, and *rate-limited* in warning
while it blocks. Then two controls, **Check again** and **Revoke**. The limit says *not enforced* in
the row itself, because it is not, and a figure next to a limit reads as a cap.

**Usage is in weighted tokens here**, as everywhere (`capacity.md` § Usage in weighted tokens): it
was dollars, the one exception to `capacity.md`'s recommendation that dollars leave the operator's
surfaces. A Claude API key's dollar figure is kept per run (`claude_cost_usd`) and drawn on that
credential's row only, since it is the one kind billed in dollars (*Claude Code's figure: $6.25
today*); it is read by no cap and no pick. A Codex credential is checked by its shape when it is
added, its first job being the check, so it has no *Check again*. The figures are as of the page's
last action, not live. Beneath it, **Funds**: the projects
whose pool it is in, each with an `×`, and a select of the viewer's own projects to add one — the
same shape as a template's projects, because it is the same decision about whose money reaches
which project. Revoked rows stay, dimmed and without controls: what was spent through them is still
attributed to them.

**Plan** (ticket 116, `credentials.md` § A credential's plan). Each live row has a **Plan** select
**above Follows**: *not set (counts as Pro)*, Pro, Max, Ultra, Team Standard, Team Premium and Custom — a
Codex credential's only *not set* and Custom — that **saves as soon as one is chosen**, as Follows does. A
line under it says what the plan counts as (*counts 1× on the 5h line and 1× on the week, against Pro*).
**Custom** shows two number boxes, *5h ×* and *week ×* (above 0, at most 100, two decimals), and a **Save**,
and a line saying the weights are multiples of Pro and that forge's plans may change and are updated by
hand; choosing it saves nothing until Save, and a number refused stores nothing and says why beside its
box, keeping what was typed. Its draft survives a reconnect (§ A reconnect is not a reload). **A change
is acted on only while the plan the form was drawn over is still the stored one** (a hidden `was`): the
replay after a reconnect, or a choice from a tab that another tab has changed the plan under since, saves
nothing and draws the row as it stands, where a named plan would otherwise be saved over it. A revoked row
shows no Plan. **The add form** has the same optional Plan select, defaulting to *not set*, with
Custom's two boxes, refused the same way. The row's own windows and spend stay the credential's own,
unweighted.

**Follows and the *now* line** (ticket 100, `credentials.md` § Rules and rulesets). Each live row
has a **Follows** select — the viewer's own rulesets and *no ruleset (priority 0)* — that **saves as
soon as one is chosen**, with no button, and choosing again undoes it. With no ruleset to choose the
row says *no ruleset · priority 0* in plain text. Under it a line says the credential's priority
now and the rule that set it: *now: off, by weekend-off*, *now: priority 0, by before-5h-reset*,
*now: priority 0, no ruleset*, with *off* in the warning colour. **When the priority depends on the
work** — a rule before the first that holds for any work is about a project, chat or job, or a model —
the line lists the cases (*now: chats 0, by chats-first; jobs off, by jobs-off*): by chat or job, by
project, or by model when one of them decides alone, and when two or all three decide together by their
combinations (*chats in game 0, by chats-0; jobs in game 1, by game-1*), each named as the credential's
own sample of work names it. It says *depends on the work* only when the line would pass 160
characters. Like the row's other figures it is as of
the page's last action. A revoked row shows neither, as it shows no Funds. **The section's opening
paragraph says how a pool picks**: the lowest priority now first, and among equals the one that has
used least today for its size — a credential's size being its plan's five-hour weight, 1 when no plan is
set; a credential's priority now comes from its ruleset, and with none it is 0. After the
rows a **Rules and rulesets ›** link leads to § Credential rules, which is reached from nowhere else
(not the title menu).

### Credential rules

`/users/settings/rules` (ticket 100, drawn on the `workbench` page of that ticket, option B and the
drawings marked *Both*): where a person writes the rules and rulesets that decide which of their
credentials is preferred (`credentials.md` § Rules and rulesets). It is their own and nobody else's, a
node admin included. It is in the settings' `live_session` under the section **You**, with *‹ You*
back; it is **not behind sudo mode**, because it holds no secret and a sudo timeout would throw away
a draft.

**Two tabs**, *Rulesets* and *Rules* (`?tab=rules`), under a short paragraph saying what a rule does
and that days and hours are UTC. *Rulesets* lists each one: its name, how many rules and which
credentials follow it (*followed by no credential* when none), its rules numbered in order, each as
its name and its sentence (*weekly resets within 1d → priority 0*), and **Edit**; then **+ New
ruleset**. *Rules* lists each rule: name, sentence, the rulesets that hold it, **Edit**, then **+ New
rule**. **With nothing to show** either tab says that without a ruleset each credential is at priority
0 and a pool spreads by what each has used today for its size, says what a rule and a ruleset do, and offers
**+ New rule**; the empty *Rulesets* tab offers **+ New ruleset** beside it, since a first ruleset is
reached from nowhere else.

**An editor takes the column's place** at every width, with *‹ Credential rules* to go back, as
issuing a token does (`?rule=new|<id>`, `?ruleset=new|<id>`); an id that is not the viewer's draws the
not-found page.

**The rule editor** is one form: a name; **When**, a select of the ten kinds, *always* first, and
beneath it that kind's own fields — days as seven toggles (each at least 44px both ways, with an edge
when not chosen, wrapping on a phone too narrow for seven), a window as *5-hour* or *weekly* with a
time (`30m`, `2h`, `1d`), above or below as a segmented pair, projects as toggles of the viewer's
projects (at least 46px tall), models as a text box of values separated by commas; for *always*, a line
saying it belongs last in a ruleset as its "otherwise"; **Then**, *priority* with a stepper (0–99) or *off*; a line naming the
rulesets that hold it (a change reaches them all); **Save rule** and **Delete**. **The ruleset
editor**: a name; *Rules · the first that holds decides*, numbered, each with its name, its sentence
and ↑, ↓ and `×` at 46px tall, the order kept in hidden inputs of the form; *add a rule…* offering
the rules not in it yet, and **Add**; a line saying what the priority is when none holds; *Followed
by* the credentials that follow it; **Save ruleset** and **Delete**.

**A refused value** stores nothing and says why beside its field, keeping what was typed. **A refused
delete** is a danger notice at the top of the editor naming the rulesets that hold the rule or the
credentials that follow the ruleset, and saying to take the rule out of them first or to choose another
ruleset for the credentials. **Long and hostile
names** (up to 100 characters) are cut with an ellipsis in lists and given whole in their title
(the editor's sentence naming the rulesets that hold a rule prints them whole and wraps),
never push a control off its line and are shown as text. **A reconnect is not a reload** (§ A
reconnect is not a reload): each editor is a form whose draft, the condition's kind included, comes
back from the replayed change. A project the viewer has since left is drawn *a project you are no
longer in*.

### Tokens (You)

**The viewer's own tokens** (`tokens.md`, ticket 96), a section after the credentials, seen by its
owner alone — **not by a node admin**, as for inference credentials. *+ Issue a token* opens the form of
§ Project settings › Tokens under `?issue=token` (on a phone a screen of its own, with `‹ Tokens`), the
rows list only the viewer's, and the issued band takes the form's place. It was *"There is no API
tokens row"* while a user's token could only be made on the host; **that stopped being true** with
this ticket, and `mix forge.token` now makes the token the row describes (*issued on the host*).

## Usage

`22e`, `23a`, `23b`. How much of the inference windows is spent, and what spent it. `capacity.md`
is the standard for what the figures mean; this is how they are drawn.

**Two lines frame the top bar on every signed-in page**: the **five-hour window** as a 3px line
directly above it, full width, and the **week** as the 2px line that replaces its bottom border, a
band sitting below it. Each fills left to right over a `--track` of ink at 10 %:
**below 80 % in quiet ink** (60 % for the five-hour, 45 % for the week), **from 80 % in warning,
from 95 % in danger. Never amber**: capacity is resolved by time, not by a person (`capacity.md`
§ Two objects). On a desktop the same lines run around the header, and **the digits** — a quiet
mono *42 % 5h · 18 % wk* beside the account, taking the lines' colours — **open the usage panel** on a
click or a tap, as the lines do (ticket 116, option T4 of the `workbench` page): they are a button
carrying a ▾ (▴ while the panel is open), and resting the pointer on them does nothing, so no panel
drops over the page when the pointer passes on its way to the account link. `/usage` is reached from the
panel's *Details ›* and the title menu, and from nowhere new. The lines are not drawn on sign-in
screens.

**Each line is the weighted mean over the page's set of credentials** (ticket 116, `capacity.md`
§ Two objects): on a page about a project — the
project, its settings and repository, a ticket, a job, a conversation in it — that project's pool,
which is what its work draws on; everywhere else the viewer's own credentials (`credentials.md`
§ Showing the windows). Each credential counts by its plan's weight for the window, a limited one as full
at its own weight. **A window in which no credential of
the set has reported a utilization draws no fill and no track**, only the bar's edge it replaces,
so an empty set never reads as 0 %; the band keeps its height, because the frame does not move.

**Clicking either line, the desktop digits, or the title menu's Usage row, opens the usage panel**
(`22e`, redrawn in ticket 116), a drop panel — 440px on a desktop — **headed with whose figures they are**
(*game's pool · 3 credentials*, *your 2 credentials*: the panel on a project and `/usage` draw
different sets, and unnamed, 74% then 91% read as one figure moving; UX pass, D7). Per window: the
percentage, its line, its reset and its **pace**, and *N of M credentials reporting · weighted by plan*
(counting credentials, not weight). **It no longer shows *Spending now***: what spent a window stays on
`/usage`. Beneath, **Credentials · soonest reset first**: **the viewer's own** credentials in the set,
ordered by their next five-hour reset (one with none last), each with its name (cut to the row, whole in
its title), its plan in small type, a **state pill** — *free* in quiet ink with a success dot; *limited
until 12:57* or *off, by weekend-off* in the warning colour; *in use by another run* for a held Codex
login, also warning — and **one line per window**: *5h 95% · ↻ 14:53 · in 1h 10m*, *wk 70% · ↻ Wed 16:41 ·
in 2d 2h*, the figure in its tone and the reset time in full ink, a window it never reported reading
*wk —*. On a project's page **the rest of the pool is one unnamed line**, *2 others in game's pool*, with
their weighted figure and the soonest reset among them per window and no state, because a pool holds
other people's credentials and a row that names a credential is its owner's alone. *Details ›* leads to
`/usage`.

**`/usage`** (`23a`, `23b`) is a top-level page, reached from the title menu and the panel's
*Details ›*. **A card per window**: its percentage large, its line, the reset
and the pace, and under the reset *3 of 4 credentials reporting · weighted by plan*; the five-hour card draws spend in 15-minute steps up to now, the time left before the
reset hatched; the week card draws spend per day, each bar's title the weighted tokens it holds. **Beneath, what spent the five-hour window**, by
item, with the running ones marked, switching **By project** and **By model**; a model the job did
not set is drawn as *the project's default*, and **By model is left out of the switch while one
model spent the window**, since it would only repeat the total (kept while it is the one shown).
**Shares are the card's figure split by what each used, in weighted tokens** (`capacity.md` § Usage history, § Usage in weighted tokens), in percent, and
they add up to the card's figure exactly: whole percents handed out by largest remainder to the
card's own rounded figure — not to their sum rounded, which put 95 % of lines under a 96 % card
when the sum came to 95.49999… (review fixes 7, L1) — so three items of 30.3 % read 31, 30 and
30 under 91 %, the 31 going to the first of equals. **Their bars are absolute** — a share of the track,
so a line at 22 % draws a fifth of it, never drawn against the largest line — and the legend says
what they are a share of: *shares of the 91% above, split by what each used; use of these
credentials outside forge is split in with them* (`capacity.md` § Usage history), or with no figure
*share of one 5h window, estimated from tokens used* (UX pass, D6); a share's title gives the weighted tokens counted behind it. The five-hour axis is labelled on
whole hours, and a job that ended otherwise says how in words (*didn't converge*). **Items in a project the viewer is not a member of are one line, unnamed** —
*elsewhere* — counted, because the viewer's credential paid for them, and never titled. On a wide
screen the two cards are side by side and the week's split by project is beside the item list
(`23b`), as shares of the week card's figure in the same way — in windows, estimated, when the
week has none — and narrower it is not drawn, because *By project* above says the same of the five-hour window. By item, the first five
are named and the rest are one line, *N earlier jobs and chats*: running ones first, then newest
first, so *earlier* is true. The page's set is the viewer's own credentials, and its windows are the
frame's lines' own (`ForgeWeb.Capacity`), so the page cannot disagree with the lines over it. The
panel's per-window figures are the lines' too, read once when the panel opens.

**Your credentials** (ticket 116, option D of the `workbench` page) sit between the window cards and
*What spent this 5h window*: a card per live credential the viewer owns — **nobody else's, and no revoked
one** — two to a row from 768px, one on a phone, none wider than the screen. A card is a panel like the
window cards, holding: **its name** (ellipsis, whole in its title, as text however it is spelled);
**a state pill** at the right of the name — *free*, *limited until 12:57* or *off, by weekend-off* in
warning with the card's edge in warning too, *in use by another run*; **under the name the plan as a small
chip** (*Max*, *Team Premium*, *plan not set*), then its weights (*5× · 5×*, or *counts as Pro* with no
plan set); **its two windows side by side**, each its label (*5-hour*, *Week*), its figure large in
`capacity.md`'s tones (quiet below 80 %, warning from 80, danger from 95; never accent), a bar in the same
tone and its reset (*↻ 12:57 · in 1h 10m*), a window it never reported not drawn and with neither reported
*no windows reported*; **a foot line**, its priority now and the rule that set it on the left (*priority
0 · by max-first*, *off · by weekend-off* in warning, the cases when it depends on the work) and what is
running on the right (*2 jobs · 1 chat*, *nothing running*); and **beneath, each running job and chat**
as *What spent* draws an item — the running dot, its reference linked (*game#41 · implementing #2* to its
job page, *chat · game* to the chat) and its title under it. **A running item in a project the viewer is
not in is never named or linked**: *1 job in a project you are not in*. With no credential the section
says *You have no credentials. Add one on your settings page to fund your projects' jobs.*, linking to
`/users/settings`.

**`/usage` is live** (ticket 116): an ordinary LiveView subscribed to the platform's `"credentials"`
topic (`Forge.Events.notify_credentials/1`) as the job and ticket pages are subscribed to theirs. A run
starting or ending on one of the viewer's credentials, a window report arriving for one, or its plan
changing, and a credential **added or revoked** (a second message, `{:credentials_owner, user_id}`, since
the page has drawn no id for one just added), redraws the cards, the list and the top bar's lines
together, so the page never disagrees with itself or with the lines, coalesced to one redraw a second; a
message that names none of the viewer's credentials, or is another owner's, is dropped before anything is
read (`CLAUDE.md` § Rules). A rule switching a credential on or off is the clock
passing, not an event, and shows within the minute's tick; other pages keep only the tick.

**Pace** is the window's average rate since it started, projected to its reset: *full in ~N* when
that projection crosses 100 % before the reset, *on pace* otherwise. It is computed from the latest
utilization and the window's start — its reset less its length, five hours or seven days — so no
history of utilization is kept or needed (`capacity.md` § Usage history).

## Signing in

`21o`, `21p`, `21n`, `21g`, and the pending page. **Drawn in the sign-in frame**: no top bar, no
queue, no usage lines, no version; the logo at 72px or 44px.

- **With an OIDC provider configured** (`21o`), the page is the logo and one button, *Continue with
  `<provider>`*, the provider named as configured and never as the handoff's placeholder; *Other ways
  to sign in ▾* leads to the next screen.
- **Other ways** (`21p`) is password and email link, as a switch. **A node with no provider shows it
  as its sign-in page**, without the back link.
- **The device remembers how it last signed in.** A successful sign-in sets an http-only cookie,
  `_forge_last_sign_in`, a year long, to `password`, `magic` or `oidc:<provider>`; a node with a
  provider then opens on *Other ways* for a device that last used a password or a link — on the
  link for a link — and lists the remembered provider first. A value outside that set, or naming
  a provider the node no longer has, is ignored and never drawn. It names a method, never a
  person: no address, no subject, and logging out leaves it, because it is about the device.
- **Each screen has an address**, `/users/log-in?way=provider|password|link`, so a refusal
  returns to the screen it came from — a wrong password to the password, a dead link to the link,
  a provider's refusal to the provider — and the back link from *Other ways* is a link. **A wrong
  password is drawn under Sign in**, not under the password field, as a whole sentence — *That
  email and password don't match an account here.* — because the refusal is the pair's and the
  page cannot say which half was wrong.
- **Coming back from the provider** (`21n`): if it refuses, the error sits above the button in the
  provider's own code with a plain reading — *It said: access_denied. You cancelled, or your account
  there isn't allowed to use forge* — escaped, and the button is still there to try again. **Only
  the codes OAuth and OpenID Connect register are quoted**, each with its own reading: the code
  arrives on a URL anybody can write, and a page that echoed any string under the provider's name
  would let a link put words in its mouth. Any other code reads as a login that could not be
  completed, and is logged. The
  handoff draws a holding screen *while the callback is checked*; the callback is a controller that
  checks and redirects in one request, so there is no moment to draw one in, and it is not built. A
  new identity lands on the pending page, keyed by issuer and subject.
- **A link sent, and the link opened** (`21g`): the confirmation wears the same head as every
  sign-in screen, the 44px logo beside the word, and asks the question it means, *Is this your own
  device?*, with the common answer filled — **and no button focused**, since one that opens with
  the focus ring reads as already chosen; the first sign-in confirms the address and later ones
  only sign in, both with the same two answers. An expired link goes back to sign-in with
  a red line under the field.
- **Pending** (`/users/pending`) is a sentence and one button, in the sign-in frame: every link the
  frame would draw leads somewhere this account is redirected away from.

## Attaching files

`attachments.md` is the standard for what happens to a file; this is what a person sees. **The files
are for agents**: the pages draw no thumbnail, gallery or preview, and gain no new way of showing a
file. What exists stays — a stored file is a download row, and an image a person references with
`![alt](name)` is drawn by the reference code (§ References).

**Where.** One component, `ForgeWeb.UI.Attach` (`field/1` wrapping the field, `clip/1` the paperclip), on every place a person writes
something an agent will read: the new-ticket form and accepting a proposal; a ticket chat's message and
a project chat's message, and starting either (the project page's form, `/chats` and `/chats/new`); a
question's answer in the queue and on a ticket's page (`questions:send`); a human document's editor; the
way forward's sheet's note; and the *Run again* and *Extend* notes (`MoreRoom.fields/1`).
A transition's comment has no control on the pages and takes files over the API only.
A test fails when one of them stops drawing its paperclip: `attachments_pages_test.exs` for the chat's
reply box, the three forms that start a chat, a new ticket's body, a question card and the document
editor; `project_live_test.exs` for accepting a proposal; `extend_live_test.exs` for the *Extend*
note; `queue_live_test.exs` for the queue's card; `decision_test.exs` for the sheet's note. A
ticket page's own question card has no such test.

**It is one compact control, never a row of its own.** It used to be a full-width *Attach files*
button under every form, and a chat's dock with a question open drew two. It is now a **round
paperclip button** labelled *Attach files* for assistive technology, which opens the same picker as
before:

- **Where the form has a text box, it is inside the box's corner**, as in the reply box (§ Talk), and
  the text does not run under it. Every such field takes it the same way (`Attach.field/1`).
- **A question card in the queue or on a ticket's page**, which has no reply box under it, keeps a
  paperclip as a round button beside its *Send N answers* — and so does a chat's card when the queue
  draws it. **A chat's own card has none**: only the chat's page has the reply box below it.
- On a phone it is a target of at least 44px. With nothing attached it adds no height.

**The files chosen are listed just above the field, only while there are any**: each with its name,
size, progress and *Remove*, **three rows at most, then scrolling inside the list**, so ten files
never push the conversation off a phone's screen. **Waiting is said in words** — *Sending when uploads
finish* — beside that list, because the control is an icon with no room for them. Refusals and *not
sent* stay where the person acted: under the field.

**A chat message, and the opening of a chat, may be files alone**; every other place still needs its
words. With no text, Send sends the message with its files, and a start with files alone starts the
conversation, named after its first file (§ A chat). Nothing typed and nothing attached sends nothing.
**A send with no text whose every file failed sends nothing** — the agent is not woken, no chat is
started — and the files are named as *not sent* under the box.

**Three ways in**: the paperclip opening the file picker (on a phone, the phone's own picker, camera
and library included), dropping files onto the form, and pasting a copied image into it. A pasted
file is named `pasted-<local date-time>.<ext>`, so two pastes are two files.

**While it uploads**, each file shows its name, size and progress and can be removed before
sending; removing deletes the staged upload, which is un-attaching and not a failure, so no agent is
told. **Sending waits for the uploads still running**, then goes; a file that failed or was
cancelled is named as *not sent* beside the box, the rest go, and the agent is told of the file as
attached but not received wherever the words it came with reach it.

**A refusal names the file and the limit** — 500 MiB a file, 10 with one message or note, 100 files
or 5 GiB in the pool — before any bytes are sent wherever the size is known in advance (the page is
drawn with the room the pool has left), and otherwise under the box it was attached in, where the
act's refusal is shown (§ Errors stay where you acted).

**What was sent says what came with it.** Under a person's chat message, a note or an answer on the
ticket's Activity (a rejection or approval, a transition's comment, *Run again*, *Extend*; an answer
is listed there when it came with files), under the ticket's text on Steps and on its Docs row, and
under a human document's version on its Docs row, the names of the files attached with it, each
opening that file's version where it is, when it is text, and a link to its bytes when it is not
(`ForgeWeb.UI.Attach.names/1`, § Reading an artifact). A long name is cut on screen with the whole name in the title;
markup in a name is text; an `.svg` stays a download. A withdrawn file's link says *withdrawn*, and
one that was attached but not received says *not received*.

Activity says `attachment.added` and `attachment.withdrawn`. *Withdraw* is in § Docs.

## Documents

An agent's document is rendered, not shown as source. Source is one tap away — every ticket
artifact's name opens its exact version, read in place with **Raw** beside it (§ Reading an
artifact) — and the roadmap's margin-questions view
needs structure, which source text cannot carry. A document whose name says it is text, a log or
code and data (§ Artifact types) is the exception: it is shown as its text, in a `pre` that scrolls
inside itself, because Markdown would join its lines into one paragraph. This holds wherever a
document is drawn, because every place that draws one draws it with
`ForgeWeb.FileType.render_document/3`.

**The ticket's text keeps its single newlines.** The `ticket` document is typed by a person, often on
a phone where Enter ends a line, so wherever it is drawn — Steps, its row on Docs, the wide
aside, the queue, Changes — a single newline is a break, as in a chat message (§ Talk). So is a
schedule's body (§ Workflow). `render_document/3` decides this by the name, `ticket`, and says it
in what it returns (`{:typed, html}`, drawn in `.doc.msg`); every other document joins its lines as
Markdown does.

### References

Markdown that the platform draws can point at the artifacts around it, and **everything that draws
Markdown resolves them**: a presentation, a document wherever it is drawn, and a chat's messages.
`ForgeWeb.Markdown.to_html/2` takes the resolutions as an argument, so a caller that passes none
does not compile; `Forge.References` decides what a name means.

**The forms.** `![alt](screenshots/queue.png)` and `[text](plan.md)` name an artifact as its scope
keeps it. Followed by `@N` (`queue.png@2`) it is exactly that version, and by `@latest` the newest.
`archive/<n>/` before any of the three names ticket `<n>` of the same project (`archive.md` § Also the
form of a reference): **a way of naming a file, not a folder** — nothing is mounted for it — whose
version is spelt `queue.png@2`. Digits carry no leading zero, the match is exact (no `./`, no case folding, no
URL-encoding), and a name that holds an `@` itself wins over the reading with a version.

**Which version.** A bare name is pinned: the newest version that existed when the referring text
was written, or that the same job wrote (a job's screenshots are kept in the same transaction as
its document, and a timestamp alone would catch them only by the second). A version of another job
in the same second counts as before. A conversation is one job across many turns, so for it "the
same job" narrows to the same turn: a version of a later turn never changes what an earlier one
shows. `@N` is that version whenever it was written. `@latest` follows new versions, in an approved
document too — the one form whose picture changes after it was written, chosen as such. Another
ticket's bare names are pinned by the clock alone. **A file that came with a text is the text's
own, whatever the clock says** (ticket 80): a person's text and the files attached with it are one
act written in two statements, and a second boundary between them made the picture "not on this
ticket" about one admission in five; the file is visible to the very version it was attached with
(`attachments.to_version_id`), and to no other version's bare name by that route.

**What is drawn.** An image that resolves to a raster blob (§ Addressable artifact versions: the
same test serves and draws it) is an `<img>` inside a link to the same numbered address,
`loading="lazy"`, at its own size scaled down to the column and never up. **Every other image is a
muted note and is never fetched** — alt text, the name asked for, and why: not on this ticket, not in
this conversation (a project chat's own files), no such version, not drawn as an image, no such ticket, not on ticket *n*, outside the project, not
resolved by the caller (*is not shown*), or *withdrawn* (an attached file a person withdrew,
`attachments.md`). A remote
URL, a `data:` URI, `//host` and a path into the app are among those: no `<img>` for them exists in
the page. A link that resolves goes to that version's read page, `…/read` in its own scope (§ Reading an
artifact), and a link to an image to the image's bytes; one that does not keeps its text and loses its target, except `http:`, `https:`, `mailto:` and
`#fragment`, which stay.

**Where a name is searched.** The ticket for a ticket's text and a ticket conversation's; a project
chat's own documents for a project chat's. A message has no version, so its moment stands in: a
reply sees up to and including the recording of its own turn, a person's message what was recorded
before it was sent, a reply still streaming what exists as it is drawn. **A schedule's body**
(§ Workflow) resolves nothing, because the ticket its references would resolve in does not exist
yet: a picture is the note *is not shown*, a link to an artifact keeps its words and loses its
target. Once the schedule admits a ticket, that ticket's text resolves the same words in its own
scope.

**Attached files** (`attachments.md`) are `attachments/<file>` in the scope that holds them, so
`![alt](attachments/shot.png)` is drawn in a ticket's text, its documents and its chats, and in a
project chat for that chat's own files. A withdrawn version is the muted note *withdrawn*.

**A secret in a picture is not hidden.** The worker masks secrets in text, not in groups of files
(`secrets.md`), so a key on screen when a screenshot was taken is in the picture, and is now drawn
without a click.

### How a document is drawn

Rendered document bodies are the one place the product styles Markdown, and they do it from a
scoped block of CSS (`.doc`) on the tokens rather than from `@tailwindcss/typography`: the plugin
brings its own type scale, and this note already has one. Headings step down from the panel size
and never reach the page title, lists keep their markers, and the body is the sans face at body
size — a document is language, not an identifier. Fenced code in a document is mono with
ligatures off.

**A document body never widens its column.** Whatever an agent wrote — a 300-character URL, a wide
table, an unwrapped fenced block — is contained: `min-w-0` on the column so a flex child cannot push
past it, `overflow-wrap` on prose, and `overflow-x: auto` on the block elements that legitimately
cannot wrap (`pre`, `table`). Content that overflows scrolls inside its own box. It never reaches a
neighbouring column, which is the failure this rule was written for.

**A document body never leaves its box.** Every list item the renderer writes is inside a list,
checked on the tree the sanitiser writes out (`ForgeWeb.Markdown.Contain`). A browser reads a list
item with no list as the end of the item around it, and a chat message and a job's stream entry are
both items: one such `li` in an agent's text used to close the message, then the list, the scroll
pane and the column, and every later message landed in the frame (ticket 126). Where the parser
leaves a bare item after a list it joins that list; any other bare run gets a list of its own.

The body sits on `--surface-1` inside an 8px block, because a document is the one thing on the page
that is not the product's own writing, and the ground is what says so.

## Pages

`pages.md` is the note; this is how a page and its bar are drawn. A page opens on a forge page of its
own, `/tickets/:project/:number/pages/:name` or `/chats/:id/pages/:name`, in a live session of its
own (it forces a full page load on the way in). Always the latest version.

- **The bar** is slim and sits **outside the frame**: forge's own element, which nothing the page
  draws can cover, move or restyle, so a page cannot pass itself off as a forge screen by hiding it.
  It holds a way back, the page's name as text (cut, the whole name in its `title`), *written by an
  agent in `<state>` · v`<n>`* or *written in a chat*, the save state, the read-only reason when
  there is one, and the outside-access toggle. It names no outside address.
- **The save state** is *saved*, *saving*, *offline · `n`* (the changes waiting) or *refused* with
  the reason. It is drawn by a script hook in an element the server never patches
  (`phx-update="ignore"`), so it can change while the socket is down. Saves made offline are held
  and sent on rejoin, in order, none dropped and none twice; a reload, a closed tab or another
  device keeps none (§ A reconnect is not a reload). Leaving with saves waiting gives no warning:
  the *offline* count is the only sign.
- **A newer version** published while the page is open shows *newer version · reload* in the bar;
  nothing reloads the frame by itself.
- **A packed ticket's page** draws a notice in place of the frame, saying the ticket is packed and linking to the ticket's archive notice. **A removed file is drawn as removed inside a page**:
  an image is replaced by the words drawn in it, and a video or any other removed file does not play and
  offers no download (`pages.md` § The file door's answers).
- **Read only** (a done or cancelled ticket, an ended project chat) says so in the bar with why, and
  the page's script is told so it can say so in its own way; a save it attempts anyway is refused
  and the bar says so.
- **The toggle** lets the page reach any outside address, for the person viewing and on that page
  only, across its new versions, until they switch it off. Every other viewer starts with it off.
  Switching it is recorded (`page.outside_access`).
- **The frame fills the rest of the screen at every width**, with the installed app's safe areas
  (§ The installed app). It is an `iframe` with `sandbox="allow-scripts"`, `referrerpolicy="no-referrer"`
  and `allowfullscreen`; a page's video plays and scrubs from its own files.
- **A value is never drawn by forge**: a key name is text wherever forge shows one (the raw log), and
  there is no table of a page's data in forge's screens.
- **Not in the installed app's cache**: the service worker keeps only the offline page and static
  files (§ The installed app), and a page is not among them.

## Artifact types

An artifact's row carries its kind, so a build's package, its log and the plan beside them are told
apart at a glance: a list of them is read by shape before it is read by name. It is drawn on every
row and chip that is an artifact: Docs, a job page's *Wrote* and a command's log, a way forward's sheet's
pinned versions. Where an artifact is named inline among other identifiers — the
queue sentence, a question's answer, a human state's editor — it stays words.
`ForgeWeb.FileType` is the one place a type is decided.

The type is the name's extension, **except a page's row**, which takes the `page` tile
whatever its member files' extensions are (`FileType` gains `:page`). A document, which is text by construction, is Markdown unless its
extension says text, a log or code; a blob with an extension not below is a *file*. It is never read
from the bytes: drawing a row must not cost a store read.

| Type | Extensions | Glyph | Hue |
|---|---|---|---|
| Markdown | `.md` `.markdown`, and a document or presentation of any other name | `md` | 210 (`--doc`) |
| text | `.txt` `.csv` `.tsv` | `txt` | neutral |
| log | `.log` | `log` | neutral |
| code and data | `.json` `.yaml` `.yml` `.toml` `.xml` `.html` `.css` `.js` `.ts` `.ex` `.exs` `.heex` `.py` `.rb` `.go` `.rs` `.java` `.kt` `.swift` `.c` `.h` `.sh` `.sql` `.nix` `.diff` `.patch` | `{}` | 175 |
| image | `.png` `.jpg` `.jpeg` `.gif` `.webp` `.svg` `.avif` — all but `.svg` are served inline and drawn when a document refers to them (§ Documents → References) | `img` | 340 |
| archive | `.zip` `.tar` `.gz` `.tgz` `.xz` `.bz2` `.zst` `.7z` `.jar` `.aab` | `zip` | 95 |
| Android app | `.apk` | `apk` | 125 |
| file | anything else | `file` | neutral |
| page | a declared `name@` (`pages.md`), whatever its files' extensions | `pg` | 260 |
| changeset | the `changeset` blob, which is a commit and not a file | `±` | neutral |

The glyph sits in the `TypeIcon` tile — 26px, 20px in a chip — tinted with its hue at 16 %, on a
6px radius and unbordered: it is not a control, and the row it sits in is. The tile is the only
thing the type colours; the name beside it is an identifier and stays mono `--ink`. The hues are
§ Colour's *file type* and nothing else's. The tile carries its type's words for assistive
technology, since a glyph alone says little to a screen reader.

**An Android app is first class.** Its Docs row says *Android app* beneath its name, and its address
serves it as `application/vnd.android.package-archive` rather than `application/octet-stream`,
still as an attachment — unless its bytes are small, valid text, which no real package is (an
`.apk` is a zip), and which is then shown as text like any other (§ Addressable artifact versions).
The media type is what tells a phone's browser the download is an app to hand to the package
installer, rather than bytes it saved. That a phone then installs it from the row is unobserved
here: it is tested as headers, and no package has yet been installed from a forge page.

## Addressable artifact versions

`…/artifacts/:name/:version` serves the exact bytes of one version, to an authenticated operator. It
is what a name that is not text links to, and **Raw** wherever a text version is read (§ Reading an
artifact): rows in Docs, the produced list on a job, transcripts, a decision's panel, the queue
item, a conversation's details.

**An artifact has the address of its scope.** A ticket's is under the ticket,
`/tickets/:project/:number/artifacts/:name/:version`. One scoped to a conversation
(`artifacts.job_id`) — a project chat's documents, and every conversation's proposals — is under the
conversation, `/chats/:id/artifacts/:name/:version`, and served to whoever may open that
conversation: a member of its project, the same guard as `/chats/:id`. `ArtifactController`
resolves the name within the one scope the address names and nowhere else, so a version of the same
name in another scope is not reachable through it. A ticket chat's documents are the ticket's, so
they are under the ticket. A conversation's Docs lists every version it wrote, each row opening it (§ Reading an artifact).

**There is no versionless form.** `…/artifacts/:name` would have to mean "latest", and the word
appears nowhere in this product for the same reason approval attaches to a version and not to a
name. The one exception is `@latest` in a reference from Markdown (§ Documents → References), which
is resolved when the page is drawn into a numbered address.

**Every response carries `content-security-policy: default-src 'none'; sandbox`**, text, images and
downloads alike, on the session routes and the API's raw route: if a browser ever lays a version out
as a page, nothing in it runs. (An image drawn inside a page is unaffected.) That is every response
that sends a version's bytes; the changeset's redirect and a 404 on the session routes keep the
browser pipeline's policy, and the API's errors are JSON.

- A **document** serves its stored text as `text/plain`, front matter included. The rendered view is
  Docs — the ticket's or the conversation's — and a decision that pins it; this route is the source
  behind it.
- A **blob** is fetched from the store by its key and served as `text/plain` when it is text no
  larger than a document may be. Anything else — a package, a screenshot, a large log — is served as
  `application/octet-stream` with `content-disposition: attachment` — an `.apk` as
  `application/vnd.android.package-archive` (§ Artifact types) — copied from the store to a temporary
  file and sent from there rather than read into memory: a download, never rendered. **A raster
  image is the exception:** a blob named `.png` `.jpg` `.jpeg` `.gif` `.webp` or `.avif` is served
  with its `image/*` type and `content-disposition: inline` (the versioned filename kept for a
  save), whatever its bytes and however small — decided from the name before the text check, so
  that a version drawn as an image is a version served as one. `nosniff` makes a `.png` full of
  markup an image or nothing. **`.svg` stays a download**, small text included: it can carry script,
  and at a same-origin address it would run in the operator's session. A *document* named `x.png` or
  `x.svg` is text, as every document is. A group's file is named `group/file`, and its address
  carries the name as one encoded segment.
- A **changeset** is not a file. `git:<sha>` names a commit, so the changeset's address redirects to
  the ticket's Changes view, which is the rendering of a diff. Nothing tries to serve it as bytes.

The version's page in forge's frame is `…/artifacts/:name/:version/read` (§ Reading an artifact),
and this address stays the bytes: a version has one address, and its reading is a path beside it
rather than a parameter on it, so that what an agent or a script fetched at the address is what it
was always given.

## Reading an artifact

**A text artifact expands where it is named, with Raw beside it.** A tap on a row, a chip or a link
that names a version — Docs' rows and earlier versions, the chips on Steps and under *What it
holds*, the files that came with a message, a note or the ticket's text, a decision's pins and
*built from*, the queue's documents and *Read* links, a job's *Wrote* and its command's log, the
document an answer was asked in, a release's files — unfolds the version underneath, drawn as Docs
draws it (§ Documents), with **Raw** (its bytes at its address) and *Close* at its foot. A second
tap folds it. `ForgeWeb.Peek` is that control and `ForgeWeb.ArtifactRead` what it reads.

- **Text is decided from the name and kind, never from the bytes**, as the tile is (§ Artifact
  types): Markdown, text, a log and code expand; an image, an archive, an app, the changeset, a page
  and a file of no known type keep their link to their address (a page opens its own screen).
- **Nothing is read until it is opened**: a list of forty rows reads nothing, and an open body is
  the server's, so a patch of the page around it keeps it. When the row comes to name a newer
  version while it is open, that version is read in its place.
- **A text larger than a document may be is drawn as its head and its tail**, with how much was
  left out said between them (`Forge.Artifacts.excerpt/3`): a log says what it was doing at the top
  and why it stopped at the bottom. Its whole is Raw.
- A withdrawn file says *withdrawn* where its body would be, and has no Raw.

**A link in prose opens the version's page**, `…/artifacts/:name/:version/read` (`ForgeWeb.ArtifactLive`):
a reference in a document, a presentation or a reply (§ Documents → References) cannot unfold inside
a sentence. The page is the version under its name and number with **Raw** in its head, in the
frame of the ticket or the conversation it belongs to, guarded as that page is. An image reference
is still drawn as the image, from its bytes.

**Not here:** the jsonl transcript a swept line links to (§ Activity) is a whole session's log at a
versionless address, and stays a link.

## Where the previous sections went

Code comments cite the previous version of this note by section. Each of those names, and where its
content is now:

| Previous section | Now |
|---|---|
| The affordance rule | § The affordance rule (the answer row and option card are § The affordance rule's choice row) |
| The three axes | § The three axes |
| Type, Colour, Space, measure and targets | § Tokens; the per-route measure table is § Three layouts |
| Navigation (the nav row, the version, Accounts, Chats is a destination on both) | § The frame, § The title menu, § Accounts, § Chats |
| Motion and structure | § Motion and structure |
| Semantics that must not be lost | § Semantics that must not be lost |
| A reconnect is not a reload | § A reconnect is not a reload |
| The queue item | § The queue, § What each kind shows |
| Answering questions | § The question card |
| Not waiting on you | § Not waiting on you |
| The work screen (the frame, header, context strip, details sheet, tabs) | § The phone, § The ticket, § A chat, § The bottom strip |
| Talk | § Talk |
| Changes (and the review page) | § Changes |
| Docs | § Docs |
| Activity | § Activity |
| Decide and Timeline | § Steps (the table there), § The details |
| The Accept area | § The Accept area |
| The phone (the bottom bar, More, the board stacked, tables reflowed, push) | § The phone, § The title menu, § Push follows the queue |
| Creating things | § Creating things |
| The projects page | § The projects page |
| The project page | § The project page |
| Project settings | § Project settings |
| Account settings | § Account settings |
| The capacity gauge in the top bar | § Usage |
| The workers page | § Machines |
| A job waiting for a machine | § A job waiting for a machine |
| Documents, References | § Documents, § References |
| Pages | § Pages |
| Artifact types | § Artifact types |
| Addressable artifact versions | § Addressable artifact versions |
| The project's repository | § The project's repository |

## The explorer

`/tickets/:project/:number/builds/:job_id?path=…`, **a page inside the ticket's frame, like a job
page** (ticket 84, `worker-tier.md` § Looking into a copy). The copy and the folder are in the
address, so a reload, a reconnect or a shared link opens the same place; the name of the copy is
the job that kept it. Every member of the project may open it, and nothing is recorded about who
looked.

- **The header** names the machine and the command that kept the copy and says how long it is held:
  *held as it was until 14:32, 10 minutes after the last action*. At the top of a copy, the saved
  sizes of its ignored folders, largest first, and the total of everything else; a copy kept by a
  release that saved none says so (`ForgeCore.WarmBuild.no_folders_sentence/0`). Folder sizes are
  **never measured while browsing**.
- **A folder** lists its entries, folders first then files, in name order: the name, a file's size
  or a folder's number of entries, and the time. More than 200 shows the first 200 and *show 200
  more*. **A file** opens to its size, time and SHA-256, with its text up to the first 1 MiB (*showing
  the first 1 MiB of 40 MiB* when longer); one that is not text shows its facts and **Download**. A
  link shows its target as text and is never followed. **Download** is on the whole copy, on any
  folder and on any file, and names the size before it starts where it is known (a file, the whole
  copy, a saved ignored folder). A name with markup, 300 characters or bytes that are not valid text
  is shown as text, never markup, and breaks at any character (`break-all`, `min-w-0`) rather than
  widening the page on a phone.
- **When the machine cannot answer, it says so in words, never a spinner alone**: *Asking build-2…*;
  after 15 seconds *build-2 did not answer in 15 seconds* with **Try again**; *build-2 is not
  connected. This copy can be explored when it reconnects, until <two days after the ticket's last
  command there>.*; *build-2 runs an older release: update it to explore this copy.*; and *This copy is
  no longer on build-2*, saying it was replaced (linking the command that replaced it) when a later
  command kept a build there, swept when it is past its two days, and no more than that otherwise.

**Built** (ticket 84). Not verified here: a real phone, and a real machine's answers.

## How a return starts (ticket 119)

The choice of how the next attempt of an agent state begins (`workflow-grammar-v1.md` § How a return
starts), drawn by `ForgeWeb.Components.StartSwitch` wherever a person makes an attempt, and its
record drawn where one is read.

- **The switch** is the design system's segmented control (`forms/Segmented`): *Auto · Carry on ·
  Compact · Fresh*, four radios in one row inside the sheet's form, so a change reaches the page and
  a rejoin gives the pick back (the form's draft holds `start`, and `start_for` names the way it was
  held for, so a choice made under Extend is never carried to Run again). Extend has the first three:
  it continues its own job's session. It is drawn **under the facts** of Extend and Run again and
  **above the note** of a move, a jump and a hand-back.
- **What it opens on**: Run again *Fresh*; Extend *Carry on*; a move the way the workflow's own value
  comes to now (a by-size value is drawn as the way it decides at this moment, and so is a workflow's
  *Carry on* or *Compact* over instructions that changed, which comes to *Fresh*: the form is drawn on
  what pressing it as it opened will do, and the person picks *Carry on* or *Compact* to carry anyway).
  The line under the opened word is the workflow's own request decided now, not a person's choice. Leaving it on the word
  it opened on is no choice (the form sends nothing), and the workflow decides under the lock; any
  other word is the person's, and so is a *Carry on* or *Compact* named over the API even when it is
  the workflow's own, because only a person may carry across changed instructions.
- **The line under it** says what the picked word does now, from the same rule the act will use
  (`Forge.Jobs.Start.offer/5`): *Carries on from attempt #1's session: its context is 120k, below
  150k.* · *Compacts attempt #1's session first: its context is 412k, at or above 150k.* · *Starts
  fresh: attempt #3 failed, which Auto does not carry on.* · *Starts fresh: the instructions changed
  since attempt #1, so its session is not carried on.* (and, for a person who carries anyway, that
  they chose to). Figures are rounded for reading (`412k`, `1.2M`) with the exact figure in a title.
- **Nothing to carry**: where the attempt before kept no session there is no switch — only *Starts
  fresh: attempt #1 kept no session to carry on.*, because a switch that could only refuse is noise.
- **The way rows** say it at their end (*· carries on its session*, *· compacts its session first*,
  *· starts fresh*), so the choice is seen before the sheet is opened.
- **A refusal** — a carry with nothing to carry, a word that is none — is worded by
  `Forge.Operator.Actions.describe/1` through `Forge.Jobs.Extensions.explain/1` and keeps what was
  typed; the forms read their offer from the same `Forge.Jobs.Start.previews/2` on the ticket page,
  the queue and the JSON API (`offers.starts`).
- **The job page** has two rows under *attempt*: **began** (*Carried on from the previous attempt's
  session — Auto: its context was 120k, below 150k*; *Compacted the previous attempt's session, then
  carried on — chosen by a person*; *Started fresh — the first attempt of the state*) and **chosen
  by** (the person's address, the workflow at the transition, state or defaults, Auto, or forge).
- **Steps** adds *carried on*, *compacted* or *fresh* to an attempt's row where it is worth saying,
  and nothing for a first attempt.
- **The Workflow view** says a state's own `on_return` or `defaults`' at the end of its words
  (*resumes on return*, *by size: below 150k resumes, else compacts*) and a transition's `start` after
  its outcome; **Auto is said nowhere**. The map's drawn arrows do not carry it yet (§ Not built yet).

## Not built yet

- **The backlog page and a proposal item on a real phone** (ticket 127): headless Chromium at 375, 768 and 1440 measures that no row's title is squeezed below 180px and that *Put on hold* is on screen and under a finger at 375×667. Not verified: a real device, a push of a proposal to a real phone, and a drag on a touch screen.
- **The Workflow view's map arrows do not say a transition's `start`** (ticket 119): the flow list
  beside the map does, after the outcome, and the state's words are on the node; the drawn arrow is
  not widened for a third label.
- **Reading a change file by file and colour in the browser** (ticket 117): headless Chromium checks that
  C#, Visual Basic and Elixir are coloured, that colour survives a patch of the page and a reconnect, that
  every request is to forge's own origin and that the File · Diff switch keeps the reader's line within a
  few pixels. **Not verified:** a real phone's scroll (the slices load by an `IntersectionObserver` a
  headless Chromium drives only by scrolling), iPhone Safari's WebAssembly under the new policy, the
  grammars' timing on a slow phone and a real 649 KB / 157-file change from a real project.
  `flake.nix`'s `platformDeps` hash changed with `mix.lock` (Lumis and the packages that came with it
  are gone); it was learned with `nix build .#packages.x86_64-linux.forge.mixFodDeps` and the build
  repeated with it.
- **Pages** (ticket 66): what `pages.md` § Not built yet lists is not built here either.
- **Access, on a real phone** (ticket 109): headless Chromium at a phone's size checks that the grant
  sheet's **Grant** is under no other element and inside the viewport at 375×667 and with the
  keyboard up, with the insets and keyboard that headless Chromium can be given. **Not verified:** a real device's keyboard and the visual
  viewport's numbers over the sheet; the sheet's draft after a real reconnect (not a hard refresh);
  and a push for a request on a real phone (§ Push follows the queue).
- **A Windows machine's row** (ticket 101) has been drawn only from fixtures, two Windows rows on the
  Machines fixture fleet (one idle with Git LFS too old, one busy and a release behind), and never from a
  real PC's report: what Git, Git LFS and bash print for `--version` on a real machine, and how long a
  path or a version string is, are `worker-windows.md` § Not verified here.
- **The way forward and the phone's frame, on a real phone** (ticket 107): what headless Chromium at a
  phone's size checked — the bar's place and size at 412, 375 and 360, the strip following the
  keyboard and not the focus, the dock staying at the foot, the box keeping its caret and its six lines,
  the insets as `Emulation.setSafeAreaInsetsOverride` gives them — is not what a real device does. Not
  verified: Android's back gesture closing the keyboard and the strip coming back; the visual
  viewport's numbers after coming back from the background; `viewport-fit=cover` and the status
  bar's real inset in the installed app and on an iPhone; the keyboard's real height beside the
  caret on a box of six lines; the running dot's pulse on a real screen. **The job page draws no
  *Talk*** (it is not a conversation).

The code at this commit follows the previous version of this note (§ Where this comes from, and
what is built). Each
line below is something this note says that the code does not do yet; a change that builds one
removes its line. Until then, where the two disagree, the code is the previous design and the
previous note describes it.

- **Loading on a touch scroll has not run on a real phone.** The pages that read a page at a time
  (§ Activity, § The job page, § Talk) load the next one when the reader reaches the old end, by an
  `IntersectionObserver` that the suite cannot drive and a headless Chromium at a phone width only
  scrolls; the fallback button is what the suite does exercise.
- **Attaching files** (`attachments.md`): `bin/look`'s `fill` on the paperclip's file input chooses a
  file — the input is hidden the way `sr-only` is, not by opacity, which a browser driver would
  refuse — and ticket 71 watched one and ten files go up and be listed, three rows and then
  scrolling, in headless Chromium. What has not run in a browser is the refused and *not sent*
  states, drop and paste, and the picker on a real phone (camera and library), so those are under
  test only as the server's half and the markup.
- **Dragging**: `bin/look` has no drag step, so only the drag's server half — the event it pushes
  and the reply that says whether the order stands — is under test, for tickets and for milestones;
  the pointer handling, the restore on that reply and the cancel on a dropped socket have not run
  in a browser.
- **The way forward's sheet**: the check's time in a changeset's meta line.
- **The queue**: a changeset's check and its time in 18a's meta, and the list rows' track ticks.
  The question card's tabs and split pane are drawn in the queue and in a chat; the ticket draws
  the tabbed card without the pane's handle. Options are 46px rows at
  every width, not the desktop's 34px (`2d`).
- **The ticket**: rows new since the person last looked are marked in Activity, and not yet in
  Steps; the job's chip sits in the dock above the strip
  rather than in the strip's right slot; Steps' line-and-dot is the ticket's own, not yet the
  project Workflow view's; a stuck ticket's subline says `stuck` without its age (§ The three
  axes), because nothing records when it stuck.
- **Talk**: the person's and the agent's bubbles are told apart by ground and by the speaker's
  heading, both full width, not by side — though on a phone the person's is set in 24px from the
  left, so a glance down the column says who spoke.
- **Changes**: the foot's neighbouring files are links, not a swipe. (The whole file's *Diff* side
  draws the lines a change took out between the rest, as `19e` does.)
- **The job page**: the job's chip sits in the dock above the strip, as the ticket's does, rather
  than in the strip's right slot.
- **The repository**: the branch sheet's fold of a long group (`10b`'s *2 more*) and the age of a
  branch that is neither the default nor a ticket's; a file added by a commit is not marked *new*
  on the commit page.
- **The Accept row** of a chat step has no document age and no *Read* in its meta line (§ The
  Accept area, `16f`–`16i`), and **the wide step document** does not highlight the passage an open
  question is about.
- **A chat's merge row with no `commit-message`** draws a disabled *Merge*, where § A chat draws no
  button; with a conflict, *Resolve ›* still goes to the two ways out.
- **A pinned version's tile in the sheet** is `changeset` or `doc` by the pin, not the pinned artifact's file type
  (§ Artifact types).
- **Chats**: *End* is drawn on `/chats` only, not on a ticket's or a project's Chats, and on a
  live row that is not a workflow step's.
- **The ticket's details**: *Cancel ticket* is a quiet button in danger red, not outlined red
  (§ The affordance rule).
- **Docs**: a row does not say where its version is pinned, and the approvable group is headed
  *Waiting on you*.
- **Settings**: Branch and mirrors draws the default branch before the mirrors.
- **Machines**: the minted machine's notice is dismissed with *I have copied it*, not *Done*. A
  machine row's refusals other than Destroy's, and You's refusal to assign a machine, are drawn at
  the head of the page or under the whole list, not by their button (§ Errors stay where you
  acted).
- **A model's and an effort's options** are the union over every ready, busy or idle worker on the
  node, not the harnesses connected now.
- **Sizes this note states and the code does not draw yet**: strip tabs size to their label
  (`flex: 1 1 auto`), not equal width, and the segmented switches' options are uneven too; the top
  bar's title is 14/500, not 15/600; the queue sentence is 20px, not 19; a `ChoiceRow` without a
  detail line is 46px, not 52; some phone targets are under 44px — question tabs and send at 40,
  the panel's handle at 22; the light theme's scrims are 25–35 %, not 60–70 %; there are three
  inline stroke SVGs, not two (the offline mark as well); and syntax attributes take the atom
  hue (175), not 345.

Left out on purpose, and not coming with this design: a holding screen while an OIDC callback is
checked (§ Signing in), the diff between two
versions of a document (§ Docs), the *Not allowed*
variant of not found **for a project** (§ Not found: a non-member is told only of a miss; the
not-allowed wording is drawn for `/accounts` alone), and preselecting a chat step's outcome (§ The
Accept area).

Still unbuilt from before the redesign, and still specified only in the earlier handoff:

- Message state (queued, retrying, failed, confirmed) and a client outbox with an idempotency key
  per answer. Until it lands, a send is confirmed by its toast.
- Document-with-margin-questions at desktop width.
- A `/tickets` finder across projects.
