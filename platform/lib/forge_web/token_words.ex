defmodule ForgeWeb.TokenWords do
  @moduledoc """
  Every word a token's row and its issued band say (`docs/design/ui.md` § Project settings ›
  Tokens, `docs/design/tokens.md`), in one place, so that the form, the list and the band — and
  both pages that draw them — cannot come to say different things.

  Pure: nothing here reads the database. What a word needs from outside is in the `ctx` map:

  - `:member_ids` — a `MapSet` of the ids of the projects the viewer is a member of **now**, or
    `nil` where every project the token names is reachable (a project's own token);
  - `:project_names` — `%{project_id => name}` for every project a token's rows mention;
  - `:tickets` — `%{ticket_id => %{number: n, project_id: id}}` for a `branch` token's ticket;
  - `:default_branch` — the project's default branch on project settings, else `nil`;
  - `:viewer_id` — who is looking, so that *issued by you* can be said;
  - `:show_project` — whether a branch is named with its project (on You, where tokens span them).
  """

  alias Forge.Git.{Token, Tokens}
  alias Forge.Tokens.Areas
  alias ForgeWeb.Format

  @lapsing_days 3
  @gone "a project you are no longer in"

  @type ctx :: %{optional(atom()) => term()}

  @doc "The words for a project the viewer left, or that was deleted: it counts for nothing."
  @spec gone() :: String.t()
  def gone, do: @gone

  @doc "How many days before its end a token's expiry is in warning."
  @spec lapsing_days() :: pos_integer()
  def lapsing_days, do: @lapsing_days

  @doc """
  What a token may do, grouped by level and in the form's own words: *Write: tickets, pages ·
  Read: documents · Git: read every branch · Register projects*. A token that does nothing says
  *nothing*.
  """
  @spec capability(Token.t() | map(), ctx()) :: String.t()
  # Any map with `areas` and `git_access` is worded as a token is: a job's grant too, through
  # `ForgeWeb.AccessWords`, so that a grant and a token cannot come to say different things.
  def capability(%{areas: _areas, git_access: _access} = token, ctx) do
    held = Areas.held(token.areas)

    parts =
      for level <- [:write, :read],
          names = for({area, ^level} <- held, do: Areas.label(area)),
          names != [] do
        "#{String.capitalize(to_string(level))}: #{Enum.join(names, ", ")}"
      end

    git = if token.git_access == :none, do: [], else: ["Git: " <> git(token, ctx)]
    register = if Map.get(token, :register_projects), do: ["Register projects"], else: []

    case parts ++ git ++ register do
      [] -> "nothing"
      all -> Enum.join(all, " · ")
    end
  end

  @doc """
  What a token may do in git, in the one set of words the form, the list and the issued band
  share: *read every branch*, *write #1's branch*, *push any open ticket's branch*, *push any open
  ticket's branch and main*.
  """
  @spec git(map(), ctx()) :: String.t()
  def git(%{git_access: :none}, _ctx), do: "none"
  def git(%{git_access: :reader}, _ctx), do: "read every branch"

  def git(%{git_access: :branch} = token, ctx) do
    case Map.get(ctx[:tickets] || %{}, Map.get(token, :ticket_id)) do
      %{number: number} = ticket ->
        "write ##{number}'s branch" <> in_project(ticket, ctx)

      nil ->
        "write #{String.replace_prefix(Map.get(token, :ref) || "a branch", "refs/heads/", "")}"
    end
  end

  def git(%{git_access: :developer}, _ctx), do: "push any open ticket's branch"

  def git(%{git_access: :admin}, ctx),
    do: "push any open ticket's branch and #{ctx[:default_branch] || "the default branch"}"

  defp in_project(%{project_id: project_id}, %{show_project: true} = ctx) do
    case get_in(ctx, [:project_names, project_id]) do
      nil -> ""
      name -> " in " <> name
    end
  end

  defp in_project(_ticket, _ctx), do: ""

  @doc """
  What a token reaches: *every project*, the chosen projects by name, *#12, #14 in forge · #3 in
  sundive* for a ticket token, or the project's name for a project's token. A chosen project the
  viewer has left, or that is deleted, is *a project you are no longer in* and counts for nothing;
  when every one is gone the token *reaches nothing*.
  """
  @spec reach(Token.t(), ctx()) :: String.t()
  def reach(%Token{reach: :every_project}, _ctx), do: "every project"

  def reach(%Token{reach: :project, project_id: id}, ctx),
    do: get_in(ctx, [:project_names, id]) || @gone

  def reach(%Token{reach: :projects, chosen_projects: chosen}, ctx) do
    {here, gone} = Enum.split_with(chosen, &reachable?(&1.project_id, ctx))
    names = Enum.map(here, &get_in(ctx, [:project_names, &1.project_id]))
    gone = List.duplicate(@gone, length(gone))

    case names do
      [] -> Enum.join(["reaches nothing" | gone], " · ")
      _some -> Enum.join(names ++ gone, ", ")
    end
  end

  def reach(%Token{reach: :tickets, chosen_tickets: chosen}, ctx) do
    chosen
    |> Enum.map(& &1.ticket)
    |> Enum.reject(&is_nil/1)
    |> Enum.group_by(& &1.project_id)
    |> Enum.sort_by(fn {project_id, _tickets} -> name_of(project_id, ctx) end)
    |> Enum.map_join(" · ", fn {project_id, tickets} ->
      numbers = tickets |> Enum.map(& &1.number) |> Enum.sort() |> Enum.map_join(", ", &"##{&1}")
      "#{numbers} in #{name_of(project_id, ctx)}"
    end)
    |> case do
      "" -> "reaches nothing"
      words -> words
    end
  end

  defp name_of(project_id, ctx) do
    if reachable?(project_id, ctx),
      do: get_in(ctx, [:project_names, project_id]),
      else: @gone
  end

  defp reachable?(nil, _ctx), do: false

  defp reachable?(project_id, ctx) do
    is_binary(get_in(ctx, [:project_names, project_id])) and
      (is_nil(ctx[:member_ids]) or MapSet.member?(ctx[:member_ids], project_id))
  end

  @doc """
  When it ends, as `{kind, words}`: `{:never, "never expires"}`, `{:live, "in 5 days"}`,
  `{:spent, "revoked 2h ago"}` or `{:spent, "expired 3d ago"}`. A token a job holds ends in hours
  by design, so its end is `{:live, …}` and never a warning (`warn_expiry?/2`).
  """
  @spec expiry(Token.t(), DateTime.t()) :: {:never | :live | :spent, String.t()}
  def expiry(%Token{} = token, now) do
    case Tokens.state(token, now) do
      :revoked -> {:spent, "revoked " <> Format.ago_phrase(token.revoked_at, now)}
      :expired -> {:spent, "expired " <> Format.ago_phrase(token.expires_at, now)}
      :live when is_nil(token.expires_at) -> {:never, "never expires"}
      :live -> {:live, "in " <> left(token.expires_at, now)}
    end
  end

  # The time left, whole units: `5 days`, `3 hours`, `12 minutes`.
  defp left(at, now) do
    case DateTime.diff(at, now, :second) do
      s when s < 60 -> "under a minute"
      s when s < 3_600 -> counted(div(s, 60), "minute")
      s when s < 86_400 -> counted(div(s, 3_600), "hour")
      s -> counted(div(s, 86_400), "day")
    end
  end

  defp counted(1, unit), do: "1 #{unit}"
  defp counted(n, unit), do: "#{n} #{unit}s"

  @doc """
  Whether the expiry is in warning: a live token with no end (*never expires*), or one that ends
  within #{@lapsing_days} days. Not a job's token, which lasts hours by design.
  """
  @spec warn_expiry?(Token.t(), DateTime.t()) :: boolean()
  def warn_expiry?(%Token{job_id: job_id}, _now) when is_binary(job_id), do: false

  def warn_expiry?(%Token{} = token, now) do
    case expiry(token, now) do
      {:never, _words} -> true
      {:live, _words} -> DateTime.diff(token.expires_at, now, :second) < @lapsing_days * 86_400
      {:spent, _words} -> false
    end
  end

  @doc "When and through which door it was last used: *used 2h ago via mcp*, or *never used*."
  @spec last_used(Token.t(), DateTime.t()) :: String.t()
  def last_used(%Token{last_used_at: nil}, _now), do: "never used"

  def last_used(%Token{last_used_at: at, last_used_via: via}, now),
    do: "used #{Format.ago_phrase(at, now)} via #{via || "git"}"

  @doc """
  Who issued it: *issued by you*, an address, *issued on the host* for a person's token that no
  one issued on a page, *a job* for one an engine made. A project's token whose issuer is not
  recorded says nothing — it cannot tell the host from an account since gone.
  """
  @spec issuer(Token.t(), ctx()) :: String.t() | nil
  def issuer(%Token{job_id: job_id}, _ctx) when is_binary(job_id), do: "issued by a job"

  def issuer(%Token{issued_by_id: id}, %{viewer_id: id}) when is_binary(id), do: "issued by you"
  def issuer(%Token{issued_by: %{email: email}}, _ctx), do: "issued by " <> email
  def issuer(%Token{owner_id: owner_id}, _ctx) when is_binary(owner_id), do: "issued on the host"
  def issuer(%Token{}, _ctx), do: nil

  @doc """
  Everything a row says, drawn from a token with its `issued_by`, `chosen_projects: :project` and
  `chosen_tickets: :ticket` loaded.
  """
  @spec row(Token.t(), ctx(), DateTime.t()) :: map()
  def row(%Token{} = token, ctx, now) do
    {expiry_kind, expiry_words} = expiry(token, now)

    %{
      token: token,
      name: token.name || "a job's token",
      live: Tokens.state(token, now) == :live,
      held_by_job: is_binary(token.job_id),
      expiry: expiry_words,
      expiry_kind: expiry_kind,
      warn: warn_expiry?(token, now),
      reach: reach(token, ctx),
      capability: capability(token, ctx),
      last_used: last_used(token, now),
      issuer: issuer(token, ctx)
    }
  end

  @doc "The one line about an area a form draws under its name."
  @spec area_hint(Areas.area()) :: String.t()
  def area_hint(:tickets),
    do: "read tickets, their jobs and review; open, hold, stop, run again, cancel, take over"

  def area_hint(:decisions),
    do: "answer questions, approve or reject a step, move a ticket to any step"

  def area_hint(:documents),
    do: "read every document and version; write new versions, attach and withdraw files"

  def area_hint(:pages), do: "read a ticket's pages and their data; write keys"
  def area_hint(:builds), do: "look into and download kept copies; clear them"
  def area_hint(:milestones), do: "list; create, edit, close and order"

  def area_hint(:schedules),
    do: "list; dismiss an alert; switch one on or off where you administer"

  @doc """
  The five git choices, nothing that writes first, as `{value, words, detail}`. The last is named
  after the branch it reaches and carries why it is worth choosing on purpose; on You it also says
  that it applies only where the viewer is a project admin.
  """
  @spec git_choices(String.t() | nil, boolean()) :: [{String.t(), String.t(), String.t() | nil}]
  def git_choices(default_branch, person?) do
    branch = default_branch || "the default branch"

    admin =
      "The default branch is what every job builds on. It is fast-forward only, like the " <>
        "platform's own merge, and every credential a job holds is refused it." <>
        if(person?,
          do:
            " It applies only in projects where you are an administrator; in the others this " <>
              "token pushes any open ticket's branch.",
          else: ""
        )

    [
      {"none", "not use git", nil},
      {"reader", "read every branch", nil},
      {"branch", "write one ticket's branch", nil},
      {"developer", "push any open ticket's branch", nil},
      {"admin", "push any open ticket's branch and #{branch}", admin}
    ]
  end
end
