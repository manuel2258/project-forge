defmodule ForgeWeb.TokenParams do
  @moduledoc """
  A token form's params, read into what `Forge.Git.Tokens.issue/2` takes (`docs/design/ui.md` §
  Project settings › Tokens, `docs/design/tokens.md`).

  One form serves two pages, and **what a page did not offer is refused, not ignored**: project
  settings offers no reach, no list of projects and no Register projects, so a request carrying
  any of them is a forged one; You offers a reach of *every project* or *chosen projects* — never
  tickets, which no form issues. Every choice is checked against what the page offered: an area
  level the area does not have, a project that is not the viewer's, a ticket that is not open and
  in reach, a day count outside 1 to 365.

  Pure. The guard that matters is `Forge.Git.Tokens.issue/2`'s, which checks the chosen projects
  against the issuer's memberships again; this is what a person is told before it asks.
  """

  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas

  @areas Areas.areas()
  @git ~w(none reader branch developer admin)

  @project_keys ~w(nonce name areas git ticket expiry days)
  @person_keys @project_keys ++ ~w(reach projects register)

  @type owner :: :person | :project
  @type ctx :: %{
          owner: owner(),
          projects: [map()],
          tickets: [map()]
        }

  @doc "A fresh form: it grants nothing — every area *none*, git *nothing*, Register off, 7 days."
  @spec fresh() :: map()
  def fresh do
    %{
      "name" => "",
      "reach" => "every_project",
      "projects" => [],
      "areas" => Map.new(@areas, &{to_string(&1), "none"}),
      "register" => "false",
      "git" => "none",
      "ticket" => "",
      "expiry" => "days",
      "days" => "7"
    }
  end

  @doc "The form as it should be drawn from what was sent: the fresh form, overlaid by `params`."
  @spec draw(map()) :: map()
  def draw(params) when is_map(params) do
    fresh = fresh()

    fresh
    |> Map.merge(Map.drop(params, ["nonce"]))
    |> Map.update!("areas", fn areas ->
      Map.merge(fresh["areas"], if(is_map(areas), do: areas, else: %{}))
    end)
    |> Map.update!("projects", fn
      projects when is_list(projects) -> projects
      _other -> []
    end)
  end

  @doc """
  Reads the form into issue options, or says what is wrong in the words the page draws.

  `ctx` is `%{owner: :person | :project, projects: [...], tickets: [...]}`: for a person, the
  projects they may choose (each with an `id`) and the open tickets their token could name (each
  with `id`, `branch` and `project_id`); for a project, its own open tickets.
  """
  @spec parse(map(), ctx()) :: {:ok, keyword()} | {:error, String.t()}
  def parse(params, %{owner: owner} = ctx) when is_map(params) do
    allowed = if owner == :person, do: @person_keys, else: @project_keys

    with :ok <- known_keys(params, allowed),
         {:ok, name} <- name(params),
         {:ok, days} <- days(params),
         {:ok, git} <- choice(params["git"], @git, "git access"),
         {:ok, areas} <- areas(params["areas"]),
         {:ok, reach} <- reach(params, ctx),
         {:ok, branch} <- branch(git, params, ctx, reach) do
      {:ok, [name: name, days: days, git: git, areas: areas] ++ reach_opts(reach) ++ branch}
    end
  end

  def parse(_params, _ctx), do: {:error, "That did not work."}

  defp known_keys(params, allowed) do
    case Enum.find(Map.keys(params), &(&1 not in allowed)) do
      nil -> :ok
      key -> {:error, "That form has no #{inspect(key)}."}
    end
  end

  defp name(params) do
    name = String.trim(to_str(params["name"]))

    cond do
      name == "" ->
        {:error, "Give the token a name; it is how you will recognise it later."}

      String.length(name) > Forge.Git.Token.name_max() ->
        {:error, "A name is at most #{Forge.Git.Token.name_max()} characters."}

      true ->
        {:ok, name}
    end
  end

  # The bound is `Tokens.issue/2`'s as well, with the same words, so dropping the check here
  # changes nothing a person can see: an equivalent mutant, kept so the page refuses before it
  # asks.
  defp days(%{"expiry" => "never"}), do: {:ok, :never}

  defp days(%{"expiry" => expiry}) when expiry not in [nil, "days"],
    do: {:error, "Choose how long it lasts."}

  defp days(params) do
    case Integer.parse(String.trim(to_str(params["days"]))) do
      {n, ""} when n >= 1 -> if n <= Tokens.max_days(), do: {:ok, n}, else: too_long()
      _other -> too_long()
    end
  end

  defp too_long, do: {:error, "Days must be a whole number from 1 to #{Tokens.max_days()}."}

  defp choice(value, allowed, what) do
    if value in allowed,
      do: {:ok, String.to_existing_atom(value)},
      else: {:error, "Choose the #{what}."}
  end

  @doc """
  The areas a form sent, each at a level it has, as `{:ok, %{area => level}}`, or the words for what
  is wrong. A grant's sheet (`ForgeWeb.GrantParams`) reads its areas with this one function, so a
  grant and a token cannot disagree about what a level is.
  """
  @spec parse_areas(map() | nil) :: {:ok, %{Areas.area() => atom()}} | {:error, String.t()}
  def parse_areas(sent), do: areas(sent)

  # Every area, at a level it has: Decisions is *none* or *write*, and an area the form did not
  # name is *none*. An area that is not one of the seven is a forged key.
  defp areas(nil), do: {:ok, Map.new(@areas, &{&1, :none})}

  defp areas(sent) when is_map(sent) do
    known = Map.new(@areas, &{to_string(&1), &1})

    with nil <- Enum.find(Map.keys(sent), &(not Map.has_key?(known, &1))),
         {:ok, levels} <- levels(sent, known) do
      {:ok, levels}
    else
      key when is_binary(key) -> {:error, "There is no area #{inspect(key)}."}
      {:error, _message} = error -> error
    end
  end

  defp areas(_other), do: {:error, "Choose what each area may do."}

  defp levels(sent, known) do
    Enum.reduce_while(known, {:ok, %{}}, fn {key, area}, {:ok, acc} ->
      level = Map.get(sent, key, "none")

      if level in Enum.map(Areas.levels(area), &to_string/1),
        do: {:cont, {:ok, Map.put(acc, area, String.to_existing_atom(level))}},
        else: {:halt, {:error, "Choose what #{Areas.label(area)} may do."}}
    end)
  end

  # What it reaches. A project's token reaches its project and is not a choice; a person's is
  # *every project* or chosen ones among the projects the page offered.
  defp reach(_params, %{owner: :project}), do: {:ok, :project}

  defp reach(params, %{owner: :person, projects: offered}) do
    case params["reach"] do
      "every_project" ->
        register(params, :every_project)

      "projects" ->
        chosen(params, offered)

      _other ->
        {:error, "Choose what it reaches."}
    end
  end

  defp chosen(params, offered) do
    ids = params["projects"]

    cond do
      not (is_list(ids) and Enum.all?(ids, &is_binary/1)) ->
        {:error, "Choose at least one project."}

      Enum.uniq(ids) == [] ->
        {:error, "Choose at least one project."}

      not Enum.all?(ids, fn id -> Enum.any?(offered, &(&1.id == id)) end) ->
        {:error, "Choose among your own projects."}

      params["register"] == "true" ->
        {:error, "Registering projects needs a token that reaches every project."}

      true ->
        {:ok, {:projects, Enum.uniq(ids)}}
    end
  end

  defp register(params, :every_project) do
    case params["register"] do
      "true" -> {:ok, {:every_project, true}}
      other when other in [nil, "false"] -> {:ok, {:every_project, false}}
      _other -> {:error, "Choose whether it may register projects."}
    end
  end

  defp reach_opts(:project), do: []

  defp reach_opts({:every_project, register}),
    do: [reach: :every_project, register_projects: register]

  defp reach_opts({:projects, ids}), do: [reach: :projects, projects: ids]

  # One ticket's branch: a ticket of those offered — open, and in a project the token reaches.
  defp branch(:branch, params, %{tickets: tickets}, reach) do
    in_reach =
      case reach do
        {:projects, ids} -> Enum.filter(tickets, &(&1.project_id in ids))
        _all -> tickets
      end

    case Enum.find(in_reach, &(&1.id == params["ticket"])) do
      nil ->
        {:error, "Choose the ticket whose branch this token may write."}

      ticket ->
        {:ok, [ticket_id: ticket.id, ref: "refs/heads/" <> ticket.branch]}
    end
  end

  defp branch(_git, _params, _ctx, _reach), do: {:ok, []}

  defp to_str(value) when is_binary(value), do: value
  defp to_str(_other), do: ""

  @doc """
  What a refusal from `Forge.Operator.issue_token/3` or `issue_own_token/2` says, in the page's
  words: a changeset's errors by field, the days bound, the two ways a chosen project or ticket
  was not the issuer's.
  """
  @spec message(term()) :: String.t()
  def message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  def message({:bad_days, max}), do: "Days must be a whole number from 1 to #{max}."
  def message(:project_not_yours), do: "Choose among your own projects."
  def message(:no_chosen_projects), do: "Choose at least one project."
  def message(:ticket_not_yours), do: "Choose a ticket of your own projects."
  def message(:forbidden), do: "Only an administrator can do that."
  def message(message) when is_binary(message), do: message
  def message(_reason), do: "That did not work."
end
