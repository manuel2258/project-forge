defmodule Forge.Git.Tokens do
  @moduledoc """
  The one context for tokens (`docs/design/tokens.md`): issuing, authenticating (the API and MCP),
  authorising (git) and revoking the credentials the platform's doors accept, a job's included.

  A token is shown once, at issue, and stored only as a sha256 hash. Authorisation looks a token
  up **by hash**, so the index does the matching and no secret is ever compared as a string; the
  constant-time comparison that follows is belt and braces.

  See `docs/design/git-hosting.md`.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.Accounts.User
  alias Forge.Git.Token
  alias Forge.Jobs.Job
  alias Forge.Projects.Project
  alias Forge.Repo
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.{Areas, ChosenProject, ChosenTicket, Guard}

  @rand_size 32
  @max_days 365
  @default_ttl_minutes 90

  @typedoc "What a request needs: reading advertises and fetches, writing pushes."
  @type capability :: :read | :write

  @doc """
  Issues a token for `owner`, a `%Project{}` or a `%User{}`. Returns the secret, which is never
  recoverable afterwards.

  Options: `:name` (required unless a job holds it), `:git` (`:none`, `:reader`, `:branch`,
  `:developer`, `:admin`; default `:branch` when a `:ref` is given, else `:reader`), the areas as
  `:areas` (a `Forge.Tokens.Areas`, or a map of `area => level`) or the old shorthand `:api`
  (`:none`, `:read`, `:write`: `Areas.from_api_access/1`), `:reach` (a person's: `:every_project`,
  `:projects` with `:projects`, a list of project ids that must be the owner's own, or `:tickets` with
  `:tickets`, ticket ids in the owner's projects; a project's: `:project`, or `:tickets` of its own),
  `:register_projects`, `:issued_by_id`, `:ticket_id`, `:job_id`, `:ref` (required for `:branch`),
  and the lifetime: `:days` (1..#{@max_days}, or `:never`) for a person's or a project's token, or
  `:ttl_minutes` (a job's, and the default when neither is given).

  What a `:ref` may name is `Forge.Git.Token`'s to say, and it is said against this project's
  default branch: the operator's default-branch token is mintable here and a job's is not.
  """
  @spec issue(Project.t() | User.t(), keyword()) ::
          {:ok, String.t(), Token.t()} | {:error, term()}
  def issue(owner, opts \\ [])

  def issue(%Project{} = project, opts) do
    # Register projects is passed on so that the token's own rule refuses it on a project's token,
    # rather than this clause dropping it unseen.
    do_issue(
      project,
      %{
        project_id: project.id,
        reach: Keyword.get(opts, :reach, :project),
        register_projects: Keyword.get(opts, :register_projects, false)
      },
      opts
    )
  end

  def issue(%User{} = user, opts) do
    reach = Keyword.get(opts, :reach, :every_project)

    do_issue(
      user,
      %{
        owner_id: user.id,
        reach: reach,
        register_projects: Keyword.get(opts, :register_projects, false)
      },
      opts
    )
  end

  defp do_issue(owner, owner_attrs, opts) do
    secret = :crypto.strong_rand_bytes(@rand_size)
    ref = Keyword.get(opts, :ref)
    default_branch = default_branch_of(owner, opts)

    attrs =
      Map.merge(owner_attrs, %{
        token_hash: hash(secret),
        ticket_id: Keyword.get(opts, :ticket_id),
        job_id: Keyword.get(opts, :job_id),
        ref: ref,
        name: Keyword.get(opts, :name),
        git_access: Keyword.get(opts, :git, if(ref, do: :branch, else: :reader)),
        areas: areas_param(opts),
        issued_by_id: Keyword.get(opts, :issued_by_id)
      })

    with {:ok, expires_at} <- lifetime(opts),
         {:ok, chosen} <- chosen(owner, attrs.reach, opts),
         changeset =
           %Token{}
           |> Token.create_changeset(Map.put(attrs, :expires_at, expires_at), default_branch),
         {:ok, token} <- insert(changeset, chosen) do
      {:ok, Base.url_encode64(secret, padding: false), token}
    end
  end

  defp default_branch_of(%Project{default_branch: branch}, _opts), do: branch

  defp default_branch_of(%User{}, opts) do
    case Keyword.get(opts, :default_branch) do
      nil -> nil
      branch -> branch
    end
  end

  defp areas_param(opts) do
    case Keyword.get(opts, :areas) do
      %Areas{} = areas -> Map.from_struct(areas)
      %{} = map -> Map.from_struct(Areas.build(map))
      nil -> Map.from_struct(Areas.from_api_access(Keyword.get(opts, :api, :none)))
    end
  end

  # What the token names, resolved against what the owner may name: a person's chosen projects are
  # their own memberships and their tickets are in their projects; a project's tickets are its own.
  defp chosen(_owner, reach, _opts) when reach in [:project, :every_project], do: {:ok, %{}}

  defp chosen(owner, :projects, opts) do
    ids = opts |> Keyword.get(:projects, []) |> Enum.uniq()
    reachable = reachable_project_ids(owner)

    cond do
      ids == [] -> {:error, :no_chosen_projects}
      Enum.all?(ids, &(&1 in reachable)) -> {:ok, %{projects: ids}}
      true -> {:error, :project_not_yours}
    end
  end

  defp chosen(owner, :tickets, opts) do
    ids = opts |> Keyword.get(:tickets, []) |> Enum.uniq()
    reachable = reachable_project_ids(owner)

    found =
      Repo.all(
        from(t in Ticket, where: t.id in ^ids and t.project_id in ^reachable, select: t.id)
      )

    cond do
      ids == [] -> {:error, :no_chosen_tickets}
      length(found) == length(ids) -> {:ok, %{tickets: ids}}
      true -> {:error, :ticket_not_yours}
    end
  end

  defp reachable_project_ids(%Project{id: id}), do: [id]

  defp reachable_project_ids(%User{} = user),
    do: Enum.map(Forge.Projects.list(user), & &1.id)

  defp insert(%Ecto.Changeset{valid?: false} = changeset, _chosen), do: {:error, changeset}

  defp insert(changeset, chosen) do
    Repo.transact(fn ->
      with {:ok, token} <- Repo.insert(changeset) do
        insert_chosen(token, chosen)
        {:ok, token}
      end
    end)
  end

  defp insert_chosen(token, chosen) do
    for id <- Map.get(chosen, :projects, []) do
      Repo.insert!(%ChosenProject{token_id: token.id, project_id: id})
    end

    for id <- Map.get(chosen, :tickets, []) do
      Repo.insert!(%ChosenTicket{token_id: token.id, ticket_id: id})
    end

    :ok
  end

  # A person's or a project's lifetime is days, or never, and bounded here so the page and the mix
  # task share the bound; a job's is minutes and the engine's. Both given, or minutes below one, is a
  # caller's mistake worth failing on.
  defp lifetime(opts) do
    case {Keyword.get(opts, :days), Keyword.get(opts, :ttl_minutes)} do
      {nil, nil} ->
        {:ok, in_minutes(ttl_minutes())}

      {:never, nil} ->
        {:ok, nil}

      # A job's minutes are the engine's. A person's are bounded by the same year as their days,
      # or `mix forge.git.token --minutes` would be a way round the ceiling.
      {nil, minutes} when is_integer(minutes) and minutes >= 1 ->
        with {:ok, minutes} <- job_minutes(minutes, Keyword.get(opts, :job_id)),
             do: {:ok, in_minutes(minutes)}

      {days, nil} when is_integer(days) and days >= 1 and days <= @max_days ->
        {:ok, in_minutes(days * 24 * 60)}

      _other ->
        {:error, {:bad_days, @max_days}}
    end
  end

  defp in_minutes(minutes), do: DateTime.add(DateTime.utc_now(:second), minutes * 60, :second)

  defp job_minutes(minutes, nil) when minutes > @max_days * 24 * 60,
    do: {:error, {:bad_days, @max_days}}

  defp job_minutes(minutes, _job_id), do: {:ok, minutes}

  @doc """
  The token `mix forge.token` makes: the person's own, reaching every project, writing all seven
  areas, with Register projects, git *nothing* and no expiry and no issuer — what the user token it
  replaces could do (`docs/design/tokens.md`). Returns the secret.
  """
  @spec issue_for_host(User.t(), String.t()) :: String.t()
  def issue_for_host(%User{} = user, name) when is_binary(name) do
    {:ok, secret, _token} =
      issue(user,
        name: name,
        reach: :every_project,
        areas: Areas.all(:write),
        register_projects: true,
        git: :none,
        days: :never
      )

    secret
  end

  @doc """
  Revokes the person's live tokens with `name`, rows kept; how many. What `mix forge.token.revoke`
  does.
  """
  @spec revoke_owned_by_name(User.t(), String.t()) :: non_neg_integer()
  def revoke_owned_by_name(%User{id: owner_id}, name) when is_binary(name) do
    {count, _} =
      Repo.update_all(
        from(t in Token,
          where: t.owner_id == ^owner_id and t.name == ^name and is_nil(t.revoked_at)
        ),
        set: [revoked_at: DateTime.utc_now(:second)]
      )

    count
  end

  @doc "The longest lifetime, in days, a person's token may be issued for."
  @spec max_days() :: pos_integer()
  def max_days, do: @max_days

  @doc """
  The ref an operator's default-branch token is minted for: the one shape that may write what
  every job builds on, and the reason there is no SSH route into a repository.

  Fast-forward only, because `priv/git-hooks/pre-receive` says so of every writer of that branch,
  the platform's own merge included. No job is issued it — `Forge.Git.Token` refuses.
  """
  @spec default_ref(Project.t()) :: String.t()
  def default_ref(%Project{default_branch: branch}), do: "refs/heads/" <> branch

  @doc """
  Issues the token a job works with: for an agent, a write token scoped to the project, the ticket
  and its branch; for a command, a read-only one.

  A conversation gets one scoped to `chat/<id>` and to no ticket — its work goes to its own
  branch, never the ticket's, so a token that could write the ticket's branch would be a token
  wider than anything it is for (`docs/design/conversations.md` § Commits).
  """
  @spec issue_for_job(Job.t(), Ticket.t() | nil, Project.t()) ::
          {:ok, String.t(), Token.t()} | {:error, term()}
  def issue_for_job(%Job{kind: :chat} = job, _ticket, %Project{} = project) do
    issue(project,
      job_id: job.id,
      ref: "refs/heads/" <> Forge.Jobs.chat_branch(job),
      git: :branch,
      ttl_minutes: job_ttl_minutes(job)
    )
  end

  # A command reads its commit and writes nothing: its token carries no ref and no write
  # (`docs/design/commands.md` § How a command gets the code).
  def issue_for_job(%Job{kind: :command} = job, %Ticket{} = ticket, %Project{} = project) do
    issue(project,
      ticket_id: ticket.id,
      job_id: job.id,
      git: :reader,
      ttl_minutes: job_ttl_minutes(job)
    )
  end

  def issue_for_job(%Job{} = job, %Ticket{} = ticket, %Project{} = project) do
    issue(project,
      ticket_id: ticket.id,
      job_id: job.id,
      ref: "refs/heads/" <> ticket.branch,
      git: :branch,
      ttl_minutes: job_ttl_minutes(job)
    )
  end

  # **The job's time limit plus a margin** (`docs/design/git-hosting.md` § The per-job token). A
  # conversation pushes after every turn for up to a day, and a token of the fixed ninety
  # minutes refused every push after the first hour and a half — each turn's commit lost with
  # nothing but a warning on the worker. The margin is the configured lifetime, which is what
  # every token had before, so a workflow job's is never shorter than it was.
  defp job_ttl_minutes(job), do: div(Forge.Jobs.timeout_ms(job), 60_000) + ttl_minutes()

  @doc """
  Resolves a presented secret to a live token with at least `needs` in `project`, for git.

  The token must reach the project (`Forge.Tokens.Guard.project?/2` — a person's token is checked
  against the person's membership now) and its **effective** git access there
  (`Guard.git_access/2`) must carry `needs`. Fails identically — `:error` — for a malformed,
  unknown, expired, revoked, out-of-reach or under-powered credential, so a caller cannot learn which.
  """
  @spec authorise(String.t() | nil, Project.t(), capability()) :: {:ok, Token.t()} | :error
  def authorise(secret, project, needs)

  def authorise(secret, %Project{} = project, needs) when is_binary(secret) do
    with {:ok, token} <- find(secret),
         true <- live?(token),
         true <- owner_active?(token),
         token = Forge.Grants.load(token),
         true <- reaches?(token, project),
         true <- grants?(Guard.git_access(token, project), needs) do
      touch(token, :git)
      {:ok, token}
    else
      _other -> :error
    end
  end

  def authorise(_secret, _project, _needs), do: :error

  # A job's token names its own project directly and **always** reaches it for git: its own branch
  # is a floor that a granter leaving the project does not take (`docs/design/tokens.md` § A job's
  # access). Any other project is the guard's to say, through the grant; so is every other token.
  defp reaches?(%Token{job_id: job_id, project_id: project_id} = token, %Project{id: id})
       when is_binary(job_id),
       do: project_id == id or Guard.project?(token, id)

  defp reaches?(token, project), do: Guard.project?(token, project)

  @doc """
  Whether `token` carries `needs` **in `project`**: the one rule `authorise/3` applies, public so the
  LFS batch can ask it again once it knows the operation (an upload needs `:write`, and the request
  that carries it is authorised for `:read`).
  """
  @spec permits?(Token.t(), Project.t(), capability()) :: boolean()
  def permits?(%Token{} = token, %Project{} = project, needs),
    do: grants?(Guard.git_access(token, project), needs)

  defp grants?(:none, _needs), do: false
  defp grants?(_access, :read), do: true
  defp grants?(access, :write), do: access in [:branch, :developer, :admin]

  @doc """
  Resolves a presented secret to the live token it is, for the JSON API (`door` `:api`) and MCP
  (`:mcp`), with its owner and what it names loaded.

  Only a token that is live, whose owner (when a person) is an active account, and which is not a
  **command's**: an agent's and a conversation's open MCP and the API (`docs/design/tokens.md`
  § A job's access) and come back with their job and the grant in force loaded, **on every request**.
  `:error` for every other reason — unknown, expired, revoked, a command's, a suspended owner — so
  the 401 says nothing about which. A job's token is a command's by its job's kind, and not by the
  shape of its row.
  """
  @spec authenticate(String.t() | nil, :api | :mcp) :: {:ok, Token.t()} | :error
  def authenticate(secret, door) when is_binary(secret) and door in [:api, :mcp] do
    with {:ok, token} <- find(secret),
         true <- live?(token),
         true <- owner_active?(token),
         {:ok, token} <- door_token(token) do
      touch(token, door)
      {:ok, token}
    else
      _other -> :error
    end
  end

  def authenticate(_secret, _door), do: :error

  defp door_token(%Token{job_id: nil} = token),
    do: {:ok, Repo.preload(token, [:owner, :chosen_projects, :chosen_tickets])}

  defp door_token(%Token{} = token) do
    case Forge.Grants.load(token) do
      %Token{job: %{kind: kind}} = loaded when kind in [:workflow, :chat] ->
        {:ok, Repo.preload(loaded, [:chosen_projects, :chosen_tickets])}

      _command ->
        :error
    end
  end

  # A person's token is the person: a suspended or not yet approved account has none that works.
  defp owner_active?(%Token{owner_id: nil}), do: true

  defp owner_active?(%Token{owner_id: owner_id}) do
    case Repo.get(User, owner_id) do
      %User{} = user -> User.active?(user)
      nil -> false
    end
  end

  @doc """
  Resolves a presented secret to a live token **a job holds** — what `/job/pages` takes
  (`docs/design/pages.md`). An operator's token has no job and is refused, as is every other
  failure, identically: `:error`.
  """
  @spec authorise_job(String.t() | nil) :: {:ok, Token.t()} | :error
  def authorise_job(secret) when is_binary(secret) do
    with {:ok, token} <- find(secret),
         true <- live?(token),
         true <- is_binary(token.job_id) do
      touch(token, :pages)
      {:ok, token}
    else
      _other -> :error
    end
  end

  def authorise_job(_secret), do: :error

  # The row a presented secret names. Found by its hash, so the index does the matching; the
  # comparison after it is an equivalent mutant (the row was selected by that very equality) kept as
  # the belt and braces the moduledoc describes, and no test can make the two disagree.
  defp find(secret) do
    with {:ok, raw} <- Base.url_decode64(secret, padding: false),
         %Token{} = token <- Repo.one(from(t in Token, where: t.token_hash == ^hash(raw))),
         true <- Plug.Crypto.secure_compare(token.token_hash, hash(raw)) do
      {:ok, token}
    end
  end

  @doc """
  The refs the git door lets this token write in `project`, which `priv/git-hooks/pre-receive`
  receives as `FORGE_ALLOWED_REFS`: the one branch of a `branch` token, every open ticket's branch
  for a developer, and those plus the default branch for an admin — each by the token's
  **effective** access there (`Guard.git_access/2`: a person's *admin* is *developer* where they
  are not a project admin). A ticket token never writes: its git is read-only. A reader, and a
  token with no git access, has none. A conversation's branch is in
  no list: only the token its own job holds names it.
  """
  @spec allowed_refs(Token.t(), Project.t()) :: [String.t()]
  # A job's token also names the ref its own work is kept at when the branch moved under it
  # (`docs/design/outside-work.md` § A job's push): `refs/forge/kept/<its job id>` and no other
  # job's, and the hook never lets it be deleted.
  #
  # **A grant's git is added on top**: *branch* names one ticket's branch, *developer* every open
  # ticket's, *admin* those and the default branch where the granter is a project admin — each by
  # the effective access the guard works out (`Guard.git_access/2`), so a granter who lost a right
  # takes it from the job at once.
  def allowed_refs(%Token{job_id: job_id} = token, %Project{} = project)
      when is_binary(job_id) do
    own =
      if token.project_id == project.id and token.git_access == :branch,
        do: [token.ref, "refs/forge/kept/" <> job_id],
        else: []

    granted =
      case Guard.git_access(token, project) do
        :branch -> granted_branch(token, project)
        :developer -> open_branches(project)
        :admin -> open_branches(project) ++ [default_ref(project)]
        _none -> []
      end

    Enum.uniq(own ++ granted)
  end

  def allowed_refs(%Token{} = token, project) do
    case Guard.git_access(token, project) do
      :branch -> [token.ref]
      :developer -> open_branches(project)
      :admin -> open_branches(project) ++ [default_ref(project)]
      _none -> []
    end
  end

  defp granted_branch(%Token{grant: %{git_ticket_id: ticket_id}}, %Project{id: id})
       when is_binary(ticket_id) do
    Repo.all(
      from(t in Ticket,
        where: t.id == ^ticket_id and t.project_id == ^id,
        select: fragment("'refs/heads/' || ?", t.branch)
      )
    )
  end

  defp granted_branch(_token, _project), do: []

  defp open_branches(%Project{id: id}) do
    Repo.all(
      from(t in Ticket,
        where: t.project_id == ^id and t.status in ^Ticket.open_statuses(),
        order_by: t.number,
        select: fragment("'refs/heads/' || ?", t.branch)
      )
    )
  end

  @doc "Revokes every live token issued for `job_id`. Rows are kept: they are the audit trail."
  @spec revoke_for_job(String.t()) :: non_neg_integer()
  def revoke_for_job(job_id) do
    now = DateTime.utc_now(:second)

    {count, _} =
      Repo.update_all(
        from(t in Token, where: t.job_id == ^job_id and is_nil(t.revoked_at)),
        set: [revoked_at: now]
      )

    count
  end

  @doc "Adds `revoke_for_job/1` to `multi`, for a revocation that belongs to a transaction."
  @spec put_revoke_for_job(Multi.t(), term(), String.t()) :: Multi.t()
  def put_revoke_for_job(multi, key, job_id) do
    Multi.run(multi, key, fn _repo, _changes -> {:ok, revoke_for_job(job_id)} end)
  end

  @doc """
  Every token ever issued for `project` (a project's) or owned by a person, newest first.

  The secret is not among them and cannot be: only its hash is kept. A row says what a token may
  do and whether it has been used, which is what an audit trail is for. A person's tokens are never
  in a project's list.
  """
  @spec list(Project.t() | User.t()) :: [Token.t()]
  def list(%Project{id: project_id}) do
    Repo.all(
      from(t in Token,
        where: t.project_id == ^project_id and is_nil(t.job_id),
        order_by: [desc: t.inserted_at, desc: t.id],
        preload: [:issued_by, chosen_tickets: :ticket]
      )
    )
  end

  def list(%User{id: owner_id}) do
    Repo.all(
      from(t in Token,
        where: t.owner_id == ^owner_id,
        order_by: [desc: t.inserted_at, desc: t.id],
        preload: [:issued_by, chosen_projects: :project, chosen_tickets: :ticket]
      )
    )
  end

  @doc """
  Revokes one token by id. The row is kept — it is the record that it existed.

  Refuses a token a job holds: the engine revokes those when the job ends, and revoking one
  mid-run fails that job for a reason nothing would record. See `docs/design/git-hosting.md`.
  """
  @spec revoke(String.t()) :: {:ok, Token.t()} | {:error, :not_found | :held_by_job}
  def revoke(id) do
    case Repo.get(Token, id) do
      nil ->
        {:error, :not_found}

      %Token{job_id: job_id} when is_binary(job_id) ->
        {:error, :held_by_job}

      token ->
        {:ok, Repo.update!(Ecto.Changeset.change(token, revoked_at: DateTime.utc_now(:second)))}
    end
  end

  @doc """
  Revokes every live token a person owns, rows kept: what a password change does, as it ends their
  sessions. Returns how many.
  """
  @spec revoke_all_owned(String.t()) :: non_neg_integer()
  def revoke_all_owned(owner_id) do
    {count, _} =
      Repo.update_all(
        from(t in Token, where: t.owner_id == ^owner_id and is_nil(t.revoked_at)),
        set: [revoked_at: DateTime.utc_now(:second)]
      )

    count
  end

  @doc "`:revoked`, `:expired` or `:live`: the word a listing gives a token's state."
  @spec state(Token.t(), DateTime.t()) :: :revoked | :expired | :live
  def state(%Token{} = token, now \\ DateTime.utc_now()) do
    cond do
      token.revoked_at -> :revoked
      live?(token, now) -> :live
      true -> :expired
    end
  end

  @doc "Whether this token can still authorise anything."
  @spec live?(Token.t(), DateTime.t()) :: boolean()
  def live?(%Token{revoked_at: nil, expires_at: nil}, _now), do: true

  def live?(%Token{revoked_at: nil, expires_at: expires_at}, now),
    do: DateTime.after?(expires_at, now)

  def live?(%Token{}, _now), do: false

  @doc """
  Deletes a job's tokens that expired more than a day ago. Nothing calls this on a timer yet.

  A token a person issued is not swept: its row is the audit record, and the author an answer or
  a version it wrote names (`docs/design/git-hosting.md` § One project token, two doors). **Nor is
  the token of a job that was ever granted access**: what it did through the grant names it as
  `via_token_id` (foreign keys that restrict), and only a granted job's token can be named so.
  """
  @spec sweep() :: non_neg_integer()
  def sweep do
    cutoff = DateTime.add(DateTime.utc_now(:second), -86_400, :second)

    {count, _} =
      Repo.delete_all(
        from(t in Token,
          where:
            t.expires_at < ^cutoff and not is_nil(t.job_id) and
              fragment(
                "NOT EXISTS (SELECT 1 FROM access_grants g WHERE g.job_id = ?)",
                t.job_id
              )
        )
      )

    count
  end

  @doc "The configured token lifetime in minutes."
  @spec ttl_minutes() :: pos_integer()
  def ttl_minutes, do: Forge.Jobs.config(:git_token_ttl_minutes, @default_ttl_minutes)

  defp hash(raw), do: :crypto.hash(:sha256, raw)

  defp live?(%Token{revoked_at: nil, expires_at: nil}), do: true

  defp live?(%Token{revoked_at: nil, expires_at: expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) == :gt

  defp live?(%Token{}), do: false

  # Off the request path: a credential that works must not wait on a write.
  defp touch(%Token{id: id}, via) do
    Task.Supervisor.start_child(Forge.TaskSupervisor, fn ->
      Repo.update_all(from(t in Token, where: t.id == ^id),
        set: [last_used_at: DateTime.utc_now(:second), last_used_via: via]
      )
    end)

    :ok
  end
end
