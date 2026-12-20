defmodule Forge.Jobs.Start do
  @moduledoc """
  How a new attempt of an agent state begins, decided in one place
  (`docs/design/workflow-grammar-v1.md` § How a return starts, ticket 119).

  An attempt either starts **fresh**, **resumes** the previous attempt's session, or **compacts**
  it first and then carries on. Which one is a *request* — what the workflow declares (`resolve/3`),
  or what a person chose in an act — put to `decide/2` with the previous attempt's *facts*
  (`facts/4`). The engine, every person's act and the forms that offer the choice all go through
  these, so a surface never offers what the act would refuse (`CLAUDE.md` § Rules: a guard uses the
  model of the operation it guards).

  **`decide/2` is pure.** It is the rule of the note, criterion by criterion:

  - nothing before it (attempt 1): fresh, *first*;
  - a request for *fresh*: fresh, by whoever asked;
  - a previous attempt that kept no session: fresh, by the engine, *nothing to carry*;
  - instructions that changed since the session began: fresh, by the engine, *instructions changed*
    — unless a person chose to carry on anyway, who may;
  - `auto`: carries only after a `converged` or `budget_exhausted` ending, then resumes below
    `auto_threshold/0` of context and compacts at or above it or with no size recorded; else fresh,
    *ended*;
  - `resume` and `compact`: carry on after any ending;
  - `{:resume_below, n, otherwise}`: carries after any ending, resumes below `n`, and takes
    `otherwise` at or above it or with no size.

  **150,000 is `auto`'s own and is defined only here.** Below it a session is cheap to re-read from
  the prompt cache and compacting would lose more than it saves; above it the re-read costs more
  than the summary.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Actor
  alias Forge.Jobs
  alias Forge.Jobs.{Job, Run}
  alias Forge.Repo
  alias Forge.Tickets.Ticket
  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.Start, as: Grammar

  @auto_threshold 150_000

  @doc "The context size, in tokens, at which *auto* compacts instead of resuming."
  @spec auto_threshold() :: pos_integer()
  def auto_threshold, do: @auto_threshold

  @typedoc "What a request asks for: the grammar's value."
  @type choice :: Grammar.t()

  @typedoc "Where a request came from: the workflow's words, `:person`, or `:auto` (nothing named one)."
  @type source :: :transition | :state | :defaults | :auto | :person

  @typedoc "Who chose, as the columns that name them: nil for the engine and the workflow."
  @type author ::
          %{user_id: String.t() | nil, token_id: String.t() | nil, via_token_id: String.t() | nil}
          | nil

  @type request :: %{choice: choice(), source: source(), author: author()}

  @typedoc "What a decision comes to: the way, who chose it, and why."
  @type decision :: %{
          way: :fresh | :resume | :compact,
          by: :first | :transition | :state | :defaults | :auto | :person | :engine,
          reason:
            nil
            | :below
            | :at_or_above
            | :no_size
            | :ended
            | :nothing_to_carry
            | :instructions_changed,
          size: non_neg_integer() | nil,
          limit: pos_integer() | nil,
          from: String.t() | nil,
          previous: pos_integer() | nil,
          previous_ended: atom() | nil,
          changed: boolean(),
          author: author()
        }

  @type previous :: %{
          id: String.t(),
          attempt: pos_integer(),
          ended: atom() | nil,
          session?: boolean(),
          same?: boolean(),
          size: non_neg_integer() | nil
        }

  @type facts :: %{attempt: pos_integer(), previous: previous() | nil}

  # -- requests -------------------------------------------------------------------------------

  @doc "A request. `who` is the actor that chose, kept as the columns that name them."
  @spec request(choice(), source(), Actor.t() | String.t() | nil) :: request()
  def request(choice, source, who \\ :system),
    do: %{choice: choice, source: source, author: author(who)}

  defp author(who) do
    case Actor.of(who) do
      :system -> nil
      actor -> Actor.columns(actor)
    end
  end

  @doc """
  What the workflow declares for `state_name` entered by `transition` (nil for a jump, a first
  entry or any entry no transition names): the transition's `start`, then the state's `on_return`,
  then `defaults`', then `auto` (`ForgeCore.Workflow.start_for/3`).
  """
  @spec resolve(Workflow.t(), String.t(), term()) :: request()
  def resolve(%Workflow{} = workflow, state_name, transition) do
    {choice, source} = Workflow.start_for(workflow, state_name, transition)
    request(choice, source)
  end

  @doc """
  The request a person's act makes. `given` is what they chose (a word the form posts, an atom, or
  nil for nothing); `resolved` is what the act opens on when they chose nothing — the workflow's
  own for a move, *fresh* for Run again, *carry on* for Extend.

  Nothing, or a choice equal to what the act opens on, is that request unchanged: the workflow's
  source stays on it, so a person who left the default alone is not recorded as having chosen. A
  different one is the person's (`:person`), except *Auto*, which names the rule and not a person
  (`:auto`). **A named *Carry on* or *Compact* is always the person's**, even when the workflow
  says the same word: the engine will not carry across changed instructions, a person may.
  """
  @spec person_request(choice() | String.t() | nil, request(), Actor.t()) :: request()
  def person_request(nil, %{} = resolved, who), do: %{resolved | author: author(who)}
  def person_request("", %{} = resolved, who), do: person_request(nil, resolved, who)

  def person_request(given, %{} = resolved, who) when is_binary(given),
    do: person_request(String.to_existing_atom(given), resolved, who)

  # A carrying word that is named is a person's even when the workflow says the same: it is what lets
  # them carry across changed instructions, which `decide/2` refuses the engine's own request.
  def person_request(given, %{} = _resolved, who) when given in [:resume, :compact],
    do: request(given, :person, who)

  def person_request(given, %{choice: given} = resolved, who),
    do: %{resolved | author: author(who)}

  def person_request(:auto, %{} = _resolved, who), do: request(:auto, :auto, who)
  def person_request(given, %{} = _resolved, who), do: request(given, :person, who)

  @doc """
  What a person may pick in an act: `:move` (a transition, a jump, a hand-back) and `:again` (Run
  again) offer all four, `:extend` leaves Fresh out — the job has a session and Extend continues
  it.
  """
  @spec words(:move | :again | :extend) :: [String.t()]
  def words(:extend), do: ~w(auto resume compact)
  def words(_act), do: Grammar.words()

  @doc """
  Reads what a person (or a client) typed: nil for nothing, else the word as an atom, or the
  refusal naming the words that are allowed — `{:error, {:start, {:invalid, raw}, allowed}}`.
  """
  @spec parse(term(), :move | :again | :extend) ::
          {:ok, nil | :auto | :resume | :compact | :fresh}
          | {:error, {:start, {:invalid, term()}, [String.t()]}}
  def parse(nil, _act), do: {:ok, nil}
  def parse("", _act), do: {:ok, nil}

  def parse(raw, act) when is_binary(raw) or is_atom(raw) do
    allowed = words(act)
    word = to_string(raw)

    if word in allowed,
      do: {:ok, String.to_existing_atom(word)},
      else: {:error, {:start, {:invalid, raw}, allowed}}
  end

  def parse(raw, act), do: {:error, {:start, {:invalid, raw}, words(act)}}

  @doc """
  Whether a person's choice can be acted on: the refusal when it asks to carry a session on (`resume`
  or `compact`) and the agent attempt before the next one of `state_name` kept none —
  `{:error, {:start, :nothing_to_carry, allowed}}`, the allowed words being what the act would take.
  *Auto* and *Fresh* are always acted on: with nothing to carry, *Auto* starts fresh. Asked inside
  the act's transaction, on the rows it has locked, and by the offer a form is drawn from, through
  `allowed/3`, so the two cannot disagree.
  """
  @spec check(module(), String.t(), String.t(), term(), :move | :again | :extend) ::
          :ok | {:error, {:start, :nothing_to_carry, [String.t()]}}
  def check(repo, ticket_id, state_name, choice, act) do
    if choice in [:resume, :compact] and not carryable?(repo, ticket_id, state_name),
      do: {:error, {:start, :nothing_to_carry, allowed(repo, ticket_id, state_name, act)}},
      else: :ok
  end

  defp allowed_words(act, true), do: words(act)
  defp allowed_words(act, false), do: Enum.reject(words(act), &(&1 in ~w(resume compact)))

  @doc "The words a person may pick for the next attempt of `state_name`: `words/1` without a carry when none is possible."
  @spec allowed(module(), String.t(), String.t(), :move | :again | :extend) :: [String.t()]
  def allowed(repo, ticket_id, state_name, act) do
    allowed_words(act, carryable?(repo, ticket_id, state_name))
  end

  @doc "Whether the agent attempt before the next one of `state_name` kept a session to carry on."
  @spec carryable?(module(), String.t(), String.t()) :: boolean()
  def carryable?(repo, ticket_id, state_name) do
    attempt = Jobs.next_attempt(repo, ticket_id, state_name)

    case repo.one(from(j in Jobs.previous_attempt(ticket_id, state_name, attempt), limit: 1)) do
      %Job{} = job -> kept_session?(job)
      nil -> false
    end
  end

  @doc """
  A refusal of a person's choice in the words they act on: what was wrong and which words the act
  takes. For the page under the form and the API's `detail`.
  """
  @spec explain(atom() | {:invalid, term()}, [String.t()]) :: String.t()
  def explain({:invalid, _raw}, allowed),
    do: "start must be one of #{Enum.join(allowed, ", ")}"

  def explain(:nothing_to_carry, allowed),
    do:
      "there is no session to carry on: the previous attempt kept none; start must be " <>
        Enum.join(allowed, " or ")

  def explain(:not_an_agent_state, _allowed),
    do: "the state runs no agent, so there is no session to start and nothing to choose"

  def explain(:held, _allowed),
    do:
      "the ticket stays on hold, so nothing starts yet; choose how it starts when it is released"

  # -- a request in a held entry ----------------------------------------------------------------

  @doc "A request as a held entry keeps it: plain JSON."
  @spec to_json(request()) :: map()
  def to_json(%{choice: choice, source: source, author: author}) do
    %{
      "choice" => choice_json(choice),
      "source" => Atom.to_string(source),
      "author" => author && Map.new(author, fn {key, id} -> {Atom.to_string(key), id} end)
    }
  end

  defp choice_json({:resume_below, tokens, otherwise}),
    do: %{"resume_below" => tokens, "otherwise" => Atom.to_string(otherwise)}

  defp choice_json(word), do: Atom.to_string(word)

  @doc "A request from what `to_json/1` wrote, or nil for an entry that kept none."
  @spec from_json(map() | nil) :: request() | nil
  def from_json(%{"choice" => choice, "source" => source} = json) do
    %{
      choice: choice_from_json(choice),
      source: String.to_existing_atom(source),
      author:
        case json["author"] do
          %{} = author -> Map.new(author, fn {key, id} -> {String.to_existing_atom(key), id} end)
          nil -> nil
        end
    }
  end

  def from_json(_none), do: nil

  defp choice_from_json(%{"resume_below" => tokens, "otherwise" => otherwise}),
    do: {:resume_below, tokens, String.to_existing_atom(otherwise)}

  defp choice_from_json(word), do: String.to_existing_atom(word)

  # -- the rule -------------------------------------------------------------------------------

  @doc "Whether `state_name` runs an agent: a prompt that is not a chat, the only kind with a session to start."
  @spec agent_state?(Workflow.t(), String.t()) :: boolean()
  def agent_state?(%Workflow{} = workflow, state_name) do
    case Workflow.state(workflow, state_name) do
      %{chat: chat, prompt: prompt} when is_binary(prompt) and chat != true -> true
      _human_command_chat_or_missing -> false
    end
  end

  @doc """
  The request a job that was made and never taken is made again with, when its ticket is held and
  re-pinned: the way it began, as the choice that gives it, by whoever chose. An override of the
  engine's (*nothing to carry*, *instructions changed*) is asked again as *auto*, which says what
  the engine does with what it finds then.
  """
  @spec request_of(Job.t()) :: request()
  def request_of(%Job{start: way, start_by: by} = job) do
    source = if by in [:transition, :state, :defaults, :auto, :person], do: by, else: :auto

    choice =
      case {way, by} do
        {_way, :engine} -> :auto
        {nil, _by} -> :auto
        {way, _by} -> way
      end

    %{
      choice: choice,
      source: source,
      author:
        if(by == :person,
          do: %{
            user_id: job.start_user_id,
            token_id: job.start_token_id,
            via_token_id: job.start_via_token_id
          }
        )
    }
  end

  @doc """
  What `request` comes to given the previous attempt's `facts`: the way, who chose it and why. Pure.
  """
  @spec decide(request(), facts()) :: decision()
  def decide(
        %{choice: choice, source: source, author: author},
        %{attempt: attempt, previous: previous}
      ) do
    base = %{
      way: :fresh,
      by: source,
      reason: nil,
      size: nil,
      limit: nil,
      from: nil,
      previous: nil,
      previous_ended: nil,
      changed: false,
      author: author
    }

    cond do
      is_nil(previous) and attempt == 1 ->
        %{base | by: :first}

      is_nil(previous) ->
        %{base | by: :engine, reason: :nothing_to_carry}

      choice == :fresh ->
        remember(base, previous)

      not previous.session? ->
        remember(%{base | by: :engine, reason: :nothing_to_carry}, previous)

      not previous.same? and source != :person ->
        remember(%{base | by: :engine, reason: :instructions_changed, changed: true}, previous)

      true ->
        carry(choice, remember(%{base | changed: not previous.same?}, previous), previous)
    end
  end

  defp remember(decision, previous),
    do: %{decision | previous: previous.attempt, previous_ended: previous.ended}

  defp carry(:resume, decision, previous), do: carried(decision, :resume, nil, previous)
  defp carry(:compact, decision, previous), do: carried(decision, :compact, nil, previous)

  defp carry(:auto, decision, %{ended: ended} = previous)
       when ended in [:converged, :budget_exhausted],
       do: by_size(decision, previous, @auto_threshold, :compact)

  # An ending that says something about the work is not carried by `auto`: the attempt meant to
  # escape it would carry it on (`docs/design/claude-code-events.md` § Resume).
  defp carry(:auto, decision, _previous), do: %{decision | reason: :ended}

  defp carry({:resume_below, tokens, otherwise}, decision, previous),
    do: by_size(decision, previous, tokens, otherwise)

  # The limit is recorded where a size decided, so that the page can say what it was set against.
  defp by_size(decision, %{size: nil} = previous, limit, otherwise),
    do: carried(%{decision | limit: limit}, otherwise, :no_size, previous)

  defp by_size(decision, %{size: size} = previous, limit, _otherwise) when size < limit,
    do: carried(%{decision | limit: limit}, :resume, :below, previous)

  defp by_size(decision, previous, limit, otherwise),
    do: carried(%{decision | limit: limit}, otherwise, :at_or_above, previous)

  defp carried(decision, :fresh, reason, previous),
    do: %{decision | reason: reason, size: previous.size}

  defp carried(decision, way, reason, previous) do
    %{decision | way: way, reason: reason, size: previous.size, from: previous.id}
  end

  # -- what a form is drawn from -------------------------------------------------------------

  @doc """
  What the choice for a coming attempt of `state_name` is drawn from, or nil when there is nothing
  to choose or say: the state runs no agent, or no attempt of it has run (its first begins fresh,
  and says nothing). `act` is `:move` (a transition, a jump or a hand-back; `:transition` names the
  edge, whose `start` is part of what the workflow says), or `:again` (Run again).

  The offer is `allowed/4`'s words and the decision each of them would come to (`ways`), so the
  line under the switch says what picking it does before it is picked, **by the rule the act asks**
  (`decide/2`). `opens_on` is the segment the switch opens on: Run again's *fresh*, and for a move
  the way the workflow's own request comes to now (a by-size value is drawn as the way it
  decides). Where the previous attempt kept no session, `carry?` is false and the form says it
  starts fresh instead of offering a switch.
  """
  @spec offer(Ticket.t(), Workflow.t(), String.t(), :move | :again, keyword()) :: map() | nil
  def offer(%Ticket{} = ticket, %Workflow{} = workflow, state_name, act, opts \\ []) do
    if agent_state?(workflow, state_name) do
      attempt = Jobs.next_attempt(Repo, ticket.id, state_name)

      case Repo.one(from(j in Jobs.previous_attempt(ticket.id, state_name, attempt), limit: 1)) do
        nil ->
          nil

        %Job{} = previous ->
          offer_from(ticket, workflow, state_name, act, previous, attempt, opts)
      end
    end
  end

  defp offer_from(ticket, workflow, state_name, act, previous, attempt, opts) do
    # The instructions are read from git only for a session there is something to carry, which is
    # the only case they are asked about.
    instructions =
      if kept_session?(previous),
        do: Jobs.instructions(ticket, workflow, state_name),
        else: nil

    facts = facts(Repo, ticket.id, state_name, attempt, instructions || %{})

    resolved =
      case act do
        :again -> request(:fresh, :person)
        :move -> resolve(workflow, state_name, opts[:transition])
      end

    opens = opens_on(act, resolved, facts)

    # The word the form opens on is what pressing it as it opened does, and that sends no start: the
    # workflow's own request, decided now. Every other word is a choice the person makes, so each is
    # the person's. Without this a workflow's `compact` over changed instructions would be drawn as
    # a carry the person chose and then run fresh by the engine.
    ways =
      words(act)
      |> Map.new(fn word -> {word, ticket_decision(word, resolved, facts)} end)
      |> Map.put(opens, decision_of(decide(resolved, facts)))

    carry? = facts.previous.session?

    %{
      state: state_name,
      attempt: attempt,
      previous: Map.take(facts.previous, [:attempt, :ended, :size, :same?, :session?]),
      carry?: carry?,
      allowed: allowed_words(act, carry?),
      opens_on: opens,
      workflow: %{choice: describe_choice(resolved.choice), source: resolved.source},
      ways: ways
    }
  end

  defp ticket_decision(word, resolved, facts),
    do: decision_of(decide(person_request(word, resolved, nil), facts))

  defp decision_of(decision),
    do: Map.take(decision, [:way, :by, :reason, :size, :limit, :changed])

  defp opens_on(:again, _resolved, _facts), do: "fresh"

  # A workflow's `auto` and `fresh` open on themselves. A carrying word opens on the way it comes
  # to, which is *fresh* where the instructions changed (the engine does not carry across them): the
  # form is drawn on what pressing it as it opened will do.
  defp opens_on(:move, %{choice: choice} = resolved, facts) when choice in [:resume, :compact],
    do: resolved |> decide(facts) |> Map.fetch!(:way) |> Atom.to_string()

  defp opens_on(:move, %{choice: choice}, _facts) when is_atom(choice),
    do: Atom.to_string(choice)

  # A by-size value has no segment of its own: it is drawn as the way it decides now.
  defp opens_on(:move, resolved, facts),
    do: resolved |> decide(facts) |> Map.fetch!(:way) |> Atom.to_string()

  defp describe_choice({:resume_below, _tokens, _otherwise} = choice),
    do: Grammar.describe(choice)

  defp describe_choice(choice), do: Atom.to_string(choice)

  @doc """
  The offers a ticket's surfaces are drawn from: Run again for the state it rests in and, for each
  state a move could go to (a transition's target or a jump's) that has run before, the move's —
  `%{again: offer | nil, moves: %{state => offer}}`. One function for the ticket page, the queue
  and the API (`Forge.Jobs.Extensions.cap_facts/2` is its sibling).
  """
  @spec previews(Ticket.t(), Workflow.t()) :: %{again: map() | nil, moves: %{String.t() => map()}}
  def previews(%Ticket{} = ticket, %Workflow{} = workflow) do
    edges =
      workflow
      |> Workflow.transitions_from(ticket.state)
      |> Enum.reverse()
      |> Map.new(&{&1.to, &1})

    moves =
      for to <- Enum.uniq(Map.keys(edges) ++ Forge.Engine.jumps(ticket, workflow)),
          offer = offer(ticket, workflow, to, :move, transition: edges[to]),
          into: %{},
          do: {to, offer}

    %{again: offer(ticket, workflow, ticket.state, :again), moves: moves}
  end

  @doc """
  What an extension of `job` is drawn from: the decision each word would come to for the job as its
  own previous attempt — the size of its context and what `auto` would do with it.
  """
  @spec extend_offer(Job.t()) :: map()
  def extend_offer(%Job{} = job) do
    facts = facts_of(Repo, job)
    resolved = request(:resume, :person)

    %{
      previous: Map.take(facts.previous, [:attempt, :ended, :size, :same?, :session?]),
      allowed: words(:extend),
      opens_on: "resume",
      ways: Map.new(words(:extend), &{&1, ticket_decision(&1, resolved, facts)})
    }
  end

  # -- facts ----------------------------------------------------------------------------------

  @doc """
  What `decide/2` is given about the agent attempt before attempt `attempt` of `state_name`:
  whether there is one, how it ended, whether it kept a session to carry on, whether it was given
  the same instructions as the new attempt (`instructions`: the `prompt` and `preamble_hash` it
  will be given) and the size of the context its latest run reported.
  """
  @spec facts(module(), String.t(), String.t(), pos_integer(), map()) :: facts()
  def facts(repo, ticket_id, state_name, attempt, instructions) do
    previous =
      repo.one(from(j in Jobs.previous_attempt(ticket_id, state_name, attempt), limit: 1))

    same? = previous && same_instructions?(previous, instructions)
    %{attempt: attempt, previous: previous && previous_facts(repo, previous, same?)}
  end

  @doc "The facts of an extension's job: it is its own previous attempt, and its instructions are its own."
  @spec facts_of(module(), Job.t()) :: facts()
  def facts_of(repo, %Job{} = job) do
    # The job's own session, which `Forge.Jobs.Extensions.extendable/3` has asked for as the row says
    # it: whether the store still serves the file is asked when the run is assigned
    # (`Forge.Jobs.assign/2`), which fails the job where it does not.
    %{attempt: job.attempt, previous: previous_facts(repo, job, true, &session_fields?/1)}
  end

  defp previous_facts(repo, %Job{} = job, same?, kept? \\ &kept_session?/1) do
    %{
      id: job.id,
      attempt: job.attempt,
      ended: if(job.status == :finished, do: job.outcome),
      session?: kept?.(job),
      same?: same?,
      size: size_of(repo, job)
    }
  end

  defp same_instructions?(%Job{spec: spec}, %{prompt: prompt, preamble_hash: hash}) do
    spec = spec || %{}
    spec["prompt"] == prompt and spec["preamble_hash"] == hash
  end

  # Instructions that could not be read (`Forge.Jobs.instructions/3`) are not known to be the same.
  defp same_instructions?(%Job{}, _unknown), do: false

  @doc """
  Whether a job kept a session a later attempt could carry on: its id, the file it was uploaded to,
  and that the store still serves that file — not packed or removed with its ticket, not pruned
  (`Forge.Storage.stat/1`, the lookup its doors answer 409 and 410 from).
  """
  @spec kept_session?(Job.t()) :: boolean()
  def kept_session?(%Job{} = job), do: session_fields?(job) and session_served?(job)

  @doc "Whether the job records a session: an id and a file."
  @spec session_fields?(Job.t()) :: boolean()
  def session_fields?(%Job{harness_session_id: id, session_blob: %{"key" => key}})
      when is_binary(id) and is_binary(key),
      do: true

  def session_fields?(%Job{}), do: false

  @doc "Whether the store still serves the file of the session the job recorded."
  @spec session_served?(Job.t()) :: boolean()
  def session_served?(%Job{session_blob: %{"key" => key}}) when is_binary(key),
    do: match?({:ok, _info}, Forge.Storage.stat(key))

  def session_served?(%Job{}), do: false

  # The context the attempt's latest run that reported one ended with. A run that made no model
  # call reports none and does not count; no run reporting one is no size.
  defp size_of(repo, %Job{id: id}) do
    repo.one(
      from r in Run,
        where: r.job_id == ^id and not is_nil(r.context_tokens),
        order_by: [desc: r.started_at, desc: r.inserted_at],
        limit: 1,
        select: r.context_tokens
    )
  end

  # -- what a job records ---------------------------------------------------------------------

  @doc """
  The columns a decision writes on a job (or, without the `from`, an extension): the way, who chose
  it, why, the size it read and, when a person chose, which person or token.
  """
  @spec columns(decision()) :: map()
  def columns(%{by: by, author: author} = decision) do
    author =
      if by == :person and author != nil,
        do: Map.new(author, fn {k, v} -> {:"start_#{k}", v} end),
        else: %{}

    Map.merge(
      %{
        start: decision.way,
        start_by: by,
        start_reason: decision.reason,
        start_size: decision.size,
        start_limit: decision.limit
      },
      author
    )
  end

  @doc "The columns a decision writes on an extension, which names its author itself."
  @spec extension_columns(decision()) :: map()
  def extension_columns(decision),
    do:
      decision
      |> columns()
      |> Map.take([:start, :start_by, :start_reason, :start_size, :start_limit])

  @doc """
  What the first run of a carried start is told, as the spec's `start` carries it to the worker:
  the way, the attempt it carries on from and how that ended, the size, and whether the
  instructions changed since its session began.
  """
  @spec spec_start(Job.t()) :: map() | nil
  def spec_start(%Job{start: way} = job) when way in [:resume, :compact] do
    previous = job.resume_from_id && Repo.get(Job, job.resume_from_id)

    %{
      "way" => Atom.to_string(way),
      "previous_attempt" => previous && previous.attempt,
      "previous_ended" => previous && previous.outcome && Atom.to_string(previous.outcome),
      "size" => job.start_size,
      "instructions_changed" => previous != nil and not same_as_spec?(previous, job)
    }
  end

  def spec_start(%Job{}), do: nil

  defp same_as_spec?(%Job{spec: old}, %Job{spec: new}),
    do: old["prompt"] == new["prompt"] and old["preamble_hash"] == new["preamble_hash"]

  @doc """
  Whether the job's next run opens a carried start: it carries one (`resume` or `compact`), has
  none of its own session yet, and names the attempt it carries from. After its first run the job
  holds a session of its own and a resume is an ordinary one.
  """
  @spec required?(Job.t()) :: boolean()
  def required?(%Job{start: way, resume_from_id: from} = job) when way in [:resume, :compact],
    do: is_binary(from) and not session_fields?(job)

  def required?(%Job{}), do: false

  @steps ~w(session compaction)

  @doc """
  What a run reports of a start that failed — `%{"step", "reason"}`, the step `session` (the
  session could not be reopened) or `compaction` — or nil. Only a known step and a text reason are
  taken, the reason cut to a line's worth: it is shown on the job page and carried on an event.
  """
  @spec failed(map() | nil) :: %{String.t() => String.t()} | nil
  def failed(%{"start_failed" => %{"step" => step, "reason" => reason}})
      when step in @steps and is_binary(reason),
      do: %{"step" => step, "reason" => String.slice(reason, 0, 500)}

  def failed(_harness), do: nil
end
