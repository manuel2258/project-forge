defmodule ForgeWeb.WayForward do
  @moduledoc """
  **Where a ticket goes next, drawn one way wherever it waits** (`docs/design/ui.md` § The way
  forward, ticket 107): a bar at the foot of the page and the sheet it opens.

  The bar holds the way the workflow goes forward as one wide amber button named for what it does
  and where the ticket goes — *Approve and merge*, *Accept, go to planning*, *Extend implementing*,
  *Hand back, continue refining* — and **Other ways ▴** beside it. The sheet lists every way, the
  forward one first and preselected, each with a line on what it does, the other states folded, a
  note, and one button named for the pick.

  **One model, one function: `build/2`.** It is pure: from what a page already holds of the ticket
  (`inputs`, below) it returns the ways, which of them is the forward one and why, and what the
  sheet is keyed on. The forward way is decided in this order, and nowhere else:

    1. a pending approval gives **Approve** — *Approve and merge* when it merges, else *Approve,
       go to `<to>`*;
    2. a chat step with exactly one open outcome gives *Accept, go to `<to>`*; with several there is
       **no** forward way, because no outcome is preselected (`ui.md` § The Accept area);
    3. a taken-over ticket gives *Hand back, continue `<state>`*;
    4. a stuck ticket that `Forge.Jobs.Extensions.offer/1` offers gives *Extend `<state>`*;
    5. a human state resting with exactly one offered transition gives *Move to `<to>`*;
    6. anything else has none, and the bar is *Pick a way forward ▴*.

  **Most ways take one press.** The bar's button acts as soon as it is pressed when the way needs
  nothing typed and has no warning to read (`direct`): it opens the sheet with the way picked for
  *Extend*, which has fields, and for *Accept* while questions are open, whose warning must be read.
  Every press carries what it was drawn on — `shown` for an approval, `seen[...]` for a step, `job`
  for Extend — and a press on something that is no longer what waits is refused in words by the
  operation (`ForgeWeb.Operator.Decision`), never taken as the newer thing.

  **No new operation.** `action/3` turns the pressed way into the event the page already handles:
  `decision:decide`, `decision:accept`, or one of `ForgeWeb.Operator.Actions`' (`transition`,
  `retry`, `extend`, `hand-back`, `keep-work`, `take-over`), each with the guard it has.

  The state is the page's `decision_*` assigns (`ForgeWeb.Operator.Decision.init/1`): whether the
  sheet is open, the note, the way picked and whether the other states are unfolded. They belong to
  what waits: when `key/1` changes — decided elsewhere, a newer version, another visit — the sheet
  folds and drops its note and its pick (`ForgeWeb.Operator.Decision.fold/2`).

  The queue (`place: :queue`) offers no jumps, and a transition that approves or merges is a *link*
  to the ticket there, not a way (`ForgeWeb.Operator.Actions` passes `approving: false`).
  """

  use ForgeWeb, :html

  alias Forge.Engine
  alias Forge.Tickets.Past
  alias ForgeCore.Workflow
  alias ForgeWeb.Components.{MoreRoom, StartSwitch, StepAccept}
  alias ForgeWeb.Format
  alias ForgeWeb.Operator.{Actions, Decision, Drafts}
  alias Phoenix.Component

  @type place :: :ticket | :talk | :job | :queue

  # -- the model -----------------------------------------------------------------------------

  @doc """
  The ways of a ticket and which is forward. `inputs` is what the ticket's pages already hold:

    * `:ticket`, `:workflow` (nil when the pin cannot be read: no ways), `:project`
    * `:decision` — `Decision.approval/3` or `Decision.step/3`, or nil
    * `:transitions`, `:jumps`, `:retry`, `:extend`, `:room`, `:human_state`, `:queue` (the
      merge-queue place), `:questions` (`{blocking, assumed}`), `:step`, `:takeover`,
      `:hand_steps`, `:moved`, `:changeset`, `:diff`, `:past` (the ticket's steps with their runs,
      which the queue holds: a way then says how often what it starts has run), `:archive`
      (`Forge.Archiving.summary/1`: a jump out of a packed done ticket says it unpacks it)

  Missing keys are the same as nothing. Returns `%{key, waits, forward, ways, others, links,
  talk, head, warning}`: `ways` is every way with the forward one first, `others` the jumps
  (folded under *Other states*), `links` the transitions the queue may not take.
  """
  @spec build(map(), place()) :: map()
  def build(inputs, place) do
    i = Map.merge(defaults(), inputs)

    ways =
      cond do
        # A chat step's Accept needs no workflow: the conversation's page reads none.
        match?(%{kind: :step}, i.decision) -> accept_ways(i) ++ released_ways(i, place)
        is_nil(i.workflow) -> []
        match?(%{kind: :approval}, i.decision) -> approval_ways(i) ++ again_ways(i)
        i.takeover != nil -> hand_ways(i)
        true -> resting_ways(i, place)
      end

    {links, ways} = Enum.split_with(ways, &(&1.kind == :link))
    forward = forward(i, ways)
    ways = if forward, do: [forward | Enum.reject(ways, &(&1.value == forward.value))], else: ways
    others = if i.workflow, do: others(i, place), else: []

    %{
      key: key(i),
      ticket_id: ticket_id(i.ticket),
      waits: waits?(i, forward),
      forward: forward,
      ways: ways,
      others: others,
      links: links,
      head: head(i, forward),
      warning: warning(i, ways)
    }
  end

  defp ticket_id(%{id: id}), do: id
  defp ticket_id(_none), do: nil

  defp defaults do
    %{
      ticket: nil,
      workflow: nil,
      project: nil,
      decision: nil,
      transitions: [],
      jumps: [],
      retry: false,
      extend: nil,
      room: nil,
      starts: nil,
      human_state: false,
      queue: nil,
      questions: {[], []},
      step: nil,
      takeover: nil,
      hand_steps: [],
      moved: nil,
      past: nil,
      changeset: nil,
      diff: nil,
      archive: nil
    }
  end

  @doc """
  What the sheet is keyed on: when it changes the sheet folds and forgets its note and pick. An
  approval by the edge and the versions it pins, a chat step by its conversation (each visit is
  one), otherwise the state the ticket rests in and what holds it there.
  """
  @spec key(map()) :: term()
  def key(%{decision: %{kind: :approval, shown: shown}}), do: {:approval, shown}
  def key(%{decision: %{kind: :step, step: step}}), do: {:step, step.chat.id}

  def key(%{ticket: %{} = ticket}),
    do: {:rest, ticket.id, ticket.state, ticket.status, ticket.takeover_id, ticket.held_at}

  def key(_inputs), do: nil

  # -- which ways ----------------------------------------------------------------------------

  defp approval_ways(%{decision: d}) do
    to = d.to

    approve = %{
      value: "approve",
      kind: :approve,
      label: if(d.merges, do: "Approve and merge", else: "Approve, go to #{to}"),
      detail: approve_detail(d),
      to: to,
      note: :optional,
      direct: true,
      attach: true,
      merges: d.merges,
      disabled:
        if(not Decision.approvable?(d),
          do: "It cannot be approved until the job writes the message the merge will carry."
        )
    }

    reject = %{
      value: "reject",
      kind: :reject,
      label: "Send back",
      detail: "Rejected with your note: it stays in #{d.from}, and the next job reads the note",
      to: d.from,
      note: :required,
      direct: false,
      attach: true,
      tone: :danger,
      disabled: nil
    }

    [approve, reject]
  end

  defp approve_detail(%{merges: true, project: project, commit_message: message}) do
    case subject(message) do
      nil -> "Merges into #{project.default_branch}"
      subject -> "Merges into #{project.default_branch} as “#{subject}”"
    end
  end

  defp approve_detail(d), do: "#{d.from} → #{d.to}"

  # The commit message's first line, which names what the merge will say.
  defp subject(%{content: content}) do
    content |> ForgeCore.Document.body() |> String.trim() |> String.split("\n", parts: 2) |> hd()
  end

  defp subject(_none), do: nil

  defp accept_ways(%{decision: %{step: step, questions: questions}}) do
    asked = length(questions)

    for outcome <- step.outcomes do
      %{
        value: "accept:" <> outcome.outcome,
        kind: :accept,
        outcome: outcome.outcome,
        label: "Accept, go to #{outcome.to}",
        detail: StepAccept.outcome_words(outcome),
        to: outcome.to,
        note: :none,
        # Questions still open carry a warning that must be read first.
        direct: asked == 0,
        merges: false,
        disabled: accept_blocked(step, outcome)
      }
    end
  end

  defp accept_blocked(%{in_flight: true}, _outcome), do: "Waiting for the reply to finish."

  defp accept_blocked(_step, %{blocked: blocked} = outcome) when blocked != nil,
    do: StepAccept.outcome_words(outcome)

  defp accept_blocked(%{ready: false}, _outcome), do: "Nothing is ready to accept yet."
  defp accept_blocked(_step, _outcome), do: nil

  defp hand_ways(%{takeover: _taken, hand_steps: steps}) do
    for step <- steps do
      verb =
        case step.kind do
          :here -> "continue"
          :edge -> "move to"
          :jump -> "jump to"
        end

      %{
        value: "hand:" <> step.name,
        kind: :hand_back,
        label: "Hand back, #{verb} #{step.name}",
        detail: hand_detail(step),
        to: step.name,
        note: :optional,
        note_limit: Forge.Tickets.Takeover.note_limit(),
        direct: true,
        merges: false,
        here: step.kind == :here,
        disabled: if(step.missing != [], do: "needs #{Enum.join(step.missing, ", ")}")
      }
    end
  end

  defp hand_detail(%{kind: :here, name: name}),
    do: "Back to the workflow where it rests: #{name} runs again"

  defp hand_detail(%{kind: :edge, name: name}), do: "The transition to #{name}, taken for you"

  defp hand_detail(%{kind: :jump, name: name}),
    do: "A jump to #{name}, which no transition leads to"

  # A step whose conversation no longer holds a machine rests like any other state, and a stuck
  # one is moved by hand beside its Accept (`resting?/1` refuses a live conversation).
  defp released_ways(%{workflow: nil}, _place), do: []
  defp released_ways(i, place), do: resting_ways(i, place)

  # The ways of a ticket that waits on no decision: moves, Extend and Run again, and for a branch
  # that moved during a job the two ways out that are not those. Where they may be offered at all
  # is `resting?/1`'s: nothing waits on an approval, a question, the merge line or a live step.
  defp resting_ways(i, place) do
    if resting?(i),
      do: moves(i, place) ++ extend_ways(i) ++ again_ways(i) ++ moved_ways(i),
      else: []
  end

  defp resting?(i) do
    i.ticket.pending_transition == nil and elem(i.questions, 0) == [] and i.queue == nil and
      not step_live?(i.step)
  end

  defp step_live?(%{current: true, live: true}), do: true
  defp step_live?(_step), do: false

  defp moves?(i), do: resting?(i) and (i.ticket.status == :stuck or i.human_state)

  defp moves(i, place) do
    if moves?(i), do: Enum.map(i.transitions, &move(i, &1, place)), else: []
  end

  defp move(i, to, place) do
    base = %{
      value: "to:" <> to,
      kind: :move,
      label: "Move to #{to}",
      detail:
        ForgeWeb.TicketViews.leads(i.workflow, to) <> ran_suffix(i, to) <> start_suffix(i, to),
      to: to,
      note: :optional,
      direct: true,
      merges: false,
      disabled: nil
    }

    if place == :queue and decision_edge?(i, to), do: %{base | kind: :link}, else: base
  end

  # An edge that approves or merges decides something on the ticket's own page: the queue takes
  # no such way and says where it is taken (`Forge.Engine.decision_edge?/2`).
  defp decision_edge?(i, to) do
    case Enum.filter(Workflow.edges_from(i.workflow, i.ticket.state), &(&1.to == to)) do
      [transition] -> Engine.decision_edge?(i.workflow, transition)
      _none_or_many -> false
    end
  end

  defp extend_ways(i) do
    if i.retry and i.extend do
      [
        %{
          value: "extend",
          kind: :extend,
          label: "Extend #{i.ticket.state}",
          detail: "the same job carries on with its session, on the room you give it",
          to: i.ticket.state,
          note: :fields,
          fields: "extend",
          direct: false,
          attach: true,
          merges: false,
          disabled: nil
        }
      ]
    else
      []
    end
  end

  # Where the page knows the ticket's past (the queue's item does), a way says how often the state
  # it starts has already run: *starts a job in implementing · has run 4 times*.
  defp ran_suffix(%{past: nil}, _to), do: ""

  defp ran_suffix(%{past: past, workflow: workflow}, to) do
    step = Enum.find(past, &(&1.name == to))
    kind = (step && step.kind) || Past.declared_kind(workflow, to)
    " · " <> ran_phrase(kind, (step && step.runs) || 0)
  end

  defp ran_phrase(kind, 0) when kind in [:human, :update], do: "has not been visited yet"

  defp ran_phrase(kind, n) when kind in [:human, :update],
    do: "visited #{Format.counted(n, "time")}"

  defp ran_phrase(_kind, 0), do: "has not run yet"
  defp ran_phrase(_kind, n), do: "has run #{Format.counted(n, "time")}"

  # How a move to `to` would begin, said at the end of its row where the page has read it.
  defp start_suffix(%{starts: %{moves: moves}}, to), do: StartSwitch.short(moves[to])
  defp start_suffix(_inputs, _to), do: ""

  defp again_offer(%{starts: %{again: again}}), do: again
  defp again_offer(_inputs), do: nil

  defp again_detail(%{past: nil, ticket: ticket}),
    do: "a new job in #{ticket.state}, from what it was handed last time"

  defp again_detail(%{past: past, ticket: ticket}) do
    runs = Enum.find_value(past, 0, &(&1.name == ticket.state && &1.runs))
    "starts run #{runs + 1} of #{ticket.state}, with the same budget"
  end

  defp again_ways(i) do
    if i.retry do
      [
        %{
          value: "again",
          kind: :again,
          label: "Run #{i.ticket.state} again",
          detail: again_detail(i) <> StartSwitch.short(again_offer(i)),
          to: i.ticket.state,
          note: if(i.room, do: :fields, else: :optional),
          fields: i.room && "again",
          direct: false,
          attach: true,
          merges: false,
          disabled: nil
        }
      ]
    else
      []
    end
  end

  defp moved_ways(%{moved: nil}), do: []

  defp moved_ways(%{moved: moved}) do
    keep =
      if moved.kept?,
        do: [
          %{
            value: "keep-work",
            kind: :keep_work,
            label: "Keep the job's work",
            detail: "Merges what the job did onto the commits that arrived",
            to: nil,
            note: :none,
            direct: false,
            merges: false,
            disabled: nil,
            job: moved.job_id
          }
        ],
        else: []

    keep ++
      [
        %{
          value: "take-over",
          kind: :take_over,
          label: "Take it over",
          detail: "Work on the branch yourself and hand it back when it is ready",
          to: nil,
          note: :none,
          direct: false,
          merges: false,
          disabled: nil
        }
      ]
  end

  # Other states: every state of the pinned workflow that is not one of the arrows' targets, each a
  # jump (`ui.md` § Steps). Never in the queue, where a jump is a decision about the whole ticket.
  defp others(_i, :queue), do: []

  defp others(i, _place) do
    if i.jumps != [] and others?(i) do
      for jump <- i.jumps do
        %{
          value: "jump:" <> jump.to,
          kind: :jump,
          label: "Jump to #{jump.to}",
          detail: jump_detail(i, jump),
          to: jump.to,
          note: :optional,
          direct: false,
          merges: jump.merges,
          disabled: jump_missing(i.workflow, jump.missing)
        }
      end
    else
      []
    end
  end

  defp others?(i) do
    i.takeover == nil and
      (moves?(i) or (resting?(i) and i.ticket.status == :done))
  end

  defp jump_detail(i, %{merges: true}) do
    "merges, approving the changeset#{version_of(i.changeset)} in your name" <>
      stat(i.diff) <> " · no transition leads here" <> unpacks(i)
  end

  defp jump_detail(i, %{to: to}),
    do: ForgeWeb.TicketViews.leads(i.workflow, to) <> "; no transition leads here" <> unpacks(i)

  # Reopening a done ticket that is packed unpacks it first, by the same person (`Forge.Operator`):
  # the way says so, with the facts the Unpack dialog gives (`ForgeWeb.ArchiveViews`).
  defp unpacks(%{ticket: %{status: :done}, archive: %{state: :packed} = archive}),
    do: ". " <> ForgeWeb.ArchiveViews.unpack_note(archive, DateTime.utc_now())

  defp unpacks(_inputs), do: ""

  defp version_of(%{version: version}), do: " v#{version}"
  defp version_of(_none), do: ""

  # The size of the change a jump would approve, where the page has read the diff (the ticket's).
  defp stat(%{added: added, removed: removed, files: files}) when is_list(files),
    do:
      " · +#{added} −#{removed} in #{length(files)} #{if length(files) == 1, do: "file", else: "files"}"

  defp stat(_none), do: ""

  # What stops a jump from being taken from the page: the page writes no document, so what is
  # missing is said with who can write it (`ui.md` § Steps).
  defp jump_missing(_workflow, []), do: nil

  defp jump_missing(workflow, names) do
    made = [Workflow.changeset_artifact(), Workflow.commit_message_artifact()]
    {produced, written} = Enum.split_with(names, &(&1 in made))

    [
      written != [] &&
        "#{Enum.join(written, ", ")} has no version yet — a ticket chat can write it",
      produced != [] && produced_by(workflow, produced)
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
  end

  defp produced_by(workflow, names) do
    Enum.map_join(names, "; ", fn name ->
      case Workflow.producers(workflow, name) do
        [] -> "#{name} has no version yet"
        states -> "#{name} has no version yet — #{Enum.join(states, ", ")} writes it"
      end
    end)
  end

  # -- which is forward ----------------------------------------------------------------------

  defp forward(%{decision: %{kind: :approval}}, ways), do: Enum.find(ways, &(&1.kind == :approve))

  # No outcome is preselected: only a step with one way out has a forward way.
  defp forward(%{decision: %{kind: :step}}, ways) do
    case Enum.filter(ways, &(&1.kind == :accept)) do
      [only] -> only
      _none_or_several -> nil
    end
  end

  defp forward(%{takeover: taken}, ways) when taken != nil,
    do: Enum.find(ways, &Map.get(&1, :here))

  defp forward(i, ways), do: resting_forward(i, ways)

  defp resting_forward(i, ways) do
    cond do
      stuck?(i) and i.extend != nil -> Enum.find(ways, &(&1.kind == :extend))
      human?(i) and match?([_], i.transitions) -> Enum.find(ways, &(&1.kind == :move))
      true -> nil
    end
  end

  defp stuck?(i), do: match?(%{ticket: %{status: :stuck}}, i)
  defp human?(i), do: i.ticket != nil and i.human_state not in [nil, false]

  # Whether a person is waited on: the bar is amber while so, and one neutral outline button when
  # ways exist but nothing waits (a done ticket that can be reopened, a job state resting).
  defp waits?(i, forward) do
    forward != nil or match?(%{decision: %{kind: kind}} when kind in [:approval, :step], i) or
      i.takeover != nil or stuck?(i) or human?(i)
  end

  defp head(%{decision: %{kind: :approval} = d}, _forward) do
    "Moves ##{d.ticket.number} from #{d.from} to #{d.to}." <>
      if(d.merges, do: " Entering #{d.to} merges it into #{d.project.default_branch}.", else: "")
  end

  defp head(%{decision: %{kind: :step, step: step}}, _forward),
    do: "Step #{step.state}: pick where the ticket goes next."

  defp head(%{takeover: taken} = i, _forward) when taken != nil,
    do:
      "##{i.ticket.number} is taken over. Hand it back to the workflow, and say where it continues."

  defp head(%{ticket: %{} = ticket}, _forward),
    do: "##{ticket.number} rests in #{ticket.state}. Pick where it goes next."

  defp head(_inputs, _forward), do: nil

  # What must be read before a way is taken: a step accepted with questions open.
  defp warning(%{decision: %{kind: :step, questions: [_ | _] = questions}}, _ways) do
    %{title: Decision.unanswered(length(questions)), questions: Enum.map(questions, & &1.text)}
  end

  defp warning(_inputs, _ways), do: nil

  @doc "The way of `model` the sheet shows picked: the pick when it is one of them, else the forward one."
  @spec picked(map(), String.t() | nil) :: map() | nil
  def picked(model, pick) do
    all = model.ways ++ model.others
    Enum.find(all, &(&1.value == pick)) || model.forward
  end

  # -- a press ---------------------------------------------------------------------------------

  @doc """
  The event a pressed way is: `{:decision, event, params}` for `ForgeWeb.Operator.Decision` or
  `{:action, event, params}` for `ForgeWeb.Operator.Actions`, with the parameters that event takes.
  nil for a way that is nothing. A press says what kind of move it was drawn as (`jump`), so one
  drawn before the ticket moved is refused and not taken as the other kind.
  """
  @spec action(String.t() | nil, map(), map()) ::
          {:decision | :action, String.t(), map()} | nil
  def action("approve", params, _ticket),
    do: {:decision, "decision:decide", Map.put(params, "decision", "approved")}

  def action("reject", params, _ticket),
    do: {:decision, "decision:decide", Map.put(params, "decision", "rejected")}

  def action("accept:" <> outcome, params, _ticket),
    do: {:decision, "decision:accept", Map.put(params, "outcome", outcome)}

  def action("to:" <> to, params, ticket),
    do:
      {:action, "transition",
       %{
         "ticket" => ticket.id,
         "to" => to,
         "jump" => "false",
         "note" => params["note"],
         "start" => chosen(params)
       }}

  def action("jump:" <> to, params, ticket),
    do:
      {:action, "transition",
       %{
         "ticket" => ticket.id,
         "to" => to,
         "jump" => "true",
         "note" => params["note"],
         "start" => chosen(params)
       }}

  def action("again", params, ticket),
    do:
      {:action, "retry",
       params
       |> Map.take(~w(note raise draft))
       |> put_chosen(params)
       |> Map.put("ticket", ticket.id)}

  def action("extend", params, ticket),
    do:
      {:action, "extend",
       params
       |> Map.take(~w(tokens turns timeout note raise job draft))
       |> put_chosen(params)
       |> Map.put("ticket", ticket.id)}

  def action("hand:" <> to, params, ticket),
    do:
      {:action, "hand-back",
       %{"ticket" => ticket.id, "to" => to, "note" => params["note"], "start" => chosen(params)}}

  def action("keep-work", params, ticket),
    do: {:action, "keep-work", %{"ticket" => ticket.id, "job" => params["job"]}}

  def action("take-over", _params, ticket), do: {:action, "take-over", %{"ticket" => ticket.id}}
  def action(_nothing, _params, _ticket), do: nil

  # How the attempt begins, as the person chose it: the word the switch was left on is no choice at
  # all (`start_opened` is what it was drawn on), so the workflow's own rule decides, under the
  # lock, with the ticket as it is then (`Forge.Jobs.Start.person_request/3`).
  defp chosen(%{"start" => start, "start_opened" => start}), do: nil
  defp chosen(params), do: params["start"]

  defp put_chosen(taken, params) do
    case chosen(params) do
      nil -> taken
      start -> Map.put(taken, "start", start)
    end
  end

  # -- the page's state ----------------------------------------------------------------------

  @doc """
  `way:open`, `way:close` and `way:change` — the sheet's own state, which commits nothing and so
  asks nothing of anyone (`way:take` is the page's, through `action/3`). Returns the socket.

  `way:open` carries the way to open on, when the bar's button opens the sheet picked
  (`direct: false`). `way:change` is the sheet's form on every change and on a rejoin, and holds
  what is typed under the way picked in the page's drafts, so a reconnect gives it back
  (`docs/design/ui.md` § A reconnect is not a reload).
  """
  @spec state(String.t(), map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def state("way:open", params, socket) do
    Component.assign(socket,
      decision_open: true,
      decision_error: nil,
      decision_pick: blank_to_nil(params["way"]) || socket.assigns.decision_pick
    )
  end

  def state("way:close", _params, socket),
    do: Component.assign(socket, decision_open: false, decision_error: nil)

  def state("way:change", params, socket) do
    socket =
      Component.assign(socket,
        decision_open: true,
        decision_note: text(params["note"], socket.assigns.decision_note),
        decision_pick: blank_to_nil(params["way"]),
        decision_other: params["other"] == "open"
      )

    hold_typed(socket, params)
  end

  # What is typed under Extend and Run again, held so that a rejoin gives it back and the raise
  # box is drawn from it. The raise is the shortfall until the person types in it: picking another
  # way or changing the tokens drops what an earlier shortfall filled in.
  defp hold_typed(socket, params) do
    params = if pick_moved?(params), do: Map.delete(params, "raise"), else: params

    case Drafts.handle("draft:change", Map.put(params, "draft", "ways-forward"), socket) do
      {:state, socket} -> socket
      :unknown -> socket
    end
  end

  # The tokens changed, or a way other than the one the sheet was drawn on was picked (`was` rides
  # in the form: a browser also names the field in `_target`, a replay does not).
  defp pick_moved?(%{"_target" => target}) when target in [["tokens"], ["way"]], do: true
  defp pick_moved?(%{"was" => was, "way" => way}) when was != "", do: was != way
  defp pick_moved?(_params), do: false

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp text(value, _kept) when is_binary(value), do: value
  defp text(_none, kept), do: kept

  # The events a press of the bar or the sheet sends whose refusal is drawn above the bar.
  @refused_events ~w(retry extend transition hand-back keep-work take-over)

  @doc "Whether the page's `refusal` is one the bar draws (`bar/1`'s default `refused_at`)."
  @spec refused_here?(map() | nil) :: boolean()
  def refused_here?(refusal), do: Actions.refused_at?(refusal, @refused_events)

  # -- drawing: the bar ----------------------------------------------------------------------

  attr :way, :map, required: true, doc: "`build/2`"
  attr :open, :boolean, default: false
  attr :error, :string, default: nil, doc: "a refusal of `decision:*`, drawn above the bar"
  attr :refusal, :map, default: nil, doc: "the page's `:refusal`, for the operations that set it"
  attr :talk, :string, default: nil, doc: "where Talk goes, or nil for none"

  attr :refused_at, :list,
    default: @refused_events,
    doc: "the events whose refusal is drawn above the bar"

  slot :later, doc: "the queue's Later, first in the row"

  @doc """
  The bar at the foot of the page: Later where the page has it, Talk, **Other ways ▴** and the
  forward way as the wide amber button. With no single forward way, *Pick a way forward ▴*; with
  nothing waiting but ways to take, one neutral button. Drawn only when there is something to
  press: a ticket with no way and nothing waiting has no bar.
  """
  def bar(assigns) do
    assigns =
      assign(assigns,
        forward: assigns.way.forward,
        any: assigns.way.ways != [] or assigns.way.others != [] or assigns.way.links != []
      )

    ~H"""
    <div
      :if={
        @any or @later != [] or @talk != nil or @error != nil or
          Actions.refused_at?(@refusal, @refused_at)
      }
      id="way-bar"
      class="way-bar"
      data-waits={@way.waits}
    >
      <.error_note :if={@error && !@open} id="way-refusal" class="way-refusal">{@error}</.error_note>
      <Actions.refused
        :if={!@open}
        id="way-action-refusal"
        refusal={@refusal}
        at={@refused_at}
      />
      <div class="way-bar-row">
        {render_slot(@later)}
        <.button
          :if={@talk}
          id="way-talk"
          navigate={@talk}
          variant="outline"
          size="lg"
          class="way-talk"
        >
          Talk
        </.button>
        <.button
          :if={@any and @forward}
          id="way-other"
          type="button"
          variant="outline"
          size="lg"
          class="way-other"
          phx-click="way:open"
          aria-expanded={to_string(@open)}
        >
          Other ways ▴
        </.button>
        <.button
          :if={@any and is_nil(@forward)}
          id="way-other"
          type="button"
          variant={if @way.waits, do: "decision", else: "outline"}
          size="lg"
          fill
          class="way-pick"
          phx-click="way:open"
          aria-expanded={to_string(@open)}
        >
          {if @way.waits, do: "Pick a way forward", else: other_label(@way)} ▴
        </.button>
        <form
          :if={@forward}
          id="way-forward-form"
          phx-submit={if @forward.direct, do: "way:take", else: "way:open"}
          class="way-forward-form"
        >
          <input type="hidden" name="way" value={@forward.value} />
          <.hidden_shown way={@way} />
          <input :if={@forward[:job]} type="hidden" name="job" value={@forward.job} />
          <.button
            id="way-forward"
            type="submit"
            variant="decision"
            size="lg"
            fill
            disabled={@forward.disabled != nil}
            phx-disable-with={if @forward.direct, do: "Working…"}
          >
            {@forward.label}
          </.button>
        </form>
      </div>
    </div>
    """
  end

  defp other_label(%{ways: [], others: [_ | _]}), do: "Other states"
  defp other_label(_way), do: "Ways forward"

  attr :way, :map, required: true

  # What a press says it was drawn on: the approval's `shown`, and the version of each document of
  # a step as it was drawn (`seen[...]`), so a newer one is refused and never approved unseen.
  defp hidden_shown(assigns) do
    ~H"""
    <%!-- The ticket the press was drawn on: a page that holds more than one (the queue, where a tap
          on another item can arrive first) refuses a press that is not for the one it shows. --%>
    <input :if={@way[:ticket_id]} type="hidden" name="ticket" value={@way.ticket_id} />
    <input :if={@way[:shown]} type="hidden" name="shown" value={@way.shown} />
    <input
      :for={{name, version} <- @way[:seen] || []}
      type="hidden"
      name={"seen[#{name}]"}
      value={version}
    />
    """
  end

  # -- drawing: the sheet --------------------------------------------------------------------

  attr :way, :map, required: true, doc: "`build/2`, with `:shown` and `:seen` where there are any"

  attr :inputs, :map,
    required: true,
    doc: "what `build/2` read: the sheet draws the panel from it"

  attr :open, :boolean, default: false
  attr :note, :string, default: ""
  attr :pick, :string, default: nil
  attr :other, :boolean, default: false
  attr :error, :string, default: nil
  attr :refusal, :map, default: nil
  attr :drafts, :map, default: %{}
  attr :project, :string, default: nil, doc: "the project's name, for attaching files"
  attr :answer, :string, default: nil, doc: "where *Answer first* goes, nil to fold the sheet"

  attr :refused_at, :list, default: @refused_events

  @doc """
  The sheet the bar opens, drawn while `open` (the page's `decision_open`) from the bottom of the
  frame, over a scrim: a head sentence, a choice row for each way — the forward one first and
  preselected — what the picked way needs under them, the other states folded, the note, any
  refusal, and one button named for the pick, pinned at the foot. Escape or a tap on the scrim folds
  it. It is **one form**, so what a rejoin replays — the way, the note, the fold, the fields under
  Extend — opens it and picks the way together.
  """
  def sheet(assigns) do
    way = assigns.way
    picked = picked(way, assigns.pick)

    assigns =
      assign(assigns,
        picked: picked,
        rows: way.ways,
        blank: String.trim(assigns.note) == ""
      )

    ~H"""
    <div
      :if={@open}
      id="way-sheet-wrap"
      class="way-wrap"
      phx-window-keydown="way:close"
      phx-key="Escape"
    >
      <button type="button" class="way-scrim" phx-click="way:close" aria-label="Close" tabindex="-1" />
      <section id="way-sheet" class="way-sheet" aria-label="Ways forward">
        <form id="way-sheet-form" phx-change="way:change" phx-submit="way:take" class="way-form">
          <button type="button" class="frame-handle" phx-click="way:close" aria-label="Fold">
            <span aria-hidden="true" />
          </button>
          <div class="way-body">
            <p :if={@way.head} id="way-head" class="way-head">{@way.head}</p>

            <.warning_notice :if={@way.warning} warning={@way.warning} answer={@answer} />

            <div id="way-rows" class="way-rows">
              <.choice_row
                :for={w <- @rows}
                id={"way-pick-#{id(w)}"}
                name="way"
                value={w.value}
                label={w.label}
                detail={w.disabled || w.detail}
                selected={@picked && @picked.value == w.value}
                disabled={w.disabled != nil}
              />
            </div>

            <.picked_panel
              :if={@picked}
              way={@way}
              inputs={@inputs}
              picked={@picked}
              note={@note}
              drafts={@drafts}
              project={@project}
            />

            <div :if={@way.others != []} id="way-others" class="way-others">
              <label for="way-other-toggle" class="way-others-toggle">
                <input
                  id="way-other-toggle"
                  type="checkbox"
                  name="other"
                  value="open"
                  checked={@other}
                  class="sr-only"
                />
                <span aria-hidden="true">{if @other, do: "▾", else: "▸"}</span>
                Other states ({length(@way.others)})
              </label>
              <.choice_row
                :for={w <- if(@other, do: @way.others, else: [])}
                id={"way-pick-#{id(w)}"}
                name="way"
                value={w.value}
                label={w.label}
                detail={w.disabled || w.detail}
                selected={@picked && @picked.value == w.value}
                disabled={w.disabled != nil}
              />
            </div>

            <ul :if={@way.links != []} id="way-links" class="way-links">
              <li :for={link <- @way.links}>
                <.link navigate={@inputs.ticket_path} class="way-link">
                  {link.label} — decided on the ticket ›
                </.link>
              </li>
            </ul>

            <.error_note :if={@error} id="way-error">{@error}</.error_note>
            <Actions.refused id="way-sheet-refusal" refusal={@refusal} at={@refused_at} />
          </div>

          <.hidden_shown way={@way} />
          <input :if={@picked} type="hidden" name="was" value={@picked.value} />
          <input :if={@picked && @picked[:job]} type="hidden" name="job" value={@picked.job} />

          <div class="way-foot">
            <.button
              id="way-take"
              type="submit"
              variant={variant(@picked)}
              size="xl"
              fill
              disabled={disabled?(@picked, @blank)}
              phx-disable-with="Working…"
            >
              {if @picked, do: @picked.label, else: "Pick a way"}
            </.button>
          </div>
        </form>
      </section>
    </div>
    """
  end

  # A row's id: a value has colons and slashes in it that an id may not.
  defp id(%{value: value}), do: String.replace(value, ~r/[^a-zA-Z0-9_-]/, "-")

  defp variant(nil), do: "primary"
  defp variant(%{tone: :danger}), do: "danger"

  defp variant(%{kind: kind}) when kind in [:approve, :accept, :hand_back, :extend],
    do: "decision"

  defp variant(_way), do: "primary"

  # Until a way is picked the button says so and does nothing; a rejection needs its note
  # (`Forge.Engine.decide/4`).
  defp disabled?(nil, _blank), do: true
  defp disabled?(%{disabled: reason}, _blank) when reason != nil, do: true
  defp disabled?(%{note: :required}, blank), do: blank
  defp disabled?(_way, _blank), do: false

  attr :warning, :map, required: true
  attr :answer, :string, default: nil

  defp warning_notice(assigns) do
    ~H"""
    <.notice id="way-warning" tone="warning" title={@warning.title}>
      <span :for={text <- @warning.questions} class="block">“{text}”</span>
      <span class="mt-1 block">
        The next state starts from the documents as written. Answer first if they should change.
      </span>
      <.button :if={@answer} navigate={@answer} variant="secondary" size="md" class="mt-2">
        Answer first
      </.button>
      <.button
        :if={!@answer}
        type="button"
        variant="secondary"
        size="md"
        class="mt-2"
        phx-click="way:close"
      >
        Answer first
      </.button>
    </.notice>
    """
  end

  attr :way, :map, required: true
  attr :inputs, :map, required: true
  attr :picked, :map, required: true
  attr :note, :string, required: true
  attr :drafts, :map, required: true
  attr :project, :string, default: nil

  # What the way picked needs, under the rows: an approval's pins and what it merges, a step's
  # documents, Extend's fields, a jump's commit and what it lacks, a note.
  defp picked_panel(assigns) do
    ~H"""
    <div id="way-panel" class="way-panel" data-way={@picked.value}>
      <.approval_panel
        :if={@picked.kind in [:approve, :reject] and @inputs.decision}
        d={@inputs.decision}
      />
      <.step_panel :if={@picked.kind == :accept} d={@inputs.decision} outcome={@picked.outcome} />

      <MoreRoom.fields
        :if={@picked[:fields]}
        way={@picked.fields}
        offer={@inputs.extend}
        room={@inputs.room}
        drafts={@drafts}
        draft="ways-forward"
        prefix="way"
        project={@project}
      >
        <:start>
          <StartSwitch.switch
            offer={start_offer(@inputs, @picked)}
            way={@picked.value}
            drafts={@drafts}
          />
        </:start>
      </MoreRoom.fields>

      <StartSwitch.switch
        :if={@picked[:fields] == nil and @picked.kind in [:move, :jump, :hand_back, :again]}
        offer={start_offer(@inputs, @picked)}
        way={@picked.value}
        drafts={@drafts}
      />

      <Decision.commit_block
        :if={@picked.kind == :jump and @picked.merges}
        id="jump-commit"
        commit={Decision.commit_of(@inputs.ticket)}
      />

      <p :if={@picked.kind == :hand_back} id="way-hand-note-limit" class="way-limit">
        At most {@picked.note_limit} characters.
      </p>

      <ForgeWeb.UI.Attach.field
        :if={
          @picked.note in [:optional, :required] and @picked[:attach] == true and is_binary(@project)
        }
        id="way-attach"
        project={@project}
      >
        <.note_input picked={@picked} note={@note} clip />
      </ForgeWeb.UI.Attach.field>
      <.note_input
        :if={
          @picked.note in [:optional, :required] and
            not (@picked[:attach] == true and is_binary(@project))
        }
        picked={@picked}
        note={@note}
      />
    </div>
    """
  end

  @doc """
  The offer the switch under a way is drawn from (`Forge.Jobs.Start.offer/5`), or nil where the way
  starts no attempt of an agent: Extend's own, Run again's, a move's or a jump's by the state it
  goes to, and a hand-back's by the step it names — where that is the state it rests in, a hand-back
  that continues it is a run again.
  """
  @spec start_offer(map(), map()) :: map() | nil
  def start_offer(inputs, %{kind: :extend}), do: inputs.extend && inputs.extend[:start]
  def start_offer(%{starts: nil}, _way), do: nil
  def start_offer(%{starts: starts}, %{kind: :again}), do: starts.again

  def start_offer(%{starts: starts}, %{kind: :hand_back, here: true}), do: starts.again

  def start_offer(%{starts: starts}, %{kind: kind, to: to})
      when kind in [:move, :jump, :hand_back],
      do: starts.moves[to]

  def start_offer(_inputs, _way), do: nil

  attr :picked, :map, required: true
  attr :note, :string, required: true
  attr :clip, :boolean, default: false

  defp note_input(assigns) do
    ~H"""
    <.input
      id="way-note"
      name="note"
      value={@note}
      multiline
      label="Note"
      hint={note_hint(@picked)}
      maxlength={if @picked[:note_limit], do: @picked.note_limit}
    >
      <:lead :if={@clip}><ForgeWeb.UI.Attach.clip /></:lead>
    </.input>
    """
  end

  defp note_hint(%{note: :required}), do: "Needed to send back. The next job reads it."
  defp note_hint(%{kind: :hand_back}), do: "Optional. It goes with the hand-back."
  defp note_hint(%{kind: :approve}), do: "Optional. Kept with the decision."
  defp note_hint(_way), do: "Optional."

  attr :d, :map, required: true

  # What an approval pins, in place: each version read where it is, the pages, what a merge is built
  # from, the commit it will make and, for a rebase that did not merge by itself, why.
  defp approval_panel(assigns) do
    ~H"""
    <div class="flex flex-col gap-3">
      <p :if={@d.rebase_reason} id={"rebase-reason-#{@d.ticket.id}"} class="text-sm/[1.55]">
        {Decision.rebase_reason_sentence(@d.rebase_reason)}
      </p>

      <ul :if={Enum.any?(@d.pins, & &1.href)} id="way-pins" class="flex flex-col">
        <li :for={pin <- @d.pins} :if={pin.href}>
          <ForgeWeb.Peek.peek
            id={ForgeWeb.Peek.id("way-#{@d.ticket.id}-pin", pin.name)}
            where={@d.where}
            name={pin.name}
            version={pin.version}
            kind={pin.kind}
            class="flex min-h-[46px] items-center gap-2 font-mono text-[12.5px] text-link"
          >
            Read {pin.name} v{pin.version}
          </ForgeWeb.Peek.peek>
        </li>
      </ul>

      <ul :if={Map.get(@d, :pages, []) != []} id="way-pages" class="flex flex-col">
        <li :for={page <- @d.pages}>
          <.link
            href={page.href}
            class="flex min-h-[46px] items-center gap-2 font-mono text-[12.5px] text-link"
          >
            Open {page.name} v{page.version} ›
          </.link>
        </li>
      </ul>

      <.fact_list :if={@d.merges} id="way-built-from">
        <:fact :if={@d.built_from != []} label="built from">
          <ForgeWeb.Peek.peek
            :for={doc <- @d.built_from}
            id={ForgeWeb.Peek.id("way-#{@d.ticket.id}-from", doc.name)}
            where={@d.where}
            name={doc.name}
            version={doc.version}
            kind={doc.kind}
            class="decision-built-from-doc"
          >
            {doc.name} v{doc.version}
          </ForgeWeb.Peek.peek>
        </:fact>
        <:fact label="answered">{Decision.answered_words(@d.answered)}</:fact>
        <:fact :if={@d.spent} label="spent">{@d.spent}</:fact>
      </.fact_list>

      <Decision.commit_block
        :if={@d.commit}
        commit={@d.commit}
        id={ForgeWeb.Operator.Components.commit_message_id(@d.ticket)}
      />
    </div>
    """
  end

  attr :d, :map, required: true
  attr :outcome, :string, required: true

  defp step_panel(assigns) do
    ~H"""
    <StepAccept.documents step={@d.step} />
    <p id="way-step-summary" class="text-sm text-ink-2">
      {StepAccept.summary(@d.step, @outcome)}
    </p>
    """
  end

  @doc """
  The inputs a page holds, with the press-carrying fields the bar and sheet draw: `shown` for an
  approval and `seen` for a step. `place` is where the bar is drawn.
  """
  @spec model(map(), place()) :: map()
  def model(inputs, place) do
    way = build(inputs, place)

    way =
      case inputs[:decision] do
        %{kind: :approval, shown: shown} -> Map.put(way, :shown, shown)
        %{kind: :step, step: step} -> Map.put(way, :seen, seen(step))
        _none -> way
      end

    way
  end

  # The version of each document of the step as it was drawn: what Accept is told it was shown,
  # a document drawn as not written sends "" and is refused if one has appeared since.
  defp seen(%{documents: documents}), do: for(doc <- documents, do: {doc.name, doc.version})
end
