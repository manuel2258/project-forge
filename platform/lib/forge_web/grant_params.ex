defmodule ForgeWeb.GrantParams do
  @moduledoc """
  The grant sheet's form, read and drawn (`docs/design/ui.md` § Access › The grant sheet): the
  params it sends into what `Forge.Grants.grant/4` takes, and the form it opens with, from what the
  job asked, from the grant it holds, or from what every job holds.

  **What the page offers is what the person may choose, and anything else is refused, not
  ignored**: a project that is not one of the decider's, a ticket that is not open and in their
  reach, an area level the area does not have, a key the form does not carry. The guard that
  matters is `Forge.Grants.validate/3`'s, which asks the same of the person as they are now; this
  is what they are told before it asks.

  Pure. A name a job wrote is text here and nowhere resolved against a project the decider is not
  in: such a name is *unreachable*, drawn by the name as written, in the same words whether the
  project exists or not.
  """

  alias Forge.Grants.{Grant, Request}
  alias Forge.Tokens.Areas
  alias ForgeWeb.TokenParams

  @git ~w(none reader branch developer admin)
  @keys ~w(job request nonce reach projects areas git ticket)

  @type ctx :: %{projects: [map()], tickets: [map()]}

  @doc "What every job holds before a grant: its own project, every area read, git nothing."
  @spec fresh() :: map()
  def fresh do
    %{
      "reach" => "project",
      "projects" => [],
      # What every job holds: every area read, and Decisions — which has no *read* — none.
      "areas" =>
        Map.new(Areas.areas(), fn area ->
          {to_string(area), to_string(Areas.level(Areas.all(:read), area))}
        end),
      "git" => "none",
      "ticket" => ""
    }
  end

  @doc "The form as it should be drawn from what was sent: the fresh form, overlaid by `params`."
  @spec draw(map()) :: map()
  def draw(params) when is_map(params) do
    fresh = fresh()

    fresh
    |> Map.merge(Map.take(params, ["reach", "projects", "areas", "git", "ticket"]))
    |> Map.update!("areas", fn areas ->
      Map.merge(fresh["areas"], if(is_map(areas), do: areas, else: %{}))
    end)
    |> Map.update!("projects", fn
      projects when is_list(projects) -> projects
      _other -> []
    end)
  end

  @doc "The form opened from a request: what the job asked, as far as the decider can grant it."
  @spec from_request(Request.t(), ctx()) :: map()
  def from_request(%Request{} = request, %{projects: projects, tickets: tickets}) do
    chosen = for p <- projects, p.name in request.projects, do: p.id

    ticket =
      Enum.find_value(tickets, "", fn t ->
        if request.git_access == :branch and t.name == request.git_ticket, do: t.id
      end)

    %{
      "reach" => asked_reach(request.reach),
      "projects" => chosen,
      "areas" =>
        Map.new(Areas.areas(), fn area ->
          {to_string(area), to_string(Areas.level(Forge.Grants.asked_areas(request), area))}
        end),
      "git" => to_string(request.git_access),
      "ticket" => ticket
    }
  end

  # A request for tickets is granted as projects or not at all (`tokens.md` § A job's access): the
  # sheet starts it on the job's own project and says what it asked in words.
  defp asked_reach(:tickets), do: "project"
  defp asked_reach(reach), do: to_string(reach)

  @doc "The form opened from the grant in force: what the person would change."
  @spec from_grant(Grant.t()) :: map()
  def from_grant(%Grant{} = grant) do
    %{
      "reach" => to_string(grant.reach),
      "projects" => Enum.map(grant.grant_projects, & &1.project_id),
      "areas" =>
        Map.new(Areas.areas(), fn area ->
          {to_string(area), to_string(Areas.level(grant.areas, area))}
        end),
      "git" => to_string(grant.git_access),
      "ticket" => grant.git_ticket_id || ""
    }
  end

  @doc """
  The names a request asked for that the decider is not in, as the job wrote them: drawn unchecked
  and disabled, *you cannot grant this*, in the same words whether the project exists or not.
  """
  @spec unreachable(Request.t() | nil, ctx()) :: [String.t()]
  def unreachable(nil, _ctx), do: []

  def unreachable(%Request{projects: names}, %{projects: projects}) do
    mine = MapSet.new(projects, & &1.name)
    Enum.reject(names, &MapSet.member?(mine, &1))
  end

  @doc """
  The rows the person has moved away from the request: `%{reach: words | nil, areas: %{area =>
  words}, git: words | nil}`, each *asked: `<level>`*. Empty maps and nils for a sheet opened from
  anything else.
  """
  @spec marks(map(), Request.t() | nil, ctx()) :: %{
          reach: String.t() | nil,
          areas: %{String.t() => String.t()},
          git: String.t() | nil
        }
  def marks(_form, nil, _ctx), do: %{reach: nil, areas: %{}, git: nil}

  def marks(form, %Request{} = request, ctx) do
    asked = from_request(request, ctx)

    %{
      reach: if(form["reach"] != asked["reach"], do: "asked: #{reach_word(asked["reach"])}"),
      areas:
        for(
          {area, level} <- asked["areas"],
          form["areas"][area] != level,
          into: %{},
          do: {area, "asked: #{level}"}
        ),
      git: if(form["git"] != asked["git"], do: "asked: #{git_word(asked["git"])}")
    }
  end

  defp reach_word("project"), do: "its project"
  defp reach_word("projects"), do: "chosen projects"
  defp reach_word("every_project"), do: "every project"

  defp git_word("none"), do: "nothing beyond its own branch"
  defp git_word("reader"), do: "read every branch"
  defp git_word("branch"), do: "write one ticket's branch"
  defp git_word("developer"), do: "push any open ticket's branch"
  defp git_word("admin"), do: "also push main"

  @doc """
  Reads the form into what `Forge.Grants.grant/4` takes, or says what is wrong in the words the
  sheet draws. `ctx` is the decider's own projects (each with `id`) and the open tickets of them
  (each with `id`).
  """
  @spec parse(map(), ctx()) :: {:ok, map()} | {:error, String.t()}
  def parse(params, ctx) when is_map(params) do
    with :ok <- known_keys(params),
         {:ok, reach, projects} <- reach(params, ctx),
         {:ok, levels} <- TokenParams.parse_areas(params["areas"]),
         {:ok, git} <- git(params["git"]),
         {:ok, ticket} <- ticket(git, params, ctx) do
      {:ok,
       %{
         reach: reach,
         projects: projects,
         areas: Areas.build(levels),
         git: git,
         git_ticket_id: ticket
       }}
    end
  end

  def parse(_params, _ctx), do: {:error, "That did not work."}

  defp known_keys(params) do
    case Enum.find(Map.keys(params), &(&1 not in @keys)) do
      nil -> :ok
      key -> {:error, "That form has no #{inspect(key)}."}
    end
  end

  defp reach(params, %{projects: offered}) do
    case params["reach"] do
      "project" ->
        {:ok, :project, []}

      "every_project" ->
        {:ok, :every_project, []}

      "projects" ->
        chosen_projects(params["projects"], offered)

      _other ->
        {:error, "Choose what it reaches."}
    end
  end

  defp chosen_projects(ids, offered) when is_list(ids) and ids != [] do
    cond do
      not Enum.all?(ids, &is_binary/1) ->
        {:error, "Choose at least one project."}

      Enum.all?(ids, fn id -> Enum.any?(offered, &(&1.id == id)) end) ->
        {:ok, :projects, Enum.uniq(ids)}

      true ->
        {:error, "Choose among your own projects."}
    end
  end

  defp chosen_projects(_ids, _offered), do: {:error, "Choose at least one project."}

  defp git(value) when value in @git, do: {:ok, String.to_existing_atom(value)}
  defp git(_other), do: {:error, "Choose what it may do in git."}

  defp ticket(:branch, params, %{tickets: tickets}) do
    id = params["ticket"]

    if is_binary(id) and Enum.any?(tickets, &(&1.id == id)),
      do: {:ok, id},
      else: {:error, "Choose the ticket whose branch it may write."}
  end

  defp ticket(_git, _params, _ctx), do: {:ok, nil}

  @doc "What a refusal of `Forge.Grants` or `Forge.Operator` says in the sheet."
  @spec message(term()) :: String.t()
  def message({:not_grantable, problems}),
    do: "You may not grant " <> Enum.join(problems, "; ") <> ". Nothing was granted."

  def message(:decided), do: "Somebody decided this request first; nothing was sent."
  def message(:not_live), do: "The job has ended: there is nothing to grant."
  def message(:forbidden), do: "Only a member of the project can do that."
  def message(message) when is_binary(message), do: message
  def message(_reason), do: "That did not work."
end
