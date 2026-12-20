defmodule ForgeWeb.Components.StartSwitch do
  @moduledoc """
  How the next attempt of an agent state begins, drawn where a person makes one: the switch
  (*Auto · Carry on · Compact · Fresh*; Extend has the first three) and the line under it that says
  what the picked word does now (`docs/design/ui.md` § How a return starts).

  **One pure model, `view/2`, and one component, `switch/1`**, as `ForgeWeb.Components.MoreRoom` is
  built. The offer is `Forge.Jobs.Start.offer/5` (or `extend_offer/1`): the decision each word comes
  to for this ticket, by the rule the act asks, so the line is the engine's own answer and not a
  second opinion. What was picked is held in the form's draft under `start`, with `start_for`
  naming the way it was picked for, so a choice made for one way is never carried to another.

  Where the previous attempt kept no session there is nothing to choose, and the form says the
  state starts fresh and why, instead of a switch that could only refuse.

  The words for how a job began (`began/1`, `step_word/1`) are here too, so the job page, the Steps
  row and the Workflow view say a start in the same words.
  """

  use Phoenix.Component

  alias ForgeWeb.Format
  alias ForgeWeb.UI.Forms

  @threshold Forge.Jobs.Start.auto_threshold()
  @labels [auto: "Auto", resume: "Carry on", compact: "Compact", fresh: "Fresh"]

  @type model :: %{
          switch?: boolean(),
          options: [{String.t(), String.t()}],
          selected: String.t() | nil,
          opened: String.t() | nil,
          says: String.t(),
          title: String.t() | nil
        }

  @doc "The label a word is drawn with."
  @spec label(String.t() | atom()) :: String.t()
  def label(word), do: Keyword.fetch!(@labels, to_existing(word))

  defp to_existing(word) when is_atom(word), do: word
  defp to_existing(word) when is_binary(word), do: String.to_existing_atom(word)

  @doc """
  What the switch shows for `offer` (nil for none) when the person has picked `typed` (the held
  draft's `start`, for the way it was drawn on): which word is selected and what the line says.
  A typed word the offer does not allow is ignored, and the switch opens on what the act opens on.
  """
  @spec view(map() | nil, String.t() | nil) :: model() | nil
  def view(nil, _typed), do: nil

  def view(%{} = offer, typed) do
    carry? = Map.get(offer, :carry?, true)
    allowed = offer.allowed
    selected = if typed in allowed, do: typed, else: offer.opens_on

    if carry? do
      decision = offer.ways[selected]

      %{
        switch?: true,
        options: for(word <- allowed, do: {label(word), word}),
        selected: selected,
        opened: offer.opens_on,
        says: says(offer, selected, decision),
        title: context(decision && decision.size)
      }
    else
      %{
        switch?: false,
        options: [],
        selected: nil,
        opened: nil,
        says: nothing_to_carry(offer),
        title: nil
      }
    end
  end

  defp nothing_to_carry(%{previous: %{attempt: attempt}}),
    do: "Starts fresh: attempt ##{attempt} kept no session to carry on."

  defp nothing_to_carry(_offer), do: "Starts fresh: there is no session to carry on."

  @doc """
  The sentence under the switch for `word`, from the decision it comes to (`Forge.Jobs.Start.decide/2`):
  what the attempt does, and the rule or the figure that says so.
  """
  @spec says(map(), String.t(), map() | nil) :: String.t()
  def says(_offer, _word, nil), do: ""

  # A person who picks a carrying word across changed instructions is the one allowed to.
  def says(offer, word, %{way: way, by: :person, changed: true} = decision) when way != :fresh do
    carry_phrase(word, offer, decision) <>
      " The instructions changed since attempt ##{attempt(offer)}; you chose to carry on anyway."
  end

  def says(offer, _word, %{way: :fresh, by: :engine, reason: :instructions_changed}) do
    "Starts fresh: the instructions changed since attempt ##{attempt(offer)}, " <>
      "so its session is not carried on."
  end

  def says(offer, _word, %{way: :fresh, by: :engine, reason: :nothing_to_carry}),
    do: nothing_to_carry(offer)

  def says(offer, _word, %{way: :fresh, reason: :ended}) do
    "Starts fresh: attempt ##{attempt(offer)} #{ended_words(offer.previous.ended)}, " <>
      "which Auto does not carry on."
  end

  def says(_offer, "fresh", %{way: :fresh}),
    do: "Starts fresh, with nothing carried from the last attempt."

  def says(_offer, _word, %{way: :fresh}), do: "Starts fresh."
  def says(offer, word, decision), do: carry_phrase(word, offer, decision)

  defp carry_phrase(_word, offer, %{way: how, reason: reason, size: size} = decision) do
    from = "attempt ##{attempt(offer)}'s session"
    limit = limit(decision)

    case {how, reason} do
      {:resume, :below} ->
        "Carries on from #{from}: its context is #{rounded(size)}, below #{limit}."

      {:compact, :at_or_above} ->
        "Compacts #{from} first: its context is #{rounded(size)}, at or above #{limit}."

      {:compact, :no_size} ->
        "Compacts #{from} first: the size of its context was not recorded."

      {:resume, _reason} ->
        "Carries on from #{from}#{size_clause(size)}."

      {:compact, _reason} ->
        "Compacts #{from} first, then carries on#{size_clause(size)}."
    end
  end

  # A context's size is what the model read, not a weighted figure: `Format.exact/1` says weighted.
  defp context(nil), do: nil
  defp context(size), do: String.replace_suffix(Format.exact(size), "weighted tokens", "tokens")

  defp size_clause(nil), do: ""
  defp size_clause(size), do: " (its context is #{rounded(size)})"

  defp attempt(%{previous: %{attempt: attempt}}), do: attempt
  defp attempt(_offer), do: "?"

  @doc "A token count rounded for reading: `412k`, `1.2M`; the exact figure is in a title."
  @spec rounded(non_neg_integer() | nil) :: String.t()
  def rounded(nil), do: "unknown"
  def rounded(tokens) when tokens < 1_000, do: Integer.to_string(tokens)

  def rounded(tokens) when tokens < 999_500, do: "#{round(tokens / 1_000)}k"

  def rounded(tokens) do
    text = :erlang.float_to_binary(tokens / 1_000_000, decimals: 1)
    String.replace_suffix(text, ".0", "") <> "M"
  end

  defp ended_words(:converged), do: "finished"
  defp ended_words(:budget_exhausted), do: "ran out of budget"
  defp ended_words(:error), do: "failed"
  defp ended_words(:did_not_converge), do: "did not converge"
  defp ended_words(:cancelled), do: "was cancelled"
  defp ended_words(_other), do: "ended another way"

  @doc """
  What a way would do as it is drawn, in a few words for the end of its row — *starts fresh*,
  *carries on its session*, *compacts its session first* — or "" where nothing is chosen: no offer,
  or nothing to carry on.
  """
  @spec short(map() | nil) :: String.t()
  def short(nil), do: ""
  def short(%{carry?: false}), do: " · starts fresh: no session to carry on"

  def short(%{opens_on: word, ways: ways}) do
    case ways[word] do
      %{way: :resume} = way -> " · carries on its session" <> size_note(way)
      %{way: :compact} = way -> " · compacts its session first" <> size_note(way)
      %{way: :fresh} -> " · starts fresh"
      nil -> ""
    end
  end

  def short(_offer), do: ""

  defp size_note(%{size: size}) when is_integer(size), do: " (#{rounded(size)})"
  defp size_note(_way), do: ""

  # -- how a job began ---------------------------------------------------------------------

  @doc """
  How a job began, in words, from the start map `ForgeWeb.Api.Render` gives a job
  (`%{way, chosen_by, reason, size, …}`), or nil for a job that records none (an attempt before
  this was kept, a conversation, a command).
  """
  @spec began(map() | nil) :: String.t() | nil
  def began(nil), do: nil

  def began(%{} = start) do
    case why(start) do
      nil -> how(start)
      why -> how(start) <> " — " <> why
    end
  end

  @doc "What the attempt did, without why: the first half of `began/1`."
  @spec how(map()) :: String.t()
  def how(%{way: :resume}), do: "Carried on from the previous attempt's session"

  def how(%{way: :compact, compacted: %{before: before, after: after_}}) do
    "Compacted the previous attempt's session, then carried on · " <>
      "#{rounded(before)} → #{rounded(after_)}"
  end

  def how(%{way: :compact}), do: "Compacted the previous attempt's session, then carried on"
  def how(%{way: _fresh}), do: "Started fresh"

  @doc "Why it did, from who chose and the rule's reason: the second half of `began/1`."
  @spec why(map()) :: String.t() | nil
  def why(%{chosen_by: :first}), do: "the first attempt of the state"
  def why(%{chosen_by: :person}), do: "chosen by a person"

  def why(%{chosen_by: :engine, reason: :nothing_to_carry}),
    do: "the previous attempt kept no session"

  def why(%{chosen_by: :engine, reason: :instructions_changed}),
    do: "the instructions changed since the previous attempt"

  def why(%{chosen_by: :auto, reason: :ended}),
    do: "Auto does not carry on an attempt that ended that way"

  def why(%{chosen_by: :auto, reason: reason} = start) when reason != nil,
    do: "Auto: " <> size_reason(reason, start, "its context")

  def why(%{chosen_by: :auto}), do: "Auto"

  def why(%{chosen_by: by, reason: reason} = start)
      when by in [:transition, :state, :defaults] do
    says = "the workflow's #{by} says so"
    if reason, do: says <> ": " <> size_reason(reason, start, "its context"), else: says
  end

  def why(_start), do: nil

  # The limit is the one the decision was set against (`start_limit`); a job that did not record it
  # was decided against Auto's.
  defp size_reason(:below, %{size: size} = start, what),
    do: "#{what} was #{rounded(size)}, below #{limit(start)}"

  defp size_reason(:at_or_above, %{size: size} = start, what),
    do: "#{what} was #{rounded(size)}, at or above #{limit(start)}"

  defp size_reason(:no_size, _start, what), do: "the size of #{what} was not recorded"
  defp size_reason(_reason, _start, _what), do: "it came to this"

  defp limit(%{limit: limit}) when is_integer(limit), do: rounded(limit)
  defp limit(_start), do: rounded(@threshold)

  @doc """
  Who chose how an attempt began: a person (named by `person`, their address, where it is known), the
  workflow at the place it says so, Auto where nothing said, or forge itself for the first attempt
  and where there was nothing to carry or the instructions had changed.
  """
  @spec chosen_by(map(), String.t() | nil) :: String.t()
  def chosen_by(%{chosen_by: :person}, nil), do: "a person"
  def chosen_by(%{chosen_by: :person}, person), do: person

  def chosen_by(%{chosen_by: :transition, transition: %{} = edge}, _person),
    do: "the workflow, on the transition #{edge_words(edge)}"

  def chosen_by(%{chosen_by: :transition}, _person), do: "the workflow, on the transition"
  def chosen_by(%{chosen_by: :state}, _person), do: "the workflow, on the state"
  def chosen_by(%{chosen_by: :defaults}, _person), do: "the workflow, in its defaults"

  def chosen_by(%{chosen_by: :auto, reason: :at_or_above, size: size} = start, _person)
      when is_integer(size),
      do: "Auto, #{rounded(size)} ≥ #{limit(start)}"

  def chosen_by(%{chosen_by: :auto, reason: :below, size: size} = start, _person)
      when is_integer(size),
      do: "Auto, #{rounded(size)} below #{limit(start)}"

  def chosen_by(%{chosen_by: :auto, reason: :no_size}, _person), do: "Auto, size not recorded"
  def chosen_by(%{chosen_by: :auto}, _person), do: "Auto, which nothing in the workflow overrode"
  def chosen_by(%{}, _person), do: "forge"

  # `reviewing → implementing on issues_found`, as the transition that was taken says it.
  defp edge_words(%{from: from, to: to, outcome: outcome}) when is_binary(outcome),
    do: "(#{from} → #{to} on #{outcome})"

  defp edge_words(%{from: from, to: to}), do: "(#{from} → #{to})"

  @doc """
  What a job that ended in `start_failed` says, in words: the compaction failed or the session
  could not be reopened, with what the harness or the check said, and that Run again starts fresh
  (`docs/design/ui.md` § How a return starts). `failed` is the map the job's finish records
  (`"step"` and `"reason"`); nil for none.
  """
  @spec failure(map() | nil) :: String.t() | nil
  def failure(%{"step" => step, "reason" => reason}) when is_binary(reason) do
    head =
      case step do
        "compaction" -> "The compaction failed"
        _session -> "The session could not be reopened"
      end

    "#{head}: #{reason}. Run again starts fresh."
  end

  def failure(_failed), do: nil

  @doc "A short word for the Steps row: how a state's latest attempt began, or nil."
  @spec step_word(map() | nil) :: String.t() | nil
  def step_word(nil), do: nil
  def step_word(%{way: :resume}), do: "carried on"
  def step_word(%{way: :compact}), do: "compacted"
  def step_word(%{chosen_by: :first}), do: nil
  def step_word(%{way: :fresh}), do: "fresh"
  def step_word(_start), do: nil

  # -- drawing -----------------------------------------------------------------------------

  # Extend reopens the job's own session, so it asks how it *carries on*; every other act, how it starts.
  defp label_of("extend"), do: "How it carries on"
  defp label_of(_way), do: "How it starts"

  attr :offer, :map,
    default: nil,
    doc: "`Forge.Jobs.Start.offer/5` or `extend_offer/1`; nil draws nothing"

  attr :way, :string, required: true, doc: "the value of the way the switch is drawn for"
  attr :drafts, :map, default: %{}
  attr :draft, :string, default: "ways-forward"
  attr :prefix, :string, default: "way"
  attr :form, :string, default: nil

  @doc "The switch and the line under it; nothing where the state runs no agent or has not run."
  def switch(assigns) do
    draft = Map.get(assigns.drafts, assigns.draft, %{})
    typed = if draft["start_for"] == assigns.way, do: draft["start"]
    assigns = assign(assigns, :m, view(assigns.offer, typed))

    ~H"""
    <div :if={@m} id={"#{@prefix}-start"} class="ui-start" data-start={@m.selected || "fresh"}>
      <input type="hidden" name="start_for" value={@way} form={@form} />
      <input type="hidden" name="start_opened" value={@m.opened} form={@form} />
      <p :if={@m.switch?} id={"#{@prefix}-start-label"} class="ui-start-label">
        {label_of(@way)}
      </p>
      <Forms.segmented
        :if={@m.switch?}
        id={"#{@prefix}-start-switch"}
        name="start"
        options={@m.options}
        value={@m.selected}
        size="md"
        aria-label={label_of(@way)}
      />
      <p id={"#{@prefix}-start-says"} class="ui-start-says" title={@m.title}>{@m.says}</p>
    </div>
    """
  end
end
