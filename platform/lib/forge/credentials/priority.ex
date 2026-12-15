defmodule Forge.Credentials.Priority do
  @moduledoc """
  A credential's priority now: the effect of the first rule of its ruleset, in order, whose
  condition holds (`docs/design/credentials.md` § Rules and rulesets). Pure: the rules and the facts
  are given.

  A rule here is anything with `:name`, `:condition`, `:off` and `:priority` — a `Forge.Credentials.Rule`
  or a map of those.
  """

  alias Forge.Credentials.Condition

  @type effect :: 0..99 | :off
  @type decided :: {effect(), map() | nil}

  # The longest *now* line the You page draws before it says it depends on the work.
  @line_bound 160

  @doc """
  The priority now and the rule that set it. **The first rule that holds decides**; with no rule
  holding, or no rules, it is `{0, nil}` — which is also what a credential with no ruleset is.
  """
  @spec now([map()], map()) :: decided()
  def now(rules, facts) do
    case Enum.find(rules, &Condition.holds?(&1.condition, facts)) do
      nil -> {0, nil}
      %{off: true} = rule -> {:off, rule}
      rule -> {rule.priority, rule}
    end
  end

  @doc "The effect alone, for the pick."
  @spec effect([map()], map()) :: effect()
  def effect(rules, facts), do: rules |> now(facts) |> elem(0)

  @doc """
  What a credential's priority is for *each kind of work*, for the You page's *now* line.

  `works` are sample works, `%{project_id:, chat?:, model:}`; `facts` carries the moment and the
  credential's figures. Each work is decided; when every one is decided alike the answer is
  `{:one, decided}`. When the result depends on one thing about the work — chat or job, the
  project, the model — or on two or on all three together, it is `{:split, [{label, decided}]}`, one
  per value (or per combination of values). A line longer than 160 characters is `:depends`, as the
  line would not fit. `names` maps a project id to its name.
  """
  @spec cases([map()], map(), [map()], %{String.t() => String.t()}) ::
          {:one, decided()} | {:split, [{String.t(), decided()}]} | :depends
  def cases(rules, facts, works, names \\ %{}) do
    decided = Enum.map(works, &{&1, now(rules, Map.merge(facts, &1))})

    case decided |> Enum.map(&elem(&1, 1)) |> Enum.uniq_by(&key/1) do
      [] -> {:one, {0, nil}}
      [only] -> {:one, only}
      _several -> split(decided, names)
    end
  end

  # What the work can differ by, and the groups of those to try: one at a time first, then two,
  # then all three, so the line names no more than it has to.
  @dimensions [:chat?, :project_id, :model]
  @groupings [
    [:chat?],
    [:project_id],
    [:model],
    [:chat?, :project_id],
    [:chat?, :model],
    [:project_id, :model],
    @dimensions
  ]

  defp split(decided, names) do
    Enum.find_value(@groupings, :depends, fn dims -> by(decided, dims, names) end)
  end

  defp by(decided, dims, names) do
    groups = Enum.group_by(decided, fn {work, _} -> Map.take(work, dims) end)

    if uniform?(groups) do
      split =
        groups
        |> Enum.map(fn {values, [{_, result} | _]} -> {label(values, names), result} end)
        |> Enum.sort_by(&elem(&1, 0))

      if String.length(line({:split, split})) <= @line_bound, do: {:split, split}
    end
  end

  # `chats`, `game`, `no model`; together, `chats in game on some-model`, with each part only when
  # the grouping has it.
  defp label(values, names) do
    case {part(values, :chat?, names), part(values, :project_id, names),
          part(values, :model, names)} do
      {chat, nil, nil} -> chat
      {nil, project, nil} -> project
      {nil, nil, model} -> model
      {chat, project, nil} -> join(chat, "in", project)
      {chat, nil, model} -> join(chat, "on", model)
      {nil, project, model} -> join(project, "on", model)
      {chat, project, model} -> join(join(chat, "in", project), "on", model)
    end
  end

  defp join(first, word, second), do: "#{first} #{word} #{second}"

  defp part(values, :chat?, _names) do
    case values do
      %{chat?: true} -> "chats"
      %{chat?: false} -> "jobs"
      _absent -> nil
    end
  end

  defp part(values, :project_id, names) do
    case values do
      %{project_id: id} -> Map.get(names, id, "other work")
      _absent -> nil
    end
  end

  defp part(values, :model, _names) do
    case values do
      %{model: model} -> model || "no model"
      _absent -> nil
    end
  end

  # A dimension decides the result when every work with the same value of it is decided alike.
  defp uniform?(groups),
    do:
      Enum.all?(groups, fn {_value, rows} ->
        rows |> Enum.map(&key(elem(&1, 1))) |> Enum.uniq() |> length() == 1
      end)

  defp key({effect, rule}), do: {effect, rule && rule.name}

  @doc "Whether any of the work the cases name is switched off."
  @spec off?({:one, decided()} | {:split, [{String.t(), decided()}]} | :depends) :: boolean()
  def off?({:one, {effect, _rule}}), do: effect == :off

  def off?({:split, parts}),
    do: Enum.any?(parts, fn {_label, {effect, _rule}} -> effect == :off end)

  def off?(:depends), do: false

  @doc """
  The line the row says: `now: off, by weekend-off`, `now: priority 0, no ruleset`,
  `now: chats 0, by chats-first; jobs off, by jobs-off`, or `now: depends on the work`.
  `ruleset?` says whether the credential follows a ruleset, which is the only difference between its
  two ways of being at 0 with no rule.
  """
  @spec line({:one, decided()} | {:split, [{String.t(), decided()}]} | :depends, boolean()) ::
          String.t()
  def line(cases, ruleset? \\ true)

  def line(:depends, _ruleset?), do: "now: depends on the work"
  def line({:one, decided}, ruleset?), do: "now: " <> one(decided, ruleset?, true)

  def line({:split, parts}, ruleset?) do
    "now: " <>
      Enum.map_join(parts, "; ", fn {label, d} -> label <> " " <> one(d, ruleset?, false) end)
  end

  @doc """
  The same said for a card's foot on `/usage`, with a middle dot where the row's line has a comma:
  `priority 0 · by max-first`, `off · by weekend-off`, `priority 0 · no ruleset`, the cases of a split
  as the row says them without its `now: `, or `depends on the work`. It is the row's own words
  (`line/2`) with the dot, so a card and the settings row cannot say two things about one priority.
  """
  @spec foot({:one, decided()} | {:split, [{String.t(), decided()}]} | :depends, boolean()) ::
          String.t()
  def foot({:one, {:off, rule}}, _ruleset?), do: "off · by #{rule.name}"
  def foot({:one, {n, nil}}, false), do: "priority #{n} · no ruleset"
  def foot({:one, {n, nil}}, true), do: "priority #{n} · no rule holds"
  def foot({:one, {n, rule}}, _ruleset?), do: "priority #{n} · by #{rule.name}"

  def foot(cases, ruleset?) do
    "now: " <> text = line(cases, ruleset?)
    text
  end

  @doc """
  The names of the rules that switch the credential off, when **every** kind of work is switched off —
  what a card says as *off, by weekend-off* and the state it is in — and nil otherwise, including when
  the line depends on the work in more cases than it names.
  """
  @spec all_off({:one, decided()} | {:split, [{String.t(), decided()}]} | :depends) ::
          [String.t()] | nil
  def all_off({:one, {:off, rule}}), do: [rule.name]

  def all_off({:split, parts}) do
    if Enum.all?(parts, fn {_label, {effect, _rule}} -> effect == :off end),
      do: parts |> Enum.map(fn {_label, {:off, rule}} -> rule.name end) |> Enum.uniq(),
      else: nil
  end

  def all_off(_cases), do: nil

  defp one({:off, rule}, _ruleset?, _long), do: "off, by #{rule.name}"

  defp one({n, nil}, false, long),
    do: if(long, do: "priority #{n}, no ruleset", else: "#{n}, no ruleset")

  defp one({n, nil}, true, long),
    do: if(long, do: "priority #{n}, no rule holds", else: "#{n}, no rule holds")

  defp one({n, rule}, _ruleset?, long),
    do: if(long, do: "priority #{n}, by #{rule.name}", else: "#{n}, by #{rule.name}")

  @doc """
  A rule as a person reads it: its condition and what it does, `weekly resets within 1d → priority 0`.
  """
  @spec sentence(map(), %{String.t() => String.t()}) :: String.t()
  def sentence(rule, names),
    do: Condition.sentence(rule.condition, names) <> " → " <> effect_text(rule)

  @doc "A rule's effect as text: `priority 5` or `off`."
  @spec effect_text(map()) :: String.t()
  def effect_text(%{off: true}), do: "off"
  def effect_text(%{priority: n}), do: "priority #{n}"
end
