defmodule Forge.Credentials.Condition do
  @moduledoc """
  The one condition of a credential rule (`docs/design/credentials.md` § Rules and rulesets): read
  from the fields a person typed, held against the facts of a moment and a piece of work, and put
  into a sentence.

  A condition is a map with a `"kind"`, which is what the database stores. **Pure**: nothing here
  reads a table, a clock or a window. The caller gives `holds?/2` the facts, so a rule is judged
  against the same instant and the same figures as the pick that asked.

  **What the facts are** (`holds?/2`): `:now`; `:windows`, one credential's entry of
  `Forge.Credentials.windows/2` (`%{"five_hour" => %{utilization:, resets_at:, limited:}}`); `:used`,
  what that credential has used today; and the work: `:project_id`, `:chat?` and `:model`.

  **A condition whose figure is unknown does not hold**: a window never reported, or rolled over, has
  no reset and no utilization. No usage today is 0, a known figure.
  """

  @kinds [
    {"always", "always"},
    {"days", "days"},
    {"hours", "hours"},
    {"dates", "dates"},
    {"resets_within", "a window resets within"},
    {"window_used", "a window used above or below"},
    {"used_today", "used today above or below"},
    {"project", "project"},
    {"chat_or_job", "chat or job"},
    {"model", "model"}
  ]

  @day_names ~w(Mon Tue Wed Thu Fri Sat Sun)
  @windows [{"five_hour", "5-hour"}, {"seven_day", "weekly"}]
  @max_within 7 * 86_400
  @model_max 100

  @type t :: %{required(String.t()) => term()}

  @doc "The kinds, `{key, label}`, *always* first: what the editor's select offers."
  @spec kinds() :: [{String.t(), String.t()}]
  def kinds, do: @kinds

  @doc "The two windows a rule may read, `{key, label}`."
  @spec windows() :: [{String.t(), String.t()}]
  def windows, do: @windows

  @doc "The day names, Monday first: `{iso_day, short_name}`."
  @spec days() :: [{pos_integer(), String.t()}]
  def days, do: Enum.with_index(@day_names, 1) |> Enum.map(fn {name, n} -> {n, name} end)

  @doc """
  The condition a form's fields make, or the refusals by field. `params` is the form as it came off
  the wire; `project_ids` are the projects the owner is a member of now, the only ones a project
  condition may name (criterion 32). Only the fields the chosen kind reads are looked at.
  """
  @spec parse(map(), [String.t()]) :: {:ok, t()} | {:error, %{String.t() => String.t()}}
  def parse(params, project_ids) do
    kind = params["kind"]

    case read(kind, params, project_ids) do
      {:ok, rest} -> {:ok, Map.put(rest, "kind", kind)}
      {:error, errors} -> {:error, errors}
    end
  end

  defp read("always", _params, _projects), do: {:ok, %{}}

  defp read("days", params, _projects) do
    days =
      params["days"]
      |> List.wrap()
      |> Enum.flat_map(fn day ->
        case Integer.parse(to_string(day)) do
          {n, ""} when n in 1..7 -> [n]
          _other -> []
        end
      end)
      |> Enum.uniq()
      |> Enum.sort()

    if days == [],
      do: {:error, %{"days" => "choose at least one day"}},
      else: {:ok, %{"days" => days}}
  end

  defp read("hours", params, _projects) do
    from = time_of_day(params["from"])
    to = time_of_day(params["to"])

    cond do
      from == :error ->
        {:error, %{"from" => "must be a time of day such as 09:00"}}

      to == :error ->
        {:error, %{"to" => "must be a time of day such as 18:00"}}

      from == to ->
        {:error, %{"to" => "must differ from the start: the hours would be none or all"}}

      true ->
        {:ok, %{"from" => clock(from), "to" => clock(to)}}
    end
  end

  defp read("dates", params, _projects) do
    from = date(params["date_from"])
    to = date(params["date_to"])

    cond do
      from == :error -> {:error, %{"date_from" => "must be a date such as 2026-12-24"}}
      to == :error -> {:error, %{"date_to" => "must be a date such as 2027-01-02"}}
      Date.compare(to, from) == :lt -> {:error, %{"date_to" => "must not be before the start"}}
      true -> {:ok, %{"from" => Date.to_iso8601(from), "to" => Date.to_iso8601(to)}}
    end
  end

  defp read("resets_within", params, _projects) do
    with {:ok, window} <- window(params["window"]),
         {:ok, seconds} <- duration(params["within"]) do
      {:ok, %{"window" => window, "seconds" => seconds}}
    end
  end

  defp read("window_used", params, _projects) do
    with {:ok, window} <- window(params["window"]),
         {:ok, op} <- above_below(params["op"]),
         {:ok, percent} <- percent(params["percent"]) do
      {:ok, %{"window" => window, "op" => op, "percent" => percent}}
    end
  end

  defp read("used_today", params, _projects) do
    with {:ok, op} <- above_below(params["op"]),
         {:ok, tokens} <- tokens(params["tokens"]) do
      {:ok, %{"op" => op, "tokens" => tokens}}
    end
  end

  defp read("project", params, project_ids) do
    ids = params["projects"] |> List.wrap() |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()

    cond do
      ids == [] ->
        {:error, %{"projects" => "choose at least one project"}}

      Enum.any?(ids, &(&1 not in project_ids)) ->
        {:error, %{"projects" => "names a project you are not in"}}

      true ->
        {:ok, %{"op" => one_or_none(params["project_op"]), "project_ids" => ids}}
    end
  end

  defp read("chat_or_job", params, _projects) do
    case params["is"] do
      is when is in ["chat", "job"] -> {:ok, %{"is" => is}}
      _other -> {:error, %{"is" => "choose chat or job"}}
    end
  end

  defp read("model", params, _projects) do
    models = models(params["models"])

    cond do
      models == [] ->
        {:error, %{"models" => "name at least one model"}}

      Enum.any?(models, &(String.length(&1) > @model_max)) ->
        {:error, %{"models" => "each model is at most #{@model_max} characters"}}

      true ->
        {:ok, %{"op" => one_or_none(params["model_op"]), "models" => models}}
    end
  end

  defp read(_unknown, _params, _projects), do: {:error, %{"kind" => "is not a kind of condition"}}

  defp window(window) when window in ["five_hour", "seven_day"], do: {:ok, window}
  defp window(nil), do: {:ok, "five_hour"}
  defp window(_other), do: {:error, %{"window" => "choose the 5-hour or the weekly window"}}

  defp above_below(op) when op in ["above", "below"], do: {:ok, op}
  defp above_below(nil), do: {:ok, "above"}
  defp above_below(_other), do: {:error, %{"op" => "choose above or below"}}

  defp one_or_none("none_of"), do: "none_of"
  defp one_or_none(_one_of), do: "one_of"

  defp duration(text) do
    with text when is_binary(text) <- text,
         [_, n, unit] <- Regex.run(~r/\A(\d{1,6})([mhd])\z/, String.trim(text)),
         seconds = String.to_integer(n) * unit_seconds(unit),
         true <- seconds >= 60 and seconds <= @max_within do
      {:ok, seconds}
    else
      _other -> {:error, %{"within" => "must be a time such as 30m, 2h or 1d, up to 7d"}}
    end
  end

  defp unit_seconds("m"), do: 60
  defp unit_seconds("h"), do: 3_600
  defp unit_seconds("d"), do: 86_400

  defp percent(value) do
    with value when is_binary(value) or is_integer(value) <- value,
         {n, ""} <- Integer.parse(String.trim(to_string(value))),
         true <- n in 0..100 do
      {:ok, n}
    else
      _other -> {:error, %{"percent" => "must be a whole number from 0 to 100"}}
    end
  end

  defp tokens(value) do
    case ForgeCore.Usage.parse(value) do
      {:ok, tokens} -> {:ok, tokens}
      {:error, message} -> {:error, %{"tokens" => message}}
    end
  end

  defp models(value) when is_list(value), do: value |> Enum.join(",") |> models()

  defp models(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp models(_other), do: []

  # `HH:MM`, as a browser's time input says it; minutes since midnight.
  defp time_of_day(text) when is_binary(text) do
    case Regex.run(~r/\A([01]\d|2[0-3]):([0-5]\d)\z/, String.trim(text)) do
      [_, h, m] -> String.to_integer(h) * 60 + String.to_integer(m)
      nil -> :error
    end
  end

  defp time_of_day(_other), do: :error

  defp clock(minutes),
    do:
      :io_lib.format("~2..0B:~2..0B", [div(minutes, 60), rem(minutes, 60)])
      |> IO.iodata_to_binary()

  defp date(text) when is_binary(text) do
    case Date.from_iso8601(String.trim(text)) do
      {:ok, date} -> date
      {:error, _reason} -> :error
    end
  end

  defp date(_other), do: :error

  @doc """
  Whether the condition holds for these facts. Days and hours are read in UTC from `:now`.

  Boundaries: hours include the start and not the end, and an end before the start crosses midnight;
  dates include both ends; *resets within* includes the limit; *above* and *below* are strict.
  """
  @spec holds?(t(), map()) :: boolean()
  def holds?(%{"kind" => "always"}, _facts), do: true

  def holds?(%{"kind" => "days", "days" => days}, %{now: now}),
    do: Date.day_of_week(DateTime.to_date(now)) in days

  def holds?(%{"kind" => "hours", "from" => from, "to" => to}, %{now: now}) do
    minute = now.hour * 60 + now.minute
    {from, to} = {time_of_day(from), time_of_day(to)}
    if from < to, do: minute >= from and minute < to, else: minute >= from or minute < to
  end

  def holds?(%{"kind" => "dates", "from" => from, "to" => to}, %{now: now}) do
    today = DateTime.to_date(now)

    Date.compare(today, Date.from_iso8601!(from)) != :lt and
      Date.compare(today, Date.from_iso8601!(to)) != :gt
  end

  def holds?(%{"kind" => "resets_within", "window" => window, "seconds" => seconds}, facts) do
    case facts |> Map.get(:windows, %{}) |> Map.get(window) do
      %{resets_at: %DateTime{} = at} ->
        DateTime.compare(at, facts.now) == :gt and DateTime.diff(at, facts.now) <= seconds

      _unknown ->
        false
    end
  end

  def holds?(
        %{"kind" => "window_used", "window" => window, "op" => op, "percent" => percent},
        facts
      ) do
    case facts |> Map.get(:windows, %{}) |> Map.get(window) do
      %{utilization: u} when is_number(u) -> compare(op, Float.round(u * 100.0, 6), percent)
      _unknown -> false
    end
  end

  def holds?(%{"kind" => "used_today", "op" => op, "tokens" => tokens}, facts),
    do: compare(op, Map.get(facts, :used) || 0, tokens)

  def holds?(%{"kind" => "project", "op" => op, "project_ids" => ids}, facts),
    do: listed(op, Map.get(facts, :project_id) in ids)

  def holds?(%{"kind" => "chat_or_job", "is" => is}, facts),
    do: Map.get(facts, :chat?, false) == (is == "chat")

  # No model at all is in none of any list, so *one of* does not hold for it and *none of* does.
  def holds?(%{"kind" => "model", "op" => op, "models" => models}, facts) do
    model = Map.get(facts, :model)
    listed(op, model != nil and model in models)
  end

  defp compare("above", figure, limit), do: figure > limit
  defp compare("below", figure, limit), do: figure < limit

  defp listed("one_of", member?), do: member?
  defp listed("none_of", member?), do: not member?

  @doc """
  The condition as a phrase: `days Sat, Sun`, `weekly resets within 1d`. `project_names` maps a
  project id to its name; one the owner no longer reaches is *a project you are no longer in*.
  Names are text and are not escaped here: the template does that.
  """
  @spec sentence(t(), %{String.t() => String.t()}) :: String.t()
  def sentence(%{"kind" => "always"}, _names), do: "always"

  def sentence(%{"kind" => "days", "days" => days}, _names),
    do: "days " <> Enum.map_join(days, ", ", &Enum.at(@day_names, &1 - 1))

  def sentence(%{"kind" => "hours", "from" => from, "to" => to}, _names),
    do: "hours #{from}–#{to}"

  def sentence(%{"kind" => "dates", "from" => from, "to" => to}, _names),
    do: "dates #{short_date(from)} – #{short_date(to)}"

  def sentence(%{"kind" => "resets_within", "window" => window, "seconds" => seconds}, _names),
    do: "#{window_label(window)} resets within #{duration_text(seconds)}"

  def sentence(%{"kind" => "window_used", "window" => w, "op" => op, "percent" => p}, _names),
    do: "#{window_label(w)} used #{op} #{p}%"

  def sentence(%{"kind" => "used_today", "op" => op, "tokens" => tokens}, _names),
    do: "used today #{op} #{ForgeCore.Usage.format(tokens)}"

  def sentence(%{"kind" => "project", "op" => op, "project_ids" => ids}, names) do
    shown = Enum.map_join(ids, ", ", &Map.get(names, &1, "a project you are no longer in"))
    "project is #{of(op)} #{shown}"
  end

  def sentence(%{"kind" => "chat_or_job", "is" => is}, _names), do: "work is a #{is}"

  def sentence(%{"kind" => "model", "op" => op, "models" => models}, _names),
    do: "model is #{of(op)} #{Enum.join(models, ", ")}"

  defp of("one_of"), do: "one of"
  defp of("none_of"), do: "none of"

  defp window_label(window), do: @windows |> List.keyfind!(window, 0) |> elem(1)

  defp short_date(iso), do: iso |> Date.from_iso8601!() |> Calendar.strftime("%-d %b")

  @doc "A span of seconds as it is typed: the largest of `d`, `h` and `m` that divides it."
  @spec duration_text(pos_integer()) :: String.t()
  def duration_text(seconds) when rem(seconds, 86_400) == 0, do: "#{div(seconds, 86_400)}d"
  def duration_text(seconds) when rem(seconds, 3_600) == 0, do: "#{div(seconds, 3_600)}h"
  def duration_text(seconds), do: "#{div(seconds, 60)}m"

  @doc """
  The form's fields for a stored condition, so that an editor opens on what was saved: the inverse
  of `parse/2` for the fields the kind reads.
  """
  @spec to_params(t()) :: map()
  def to_params(%{"kind" => kind} = c), do: Map.merge(%{"kind" => kind}, fields(kind, c))

  defp fields("always", _c), do: %{}
  defp fields("days", c), do: %{"days" => Enum.map(c["days"], &Integer.to_string/1)}
  defp fields("hours", c), do: %{"from" => c["from"], "to" => c["to"]}
  defp fields("dates", c), do: %{"date_from" => c["from"], "date_to" => c["to"]}

  defp fields("resets_within", c),
    do: %{"window" => c["window"], "within" => duration_text(c["seconds"])}

  defp fields("window_used", c),
    do: %{"window" => c["window"], "op" => c["op"], "percent" => Integer.to_string(c["percent"])}

  defp fields("used_today", c),
    do: %{"op" => c["op"], "tokens" => ForgeCore.Usage.format(c["tokens"])}

  defp fields("project", c), do: %{"project_op" => c["op"], "projects" => c["project_ids"]}
  defp fields("chat_or_job", c), do: %{"is" => c["is"]}

  defp fields("model", c), do: %{"model_op" => c["op"], "models" => Enum.join(c["models"], ", ")}
end
