defmodule Forge.Grants do
  @moduledoc """
  What a job or conversation asks for beyond reading its own project, and what a person lends it
  (`docs/design/tokens.md` § A job's access).

  - A **request** is the agent's words: a reason and what it wants, as written. A job has at most
    one open request, and asking again replaces it. Names in it are never resolved for the job.
  - A **grant** is a person's authority, lent to one job: a reach, areas and git access. A job holds
    one grant in force at a time and a new one replaces it. It is **never copied into a token**: the
    guard (`Forge.Tokens.Guard`) checks it against its granter on every use, so a granter who loses
    a right takes it from the job at once.

  **Liveness is read from the job, not written at its end** (`live?/1`): a request is open, and a
  grant in force, only while the job is live — started and not finished, or for a conversation not
  closed or accepted (an idle one is live). Nothing has to remember to end a grant when a job
  ends, so no terminal path can forget.

  Every act here takes the job's row `FOR UPDATE`, so two grants of one request decide once.
  Authorisation of the *person* who decides is `Forge.Operator`'s; what is checked here is what a
  decider may *grant* (`validate/3`).
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.Accounts.User
  alias Forge.Events
  alias Forge.Grants.{Grant, GrantProject, Request}
  alias Forge.Jobs.Job
  alias Forge.Projects
  alias Forge.Projects.Project
  alias Forge.Repo
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.Areas

  @reason_max 2000
  @projects_max 20
  @name_max 100
  @tickets_max 50
  @comment_max 2000
  @git_levels [:none, :reader, :branch, :developer, :admin]
  @reaches [:project, :projects, :tickets, :every_project]

  @doc "The longest reason, and the longest comment, a person or an agent may write."
  @spec limits() :: %{atom() => pos_integer()}
  def limits,
    do: %{
      reason: @reason_max,
      comment: @comment_max,
      projects: @projects_max,
      name: @name_max,
      tickets: @tickets_max
    }

  ## Liveness

  @doc """
  Whether `job` can hold a request or a grant: an agent job or a conversation that has started and
  has not ended. A command is never live in this sense: it has no MCP.
  """
  @spec live?(Job.t()) :: boolean()
  def live?(%Job{kind: :command}), do: false
  def live?(%Job{started_at: nil}), do: false
  def live?(%Job{kind: :workflow, status: :finished}), do: false
  def live?(%Job{kind: :workflow}), do: true
  def live?(%Job{kind: :chat} = chat), do: not Forge.Conversations.ended?(chat)

  @doc "The words a job is named in where it acts: `implementing #2`, or `this chat`."
  @spec words(Job.t()) :: String.t()
  def words(%Job{kind: :chat}), do: "this chat"
  def words(%Job{state: state, attempt: attempt}), do: "#{state} ##{attempt}"

  ## Reading

  @doc "The job's open request, or nil: none once the job is not live."
  @spec open_request(Job.t() | String.t()) :: Request.t() | nil
  def open_request(%Job{} = job), do: if(live?(job), do: open_request(job.id))

  def open_request(job_id) when is_binary(job_id) do
    Repo.one(from(r in Request, where: r.job_id == ^job_id and r.status == :open))
  end

  @doc """
  The grant in force for `job`, with its projects and granter loaded, or nil: none once the job is
  not live.
  """
  @spec in_force(Job.t()) :: Grant.t() | nil
  def in_force(%Job{} = job), do: if(live?(job), do: in_force_row(job.id))

  defp in_force_row(job_id) do
    Repo.one(
      from g in Grant,
        where: g.job_id == ^job_id and is_nil(g.ended_at),
        preload: [:granter, :git_ticket, grant_projects: :project]
    )
  end

  @doc """
  The agent job or conversation `job_id` names, when `user` is a member of its project: what a
  person's press on a request or a grant resolves its job with. A command, a job of a project the
  person is not in and an id that is none are all `nil`, in one answer.

  **`withdrawing: true` also answers the person whose grant the job holds**, who may have left the
  project since and must still be able to take the grant back — and for that press alone: opening
  the sheet, granting and refusing need standing in the project, and a job read through this widening
  would show a former member what it asked and for which project.
  """
  @spec visible_job(term(), User.t(), keyword()) :: Job.t() | nil
  def visible_job(job_id, user, opts \\ [])

  def visible_job(job_id, %User{} = user, opts) when is_binary(job_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(job_id),
         %Job{kind: kind} = job when kind != :command <- Repo.get(Job, job_id),
         true <-
           Projects.member?(Projects.get!(job.project_id), user) or
             (Keyword.get(opts, :withdrawing, false) and granter?(job, user)) do
      job
    else
      _hidden -> nil
    end
  end

  def visible_job(_job_id, %User{}, _opts), do: nil

  defp granter?(%Job{} = job, %User{id: id}), do: match?(%Grant{granter_id: ^id}, in_force(job))

  @doc "The projects a grant that names them reaches."
  @spec projects(Grant.t()) :: [Project.t()]
  def projects(%Grant{grant_projects: projects}) when is_list(projects),
    do: projects |> Enum.map(& &1.project) |> Enum.sort_by(& &1.name)

  @doc """
  Loads a job's token with what the guard asks of it: its job, and the grant in force. **Every
  door calls this on every request** (`Forge.Git.Tokens`), which is what makes a grant checked on
  every use. A token of any other kind is returned as it is.
  """
  @spec load(Forge.Git.Token.t()) :: Forge.Git.Token.t()
  def load(%Forge.Git.Token{job_id: job_id} = token) when is_binary(job_id) do
    job = Repo.get!(Job, job_id)
    %{token | job: job, grant: in_force(job)}
  end

  def load(%Forge.Git.Token{} = token), do: token

  @doc """
  The request a run that is starting is told the outcome of: the newest one decided that **no run
  has been told of yet** (`told_run_id` is nil), and nil when there is none. Marked when a run is
  assigned (`mark_told/1`) and let go when that run is taken back with no report (`untell/2`), so
  what a person decided is told to the first run that is not taken back, however many are lost
  between the decision and it — and however the decision and the earlier run's own report were ordered, which
  a comparison of times could not say.
  """
  @spec decision_for_spec(Job.t()) :: Request.t() | nil
  def decision_for_spec(%Job{id: id}) do
    Repo.one(
      from r in Request,
        where: r.job_id == ^id and r.status in [:granted, :refused] and is_nil(r.told_run_id),
        order_by: [desc: r.decided_at, desc: r.inserted_at],
        limit: 1,
        preload: [:decided_by]
    )
  end

  @doc """
  Marks the decisions the job's open run was composed with as told to it: every request decided
  **at or before the run's start** (both are whole seconds) that no run has been told of. Called once
  the assignment has gone out (`Forge.Jobs.assign/2`), so a push that failed marks nothing. A
  decision made after the run started — of a request the run itself asked, or one open while the
  manifest was composed — is later than its start and is not marked, bar one made within the run's
  first second.
  """
  @spec mark_told(String.t()) :: :ok
  def mark_told(job_id) do
    run =
      Repo.one(
        from r in Forge.Jobs.Run,
          where: r.job_id == ^job_id and is_nil(r.finished_at),
          order_by: [desc: r.started_at, desc: r.inserted_at],
          limit: 1,
          select: {r.id, r.started_at}
      )

    with {run_id, started_at} <- run do
      Repo.update_all(
        from(q in Request,
          where:
            q.job_id == ^job_id and q.status in [:granted, :refused] and is_nil(q.told_run_id) and
              q.decided_at <= ^started_at
        ),
        set: [told_run_id: run_id]
      )
    end

    :ok
  end

  @doc """
  Lets go of what the job's open run was told, in the transaction that takes the run back with no
  report (`Forge.Jobs.Runs.close/5` with `release_extension: true`: its machine was lost or never
  reached, or it hibernated) or that a usage limit stopped (`Forge.Jobs.requeue_limited/4`). Whatever it read is not known to have reached an agent that went on, so
  the next run is told again, which is harmless where a decision lost is not.
  """
  @spec untell(Multi.t(), String.t()) :: Multi.t()
  def untell(multi, job_id) do
    Multi.update_all(
      multi,
      :untell,
      from(q in Request,
        join: r in Forge.Jobs.Run,
        on: r.id == q.told_run_id,
        where: q.job_id == ^job_id and is_nil(r.finished_at)
      ),
      set: [told_run_id: nil]
    )
  end

  ## Asking

  @doc """
  Records what a job asks for, replacing its open request. `attrs` is what the agent wrote, string
  keys: `reason`, `reach`, `projects`, `tickets`, `areas`, `git`, `git_ticket`. Bounds are held
  here, and a request over one is refused and never cut: `{:error, {:bad_request, detail}}`.
  Returns the request and the one it replaced, if any.
  """
  @spec request(Job.t(), map()) ::
          {:ok, Request.t(), Request.t() | nil}
          | {:error, {:bad_request, String.t()} | :not_live}
  def request(%Job{} = job, attrs) when is_map(attrs) do
    with {:ok, parsed} <- parse_request(attrs),
         {:ok, {request, replaced}} <- Repo.transact(fn -> insert_request(job.id, parsed) end) do
      {:ok, request, replaced}
    end
  end

  defp insert_request(job_id, parsed) do
    lock(job_id)
    job = Repo.get!(Job, job_id)

    if live?(job), do: {:ok, put_request(job, parsed)}, else: {:error, :not_live}
  end

  defp put_request(job, parsed) do
    replaced = open_request(job.id)
    if replaced, do: Repo.update!(Ecto.Changeset.change(replaced, status: :replaced))

    request = Repo.insert!(struct!(Request, Map.put(parsed, :job_id, job.id)))

    {:ok, _event} =
      Events.append("access.requested", {:job, job.id}, %{
        job_id: job.id,
        ticket_id: job.ticket_id,
        project_id: job.project_id,
        payload: %{
          "request_id" => request.id,
          "reason" => request.reason,
          "reach" => to_string(request.reach),
          "projects" => request.projects,
          "tickets" => request.tickets,
          "areas" => request.areas,
          "git" => to_string(request.git_access),
          "replaces" => replaced && replaced.id
        }
      })

    {request, replaced}
  end

  defp parse_request(attrs) do
    with {:ok, reason} <- reason(attrs["reason"]),
         {:ok, projects} <- names(attrs["projects"], "projects", @projects_max),
         {:ok, tickets} <- names(attrs["tickets"], "tickets", @tickets_max),
         {:ok, reach} <- reach(attrs["reach"], projects, tickets),
         {:ok, areas} <- areas(attrs["areas"]),
         {:ok, git} <- git(attrs["git"]),
         {:ok, git_ticket} <- name(attrs["git_ticket"], "git_ticket") do
      {:ok,
       %{
         reason: reason,
         reach: reach,
         projects: projects,
         tickets: tickets,
         areas: areas,
         git_access: git,
         git_ticket: git_ticket
       }}
    end
  end

  defp reason(reason) when is_binary(reason) do
    trimmed = String.trim(reason)

    cond do
      not String.valid?(reason) or String.contains?(reason, <<0>>) ->
        {:error, {:bad_request, "reason is not text"}}

      trimmed == "" ->
        {:error, {:bad_request, "reason is required: say why you need this"}}

      String.length(trimmed) > @reason_max ->
        {:error, {:bad_request, "reason is at most #{@reason_max} characters"}}

      true ->
        {:ok, trimmed}
    end
  end

  defp reason(_other), do: {:error, {:bad_request, "reason is required: say why you need this"}}

  defp names(nil, _key, _max), do: {:ok, []}

  defp names(list, key, max) when is_list(list) do
    cond do
      length(list) > max ->
        {:error, {:bad_request, "#{key} has at most #{max} names"}}

      Enum.all?(list, &is_binary/1) ->
        list |> Enum.map(&String.trim/1) |> Enum.uniq() |> check_names(key)

      true ->
        {:error, {:bad_request, "#{key} is a list of names"}}
    end
  end

  defp names(_other, key, _max), do: {:error, {:bad_request, "#{key} is a list of names"}}

  defp check_names(names, key) do
    cond do
      Enum.any?(names, &(&1 == "" or String.length(&1) > @name_max)) ->
        {:error, {:bad_request, "each of #{key} is a name of at most #{@name_max} characters"}}

      Enum.any?(names, &(not String.valid?(&1) or String.contains?(&1, <<0>>))) ->
        {:error, {:bad_request, "#{key} are not text"}}

      true ->
        {:ok, names}
    end
  end

  defp name(nil, _key), do: {:ok, nil}

  defp name(value, key) when is_binary(value) do
    case check_names([String.trim(value)], key) do
      {:ok, [name]} -> {:ok, name}
      error -> error
    end
  end

  defp name(_other, key), do: {:error, {:bad_request, "#{key} is a name"}}

  # What was asked for decides the reach: names of projects mean `projects`, names of tickets mean
  # `tickets`, and `every_project` is said so; nothing said is its own project.
  defp reach(nil, projects, tickets) do
    cond do
      tickets != [] -> {:ok, :tickets}
      projects != [] -> {:ok, :projects}
      true -> {:ok, :project}
    end
  end

  defp reach(reach, projects, tickets) when is_binary(reach) do
    case Enum.find(@reaches, &(Atom.to_string(&1) == reach)) do
      nil -> {:error, {:bad_request, "reach is one of #{Enum.join(@reaches, ", ")}"}}
      :projects when projects == [] -> {:error, {:bad_request, "reach projects names projects"}}
      :tickets when tickets == [] -> {:error, {:bad_request, "reach tickets names tickets"}}
      found -> {:ok, found}
    end
  end

  defp reach(_other, _projects, _tickets), do: {:error, {:bad_request, "reach is text"}}

  defp areas(nil), do: {:ok, %{}}

  defp areas(%{} = map) do
    known = Map.new(Areas.areas(), &{Atom.to_string(&1), &1})

    Enum.reduce_while(map, {:ok, %{}}, fn {key, level}, {:ok, acc} ->
      with {:ok, area} <- Map.fetch(known, key),
           true <- is_binary(level),
           {:ok, level} <- level_of(area, level) do
        {:cont, {:ok, Map.put(acc, key, Atom.to_string(level))}}
      else
        _bad ->
          {:halt,
           {:error,
            {:bad_request,
             "areas names each of #{Enum.join(Map.keys(known), ", ")} as none, read or write (decisions: none or write)"}}}
      end
    end)
  end

  defp areas(_other), do: {:error, {:bad_request, "areas is an object of area to level"}}

  defp level_of(area, level) do
    found = Enum.find(Areas.levels(area), &(Atom.to_string(&1) == level))
    if found, do: {:ok, found}, else: :error
  end

  defp git(nil), do: {:ok, :none}

  defp git(level) when is_binary(level) do
    case Enum.find(@git_levels, &(Atom.to_string(&1) == level)) do
      nil -> {:error, {:bad_request, "git is one of #{Enum.join(@git_levels, ", ")}"}}
      found -> {:ok, found}
    end
  end

  defp git(_other), do: {:error, {:bad_request, "git is text"}}

  ## Granting

  @doc """
  What `decider` may grant, checked against them as they are now: every project chosen is one
  they are a member of, a *branch* ticket is in a reach they hold, *admin* only where they are a
  project admin of something the grant reaches, and the job is live. `params` is
  `%{reach: :project | :projects | :every_project, projects: [id], areas: %Areas{}, git: level,
  git_ticket_id: id | nil}`. A refusal is `{:error, {:not_grantable, [words]}}` naming what they
  may not grant, and never says whether a project exists.
  """
  @spec validate(Job.t(), User.t(), map()) :: :ok | {:error, term()}
  def validate(%Job{} = job, %User{} = decider, params) do
    cond do
      not live?(job) ->
        {:error, :not_live}

      not User.active?(decider) ->
        {:error, {:not_grantable, ["anything: your account is not active"]}}

      true ->
        check_params(job, decider, params)
    end
  end

  defp check_params(job, decider, params) do
    mine = Projects.list(decider)
    mine_ids = MapSet.new(mine, & &1.id)

    reached =
      case params.reach do
        :project -> Enum.filter(mine, &(&1.id == job.project_id))
        :projects -> Enum.filter(mine, &(&1.id in params.projects))
        :every_project -> mine
      end

    problems =
      Enum.reject(
        [
          reach_problem(params, job, mine_ids),
          git_problem(params, reached, decider),
          ticket_problem(params, reached)
        ],
        &is_nil/1
      )

    if problems == [], do: :ok, else: {:error, {:not_grantable, problems}}
  end

  defp reach_problem(%{reach: :project}, job, mine_ids) do
    if job.project_id in mine_ids, do: nil, else: "the job's own project: you are not in it"
  end

  defp reach_problem(%{reach: :projects, projects: ids}, _job, mine_ids) do
    cond do
      ids == [] -> "any project: none was chosen"
      Enum.all?(ids, &(&1 in mine_ids)) -> nil
      true -> "a project you are not in"
    end
  end

  defp reach_problem(%{reach: :every_project}, _job, _mine_ids), do: nil

  defp git_problem(%{git: :admin}, reached, decider) do
    if Enum.any?(reached, &(Projects.role(&1, decider) == :admin)),
      do: nil,
      else: "git: also push main, which needs you to be an admin of a project it reaches"
  end

  defp git_problem(_params, _reached, _decider), do: nil

  defp ticket_problem(%{git: :branch, git_ticket_id: nil}, _reached),
    do: "git: write one ticket's branch, without a ticket"

  defp ticket_problem(%{git: :branch, git_ticket_id: id}, reached) do
    ids = Enum.map(reached, & &1.id)

    if Repo.exists?(from(t in Ticket, where: t.id == ^id and t.project_id in ^ids)),
      do: nil,
      else: "git: a ticket outside the projects it reaches"
  end

  defp ticket_problem(_params, _reached), do: nil

  @doc """
  Grants `job` what `params` says as `decider`: ends the grant in force (*replaced*), inserts the
  new one, and decides the job's open request, if any (**any grant made while a request is open
  decides it**). `how` is *as asked* when it is what the open request asked for, *changed* when
  it is not, *unasked* when there was no request. Options: `request_id`, the request the sheet was
  opened on, which must still be open.

  `{:ok, grant, request | nil, replaced | nil}`, `{:error, :decided}` for a request someone else
  decided first, or `validate/3`'s refusals.
  """
  @spec grant(Job.t(), User.t(), map(), keyword()) ::
          {:ok, Grant.t(), Request.t() | nil, Grant.t() | nil} | {:error, term()}
  def grant(%Job{} = job, %User{} = decider, params, opts \\ []) do
    Repo.transact(fn ->
      lock(job.id)
      job = Repo.get!(Job, job.id)

      with :ok <- validate(job, decider, params),
           {:ok, request} <- request_to_decide(job, Keyword.get(opts, :request_id)) do
        do_grant(job, decider, params, request)
      end
    end)
    |> case do
      {:ok, {grant, request, replaced}} -> {:ok, grant, request, replaced}
      {:error, _reason} = error -> error
    end
  end

  defp request_to_decide(job, nil), do: {:ok, open_request(job.id)}

  defp request_to_decide(job, request_id) do
    case open_request(job.id) do
      %Request{id: ^request_id} = request -> {:ok, request}
      _decided_or_replaced -> {:error, :decided}
    end
  end

  defp do_grant(job, decider, params, request) do
    now = DateTime.utc_now(:second)
    replaced = in_force_row(job.id)

    if replaced do
      Repo.update!(
        Ecto.Changeset.change(replaced,
          ended_at: now,
          ended_by_id: decider.id,
          end_reason: :replaced
        )
      )
    end

    how = how(request, params)

    grant =
      Repo.insert!(%Grant{
        job_id: job.id,
        granter_id: decider.id,
        request_id: request && request.id,
        how: how,
        reach: params.reach,
        areas: Map.from_struct(params.areas) |> then(&struct!(Areas, &1)),
        git_access: params.git,
        git_ticket_id: params[:git_ticket_id]
      })

    if params.reach == :projects do
      for id <- Enum.uniq(params.projects),
          do: Repo.insert!(%GrantProject{grant_id: grant.id, project_id: id})
    end

    request =
      if request do
        Repo.update!(
          Ecto.Changeset.change(request,
            status: :granted,
            decided_by_id: decider.id,
            decided_at: now
          )
        )
      end

    {:ok, _event} =
      Events.append("access.granted", {:user, decider.id}, %{
        job_id: job.id,
        ticket_id: job.ticket_id,
        project_id: job.project_id,
        payload: %{
          "grant_id" => grant.id,
          "request_id" => request && request.id,
          "how" => to_string(how),
          "covers" => covers(params),
          "replaces" => replaced && replaced.id
        }
      })

    {:ok, {in_force_row(job.id), request, replaced}}
  end

  # What a grant covers, in ids and words, for the event: never a secret, and enough for the
  # Activity line to say it.
  defp covers(params) do
    %{
      "reach" => to_string(params.reach),
      "projects" => if(params.reach == :projects, do: params.projects, else: []),
      "areas" =>
        Map.new(
          Areas.areas(),
          &{Atom.to_string(&1), Atom.to_string(Areas.level(params.areas, &1))}
        ),
      "git" => to_string(params.git),
      "git_ticket_id" => params[:git_ticket_id]
    }
  end

  defp how(nil, _params), do: :unasked

  defp how(%Request{} = request, params),
    do: if(as_asked?(request, params), do: :as_asked, else: :changed)

  @doc """
  Whether `params` is exactly what `request` asked for: the same reach (a request for tickets is
  never granted as asked: the sheet offers projects only), the same projects by name, areas and
  git.
  """
  @spec as_asked?(Request.t(), map()) :: boolean()
  def as_asked?(%Request{reach: :tickets}, _params), do: false

  def as_asked?(%Request{} = request, params) do
    names = Repo.all(from(p in Project, where: p.id in ^params.projects, select: p.name))

    request.reach == params.reach and
      (params.reach != :projects or Enum.sort(request.projects) == Enum.sort(names)) and
      asked_areas(request) == params.areas and request.git_access == params.git and
      (params.git != :branch or request.git_ticket == ticket_name(params[:git_ticket_id]))
  end

  defp ticket_name(nil), do: nil

  defp ticket_name(id) do
    case Repo.one(
           from t in Ticket,
             join: p in Project,
             on: p.id == t.project_id,
             where: t.id == ^id,
             select: {p.name, t.number}
         ) do
      {project, number} -> "#{project}##{number}"
      nil -> nil
    end
  end

  @doc "The areas a request asked for, as `Forge.Tokens.Areas` (an area not named is none)."
  @spec asked_areas(Request.t()) :: Areas.t()
  def asked_areas(%Request{areas: areas}), do: Areas.build(areas)

  @doc """
  Refuses the job's open request `request_id` as `decider`, with a comment for the job. The job
  holds what it did before. `{:ok, request}` or `{:error, :decided}`.
  """
  @spec refuse(Job.t(), User.t(), String.t(), String.t() | nil) ::
          {:ok, Request.t()} | {:error, term()}
  def refuse(%Job{} = job, %User{} = decider, request_id, comment) do
    with {:ok, comment} <- comment(comment) do
      Repo.transact(fn -> refuse_open(job, decider, request_id, comment) end)
    end
  end

  defp refuse_open(job, decider, request_id, comment) do
    lock(job.id)

    case open_request(Repo.get!(Job, job.id)) do
      %Request{id: ^request_id} = request ->
        request =
          Repo.update!(
            Ecto.Changeset.change(request,
              status: :refused,
              decided_by_id: decider.id,
              decided_at: DateTime.utc_now(:second),
              comment: comment
            )
          )

        {:ok, _event} =
          Events.append("access.refused", {:user, decider.id}, %{
            job_id: job.id,
            ticket_id: job.ticket_id,
            project_id: job.project_id,
            payload: %{"request_id" => request.id, "comment" => comment}
          })

        {:ok, request}

      _decided_or_gone ->
        {:error, :decided}
    end
  end

  @doc "A comment is at most #{@comment_max} characters and is never cut."
  @spec comment(String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, {:bad_request, String.t()}}
  def comment(nil), do: {:ok, nil}

  def comment(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      String.length(trimmed) > @comment_max ->
        {:error, {:bad_request, "a comment is at most #{@comment_max} characters"}}

      trimmed == "" ->
        {:ok, nil}

      true ->
        {:ok, trimmed}
    end
  end

  @doc """
  Withdraws the grant in force at once, by `user`: the next use is refused. `{:ok, grant}`, or
  `{:error, :not_found}` when there is none. Whether `user` may is `Forge.Operator`'s to ask, of a
  grant it names with `grant_id`: **a withdrawal ends that grant and no other**, so that one checked
  as the person's own is not another's, made in between, that it ends.
  """
  @spec withdraw(Job.t(), User.t(), String.t() | nil) :: {:ok, Grant.t()} | {:error, :not_found}
  def withdraw(%Job{} = job, %User{} = user, grant_id \\ nil) do
    Repo.transact(fn ->
      lock(job.id)

      case in_force_row(job.id) do
        %Grant{id: id} = grant when grant_id in [nil, id] ->
          Repo.update!(
            Ecto.Changeset.change(grant,
              ended_at: DateTime.utc_now(:second),
              ended_by_id: user.id,
              end_reason: :withdrawn
            )
          )

          {:ok, _event} =
            Events.append("access.withdrawn", {:user, user.id}, %{
              job_id: job.id,
              ticket_id: job.ticket_id,
              project_id: job.project_id,
              payload: %{"grant_id" => grant.id, "granter_id" => grant.granter_id}
            })

          {:ok, grant}

        _none_or_another ->
          {:error, :not_found}
      end
    end)
  end

  defp lock(job_id) do
    Repo.one!(from(j in Job, where: j.id == ^job_id, lock: "FOR UPDATE", select: j.id))
    :ok
  end

  @doc """
  Adds the closing of the open requests of a job, or of each of a list of jobs, to `multi`: what a
  cancelled ticket does, so that no request is left open on a job that will never be resumed.
  """
  @spec close_request(Multi.t(), term(), String.t() | [String.t()]) :: Multi.t()
  def close_request(multi, key, job_ids) do
    ids = List.wrap(job_ids)

    Multi.run(multi, key, fn repo, _changes ->
      {count, _} =
        repo.update_all(
          from(r in Request, where: r.job_id in ^ids and r.status == :open),
          set: [status: :replaced]
        )

      {:ok, count}
    end)
  end
end
