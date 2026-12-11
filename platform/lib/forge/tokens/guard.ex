defmodule Forge.Tokens.Guard do
  @moduledoc """
  The one place a token's area and reach are answered (`docs/design/tokens.md` § The one guard).

  The JSON API, MCP, git and `Forge.Operator` all ask it, so a route and the operation behind it
  cannot disagree. **Nothing here is cached**: every reach question reads the owner's memberships
  and the chosen projects and tickets from the database, so a member removed from a project, or a
  suspended person, loses a token at the next question.

  A *need* is `{area, :read | :write}`, `:baseline` (every token has it), `:register_projects` or
  `:job` (only a job's token holds it: what `request_access` needs).

  **A job's token is answered here too** (`docs/design/tokens.md` § A job's access). With no grant it
  holds the read of every area its own project offers and no write; with one it holds what the grant
  says, **checked through its granter on every use** (`person_id/1`) as a person's token is checked
  through its owner — so the guard raises for a job's token that reached it without
  `Forge.Grants.load/1`, rather than answer as though it had no grant. A command's token holds
  nothing here: it never opens MCP or the API.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.Access
  alias Forge.Git.Token
  alias Forge.Projects
  alias Forge.Projects.{Member, Project}
  alias Forge.Repo
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.{Areas, ChosenProject, ChosenTicket}

  @type need :: Areas.need() | :baseline | :register_projects | :job
  @type capability :: Access.capability()
  @type target :: Project.t() | Ticket.t()

  @doc "A need in words: `tickets: write`, `register projects`."
  @spec words(need()) :: String.t()
  def words(:register_projects), do: "register projects"
  def words(:job), do: "a job's token"
  def words(:baseline), do: "nothing"
  def words({_area, _level} = need), do: Areas.words(need)

  @doc """
  Whether the token holds `need` in its areas. Pure, and asked **before anything is looked up**, so
  a refusal says nothing about whether what was asked for exists.
  """
  @spec area(Token.t(), need()) :: :ok | {:error, {:forbidden, need()}}
  def area(%Token{job_id: job_id} = token, need) when is_binary(job_id), do: job_area(token, need)
  def area(%Token{}, :job), do: {:error, {:forbidden, :job}}
  def area(%Token{}, :baseline), do: :ok

  def area(
        %Token{register_projects: true, owner_id: owner_id, reach: :every_project},
        :register_projects
      )
      when is_binary(owner_id),
      do: :ok

  def area(%Token{}, :register_projects), do: {:error, {:forbidden, :register_projects}}

  def area(%Token{areas: areas}, {_area, _level} = need) do
    if Areas.allows?(areas, need), do: :ok, else: {:error, {:forbidden, need}}
  end

  defp job_area(token, need) do
    cond do
      command?(token) -> {:error, {:forbidden, need}}
      need in [:baseline, :job] -> :ok
      need == :register_projects -> {:error, {:forbidden, need}}
      Areas.allows?(job_areas(token), need) -> :ok
      true -> {:error, {:forbidden, need}}
    end
  end

  @doc """
  The areas a job's token holds now: every area read and no write before anyone grants it more,
  the grant's areas once one is in force (`docs/design/tokens.md` § A job's access).
  """
  @spec job_areas(Token.t()) :: Areas.t()
  def job_areas(token) do
    case grant!(token) do
      nil -> Areas.all(:read)
      grant -> grant.areas
    end
  end

  defp command?(token), do: job!(token).kind == :command

  defp job!(%Token{job: %Forge.Jobs.Job{} = job}), do: job

  defp job!(%Token{}),
    do:
      raise(
        ArgumentError,
        "a job's token reached the guard without its job loaded (Forge.Grants.load/1)"
      )

  defp grant!(%Token{grant: :unloaded}),
    do:
      raise(
        ArgumentError,
        "a job's token reached the guard without its grant loaded (Forge.Grants.load/1)"
      )

  defp grant!(%Token{grant: grant}), do: grant

  @doc """
  The person a token acts as, or nil: a person's token is its owner; a job's is **the person who
  granted it access**, when one did; a project's is nobody. Whether that person is still active and
  still a member is asked wherever the answer is used (`projects/1`, `capability/3`).
  """
  @spec person_id(Token.t()) :: String.t() | nil
  def person_id(%Token{owner_id: owner_id}) when is_binary(owner_id), do: owner_id

  def person_id(%Token{job_id: job_id} = token) when is_binary(job_id) do
    case grant!(token) do
      %{granter_id: granter_id} -> granter_id
      nil -> nil
    end
  end

  def person_id(%Token{}), do: nil

  ## Reach

  @doc """
  The projects the token reaches, by name. A person's token reaches the projects the person is a
  member of now (an account that is not active is a member of none), narrowed to the chosen ones; a
  project's reaches its own; a ticket token reaches the projects of its tickets.
  """
  @spec projects(Token.t()) :: [Project.t()]
  def projects(%Token{job_id: job_id} = token) when is_binary(job_id), do: job_projects(token)

  def projects(%Token{owner_id: nil, reach: :project, project_id: id}),
    do: Repo.all(from p in Project, where: p.id == ^id)

  def projects(%Token{owner_id: nil, reach: :tickets} = token),
    do: Repo.all(from p in Project, where: p.id in ^ticket_project_ids(token), order_by: p.name)

  def projects(%Token{owner_id: owner_id} = token) when is_binary(owner_id) do
    members = member_projects(owner_id)

    case token.reach do
      :every_project -> members
      :projects -> Enum.filter(members, &(&1.id in chosen_project_ids(token)))
      :tickets -> Enum.filter(members, &(&1.id in ticket_project_ids(token)))
      :project -> []
    end
  end

  # A job's own project, with no grant; with one, the grant's reach among the projects its granter
  # is a member of now — so the granter leaving the job's own project takes its reads there too,
  # until someone changes or withdraws the grant (`docs/design/tokens.md` § A job's access).
  # The `command?/1` short-circuit is an equivalent mutant: a command's token has no grant, so
  # without it the command would reach only its own project, which is what its git door already
  # allows it; `area/2` refuses it everywhere else.
  defp job_projects(token) do
    if command?(token), do: [], else: job_projects_of(token, grant!(token))
  end

  defp job_projects_of(token, nil),
    do: Repo.all(from(p in Project, where: p.id == ^token.project_id))

  defp job_projects_of(token, grant), do: granted_projects(token, grant)

  defp granted_projects(token, grant) do
    members = member_projects(grant.granter_id)

    case grant.reach do
      :every_project ->
        members

      :project ->
        Enum.filter(members, &(&1.id == token.project_id))

      :projects ->
        ids = Enum.map(grant.grant_projects, & &1.project_id)
        Enum.filter(members, &(&1.id in ids))
    end
  end

  @doc "Whether the token reaches `project` at all (the baseline's question)."
  @spec project?(Token.t(), Project.t() | String.t()) :: boolean()
  def project?(token, %Project{id: id}), do: project?(token, id)
  def project?(token, id) when is_binary(id), do: Enum.any?(projects(token), &(&1.id == id))

  @doc "Whether the token reaches `project` as a whole: a ticket token does not."
  @spec whole_project?(Token.t(), Project.t() | String.t()) :: boolean()
  def whole_project?(%Token{reach: :tickets}, _project), do: false
  def whole_project?(token, project), do: project?(token, project)

  @doc """
  Whether the token reaches `ticket`: any ticket of a project it reaches as a whole, and for a ticket
  token only the tickets it names — a done or cancelled one included.
  """
  @spec ticket?(Token.t(), Ticket.t()) :: boolean()
  def ticket?(%Token{reach: :tickets} = token, %Ticket{id: id, project_id: project_id}),
    do: id in chosen_ticket_ids(token) and project?(token, project_id)

  def ticket?(token, %Ticket{project_id: project_id}), do: project?(token, project_id)

  @doc "The ids of the tickets a ticket token names; none for any other reach."
  @spec chosen_ticket_ids(Token.t()) :: [String.t()]
  def chosen_ticket_ids(%Token{id: id, reach: :tickets}),
    do: Repo.all(from c in ChosenTicket, where: c.token_id == ^id, select: c.ticket_id)

  def chosen_ticket_ids(%Token{}), do: []

  defp chosen_project_ids(%Token{id: id}),
    do:
      Repo.all(
        from c in ChosenProject,
          where: c.token_id == ^id and not is_nil(c.project_id),
          select: c.project_id
      )

  defp ticket_project_ids(%Token{} = token) do
    ids = chosen_ticket_ids(token)
    Repo.all(from t in Ticket, where: t.id in ^ids, distinct: true, select: t.project_id)
  end

  defp member_projects(owner_id) do
    Repo.all(
      from p in Project,
        join: m in Member,
        on: m.project_id == p.id,
        join: u in Forge.Accounts.User,
        on: u.id == m.user_id,
        where: m.user_id == ^owner_id and not is_nil(u.approved_at) and is_nil(u.suspended_at),
        order_by: p.name
    )
  end

  ## The three together

  @doc """
  The whole question, in the order that leaks nothing: the area (`{:error, {:forbidden, need}}`),
  then the reach (`{:error, :not_found}`, as for a thing that does not exist), then the
  `capability` — for a person's token the person's own role in the project, so the token is never
  more than the person, and for a project's `:use` and never `:manage`.

  `target` is a project (a project-wide thing: it must be reached as a whole) or a ticket.
  """
  @spec permit(Token.t(), target(), need(), capability()) ::
          :ok | {:error, {:forbidden, need()} | :forbidden | :not_found}
  def permit(%Token{} = token, target, need, capability) do
    with :ok <- area(token, need),
         :ok <- reach(token, target) do
      capability(token, project_id(target), capability)
    end
  end

  @doc "Just the reach of `permit/4`: `:ok` or `{:error, :not_found}`."
  @spec reach(Token.t(), target()) :: :ok | {:error, :not_found}
  def reach(%Token{} = token, %Project{} = project),
    do: if(whole_project?(token, project), do: :ok, else: {:error, :not_found})

  def reach(%Token{} = token, %Ticket{} = ticket),
    do: if(ticket?(token, ticket), do: :ok, else: {:error, :not_found})

  defp project_id(%Project{id: id}), do: id
  defp project_id(%Ticket{project_id: id}), do: id

  # A job's token with no grant holds `:use` on its own project, as a project's does, and its areas
  # are all reads; with a grant it is the granter's own role, so it is never more than the person
  # (a command's never gets here: `area/2` refuses it first).
  defp capability(%Token{job_id: job_id} = token, project_id, capability)
       when is_binary(job_id) do
    case grant!(token) do
      nil ->
        if capability == :use, do: :ok, else: {:error, :forbidden}

      %{granter_id: granter_id} ->
        person_capability(granter_id, project_id, capability)
    end
  end

  defp capability(%Token{owner_id: nil}, _project_id, capability),
    do: if(capability == :use, do: :ok, else: {:error, :forbidden})

  defp capability(%Token{owner_id: owner_id}, project_id, capability),
    do: person_capability(owner_id, project_id, capability)

  defp person_capability(person_id, project_id, capability) do
    case role(person_id, project_id) do
      nil -> {:error, :not_found}
      role -> if capability in Access.capabilities(role), do: :ok, else: {:error, :forbidden}
    end
  end

  defp role(owner_id, project_id) do
    Projects.role(%Project{id: project_id}, %Forge.Accounts.User{id: owner_id})
  end

  ## Git

  @doc """
  The git access the token has **in `project`**: what it was issued with, never beyond the person.
  A person's *admin* is *developer* where they are not a project admin, a person's *branch*
  token — made for one ticket — is a reader in every other project it reaches, and a ticket token
  (reach: tickets) is a reader or has none.
  """
  @spec git_access(Token.t(), Project.t()) :: :none | :reader | :branch | :developer | :admin
  # **A ticket token's git is read-only** (`docs/design/tokens.md` § Git): *reader* where it was
  # issued with any git at all, and the changeset refuses to issue one with more. Hiding refs holds
  # a read, but `receive-pack` completes a pack against any object the repository holds, hidden
  # branches included, so no check made after it can say a push reaches nothing it should not.
  # A job's token: its own branch is a floor (the row's access in its own project), and a grant's git
  # is added on top where the grant reaches the project, through its granter.
  def git_access(%Token{job_id: job_id} = token, %Project{} = project) when is_binary(job_id) do
    floor = if token.project_id == project.id, do: token.git_access, else: :none
    higher(floor, granted_git(token, project))
  end

  def git_access(%Token{reach: :tickets, git_access: :none}, _project), do: :none
  def git_access(%Token{reach: :tickets}, _project), do: :reader
  def git_access(%Token{owner_id: nil, git_access: access}, _project), do: access

  def git_access(%Token{git_access: :admin, owner_id: owner_id}, %Project{id: project_id}),
    do: if(role(owner_id, project_id) == :admin, do: :admin, else: :developer)

  def git_access(%Token{git_access: :branch, ticket_id: ticket_id}, %Project{id: project_id}) do
    in_project? =
      is_binary(ticket_id) and
        Repo.exists?(from t in Ticket, where: t.id == ^ticket_id and t.project_id == ^project_id)

    if in_project?, do: :branch, else: :reader
  end

  def git_access(%Token{git_access: access}, _project), do: access

  @git_order [:none, :reader, :branch, :developer, :admin]

  defp higher(a, b), do: Enum.max_by([a, b], &Enum.find_index(@git_order, fn x -> x == &1 end))

  # What a grant's git comes to in `project`: nothing unless the grant reaches it, *admin* only where
  # the granter is a project admin there (else *developer*), *branch* only for a ticket of the
  # project (else a reader), and never more than the granter's own role (`:none` for a non-member
  # is `projects/1`'s: the project is not reached).
  defp granted_git(token, %Project{id: project_id}) do
    with %{git_access: access} = grant when access != :none <- grant!(token),
         true <- Enum.any?(job_projects(token), &(&1.id == project_id)) do
      granted_git_level(access, grant, project_id)
    else
      _none -> :none
    end
  end

  defp granted_git_level(:admin, grant, project_id),
    do: if(role(grant.granter_id, project_id) == :admin, do: :admin, else: :developer)

  defp granted_git_level(:branch, grant, project_id),
    do: if(branch_ticket_in?(grant, project_id), do: :branch, else: :reader)

  defp granted_git_level(other, _grant, _project_id), do: other

  defp branch_ticket_in?(%{git_ticket_id: ticket_id}, project_id) when is_binary(ticket_id),
    do: Repo.exists?(from(t in Ticket, where: t.id == ^ticket_id and t.project_id == ^project_id))

  defp branch_ticket_in?(_grant, _project_id), do: false
end
