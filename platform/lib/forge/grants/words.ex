defmodule Forge.Grants.Words do
  @moduledoc """
  What a job holds in forge, in words, for the places that say it without a page: a job's manifest
  (`ForgeCore.Job.Spec`'s `access`) and a resumed run's account of how its request was decided.
  The screens' own wording is `ForgeWeb.AccessWords`, which is built on these.

  Pure apart from naming the job's project and the granter, which the caller passes in.
  """

  alias Forge.Grants.Grant
  alias Forge.Tokens.Areas

  @doc """
  The words for what a job holds, string keys, as the spec carries them: `reach`, `may`, `git` and
  `granted_by` (nil with no grant). `project` is the job's own project's name; `grant` has its
  granter and projects loaded (`Forge.Grants.in_force/1`).
  """
  @spec access(String.t(), Grant.t() | nil) :: %{String.t() => String.t() | nil}
  def access(project, nil),
    do: %{
      "reach" => "#{project}, its own project",
      "may" => may(Areas.all(:read)),
      "git" => "its own branch",
      "granted_by" => nil
    }

  def access(project, %Grant{} = grant),
    do: %{
      "reach" => reach(project, grant),
      "may" => may(grant.areas),
      "git" => git(grant),
      "granted_by" => grant.granter.email
    }

  @doc "What the job holds now in one line, for a run told how its request was decided."
  @spec held(String.t(), Grant.t() | nil) :: String.t()
  def held(project, grant) do
    access = access(project, grant)
    "reaches #{access["reach"]} · #{access["may"]} · git: #{access["git"]}"
  end

  @doc "What a grant reaches: *game, its own project*, the chosen projects, or *every project Ana is in*."
  @spec reach(String.t(), Grant.t()) :: String.t()
  def reach(project, %Grant{reach: :project}), do: "#{project}, its own project"

  def reach(_project, %Grant{reach: :projects} = grant) do
    case Forge.Grants.projects(grant) do
      [] -> "no project"
      projects -> Enum.map_join(projects, ", ", & &1.name)
    end
  end

  def reach(_project, %Grant{reach: :every_project, granter: granter}),
    do: "every project #{granter.email} is in"

  @doc "The areas held, grouped by level: *Write: documents · Read: tickets, pages*, or *nothing*."
  @spec may(Areas.t() | map() | nil) :: String.t()
  def may(areas) do
    held = Areas.held(areas)

    parts =
      for level <- [:write, :read],
          names = for({area, ^level} <- held, do: Areas.label(area)),
          names != [] do
        "#{String.capitalize(to_string(level))}: #{Enum.join(names, ", ")}"
      end

    if parts == [], do: "nothing", else: Enum.join(parts, " · ")
  end

  @doc "What a grant's git comes to, on top of the job's own branch."
  @spec git(Grant.t()) :: String.t()
  def git(%Grant{git_access: :none}), do: "its own branch"
  def git(%Grant{git_access: :reader}), do: "its own branch, and read every branch"

  def git(%Grant{git_access: :branch, git_ticket: %{number: number}}),
    do: "its own branch, and write ##{number}'s branch"

  def git(%Grant{git_access: :branch}), do: "its own branch, and write one ticket's branch"
  def git(%Grant{git_access: :developer}), do: "its own branch, and push any open ticket's branch"

  def git(%Grant{git_access: :admin}),
    do: "its own branch, and push any open ticket's branch and the default branch"

  @doc """
  What an `access.*` event says in Activity (`docs/design/ui.md` § Access), without who: the
  request with what it asks, the grant with what it covers and how it was decided, the refusal and
  the withdrawal. `reason` and `comment` are the agent's and the person's words, bounded by the
  caller (`bounded`) — they are text and nothing else, and the sentence never opens them.
  """
  @spec event(String.t(), map(), (String.t() -> String.t())) :: String.t()
  def event("access.requested", p, bounded) do
    replaced = if p["replaces"], do: " (replacing its earlier request)", else: ""

    "asked for access" <> replaced <> ": " <> asked(p) <> " · " <> bounded.(p["reason"] || "")
  end

  def event("access.granted", p, _bounded) do
    covers = p["covers"] || %{}

    how =
      case p["how"] do
        "as_asked" -> "as it asked"
        "changed" -> "changed from what it asked"
        _unasked -> "unasked"
      end

    replaced = if p["replaces"], do: ", replacing the earlier grant", else: ""

    "granted access (" <> how <> ")" <> replaced <> ": " <> covered(covers)
  end

  def event("access.refused", p, bounded) do
    case p["comment"] do
      comment when is_binary(comment) and comment != "" ->
        "refused the request: " <> bounded.(comment)

      _none ->
        "refused the request"
    end
  end

  def event("access.withdrawn", _p, _bounded), do: "withdrew the grant"

  # What the request names: the reach as the job wrote it, the areas held and the git it wants.
  defp asked(p) do
    reach =
      case p["reach"] do
        "projects" -> ["reach " <> Enum.join(p["projects"] || [], ", ")]
        "tickets" -> ["reach " <> Enum.join(p["tickets"] || [], ", ")]
        "every_project" -> ["reach every project"]
        _own -> []
      end

    Enum.join(reach ++ [may(Areas.build(p["areas"] || %{}))] ++ git_words(p["git"]), " · ")
  end

  defp covered(c) do
    reach =
      case c["reach"] do
        "projects" -> "#{length(c["projects"] || [])} chosen projects"
        "every_project" -> "every project the granter is in"
        _own -> "its own project"
      end

    Enum.join(
      ["reaches " <> reach, may(Areas.build(c["areas"] || %{}))] ++ git_words(c["git"]),
      " · "
    )
  end

  defp git_words(level) when level in [nil, "none"], do: []
  defp git_words("reader"), do: ["Git: read every branch"]
  defp git_words("branch"), do: ["Git: write one ticket's branch"]
  defp git_words("developer"), do: ["Git: push any open ticket's branch"]
  defp git_words("admin"), do: ["Git: push any open ticket's branch and the default branch"]
  defp git_words(_other), do: []
end
