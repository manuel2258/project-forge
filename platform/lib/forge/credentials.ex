defmodule Forge.Credentials do
  @moduledoc """
  Inference credentials: the secrets an agent authenticates with, each owned by a person.
  `docs/design/credentials.md`.

  **Every function that takes an id takes the acting user, and reads the row scoped to them.**
  An id arrives from a page and is the client's; a credential of somebody else's answers
  `:not_found` exactly as one that does not exist does, so the answer says nothing about what is
  on the node. There is no node-admin path: `node_admin` governs accounts and grants no room
  (`identity.md` § node_admin is account governance), and a credential is money.

  The guard is here rather than in a changeset because the rule is about the caller, and a
  changeset can be bypassed.
  """

  import Ecto.Query, only: [from: 2, subquery: 1, union_all: 2]

  alias Ecto.Multi
  alias Forge.Accounts.User
  alias Forge.Credentials.{Credential, Pick, Plans, Priority, ProjectCredential, Rules}
  alias Forge.{Engine, Events, Harness, Projects, Repo, Spend}
  alias Forge.Events.Event
  alias Forge.Jobs.{Job, Run}
  alias Forge.Workers.Worker

  @doc """
  This user's credentials, live ones first, then by name. Revoked ones stay listed — they are
  the record of what was spent through them — and never carry a secret, since nothing loaded
  here does.
  """
  @spec list(User.t()) :: [Credential.t()]
  def list(%User{id: user_id}) do
    Repo.all(
      from c in Credential,
        where: c.user_id == ^user_id,
        order_by: [asc_nulls_first: c.revoked_at, asc: c.name]
    )
  end

  @doc "A credential of this user's, or nil. Never another user's, whatever the id."
  @spec get(User.t(), String.t() | nil) :: Credential.t() | nil
  def get(%User{id: user_id}, id) do
    case cast_id(id) do
      {:ok, id} -> Repo.one(from c in Credential, where: c.id == ^id and c.user_id == ^user_id)
      :error -> nil
    end
  end

  @doc """
  Adds a credential for `user`, after asking the provider whether it works.

  Three outcomes (`credentials.md` § Checked on save). **Accepted**: saved with the models it may
  use. **Refused**: not saved, and the changeset says so on `secret`. **Unreachable**: saved
  unchecked, with the reason in `check_error`, because a platform that cannot reach the provider
  must still be able to hold a credential its workers can use.

  The form is validated before the provider is asked, so a blank name costs no request.
  """
  @spec create(User.t(), map()) :: {:ok, Credential.t()} | {:error, Ecto.Changeset.t()}
  def create(%User{id: user_id}, attrs) do
    attrs = attrs |> stringify() |> Map.put("user_id", user_id)
    secret = attrs["secret"]
    changeset = Credential.create_changeset(%Credential{}, attrs)

    with {:ok, _valid} <- Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, changeset} <- checked(changeset, secret) do
      insert(changeset, user_id)
    end
  end

  defp checked(changeset, secret) do
    harness = Ecto.Changeset.get_field(changeset, :harness)
    kind = Ecto.Changeset.get_field(changeset, :kind)
    {:ok, driver} = Harness.driver(harness)
    secret = %{"token" => String.trim(secret)}

    case {driver.check(kind, secret), driver.traits(kind).checked} do
      {{:ok, models}, :provider} ->
        {:ok, Ecto.Changeset.change(changeset, models: models, checked_at: now())}

      # A shape check is not a check with the provider: nothing was asked of it, so no models are
      # known and no `checked_at` is claimed, and the row says so (`credentials.md` § Checked on
      # save). What the secret says of itself — a login's account — is kept beside it.
      {{:ok, _no_models}, :shape} ->
        {:ok, Ecto.Changeset.change(changeset, Harness.attributes(driver, kind, secret))}

      {{:error, {:malformed, phrase}}, _checked} ->
        {:error,
         changeset |> Ecto.Changeset.add_error(:secret, phrase) |> Map.put(:action, :insert)}

      {other, _checked} ->
        refused_or_unreachable(changeset, other)
    end
  end

  defp refused_or_unreachable(changeset, result) do
    case result do
      {:error, :refused} ->
        {:error,
         changeset
         |> Ecto.Changeset.add_error(:secret, "was refused by the provider")
         |> Map.put(:action, :insert)}

      {:error, {:unreachable, why}} ->
        {:ok, Ecto.Changeset.change(changeset, check_error: why)}
    end
  end

  @doc """
  Sets the plan of one of the caller's live credentials, and for Custom its two weights
  (`docs/design/credentials.md` § A credential's plan). `attrs` holds `weight_plan` and, for
  `"custom"`, `weight_five_hour` and `weight_weekly`.

  **The owner alone**: a credential that is not the caller's — a node admin's view of it included —
  and a revoked one answer `{:error, :not_found}`, as for *Follows*, so the answer says nothing about
  what is on the node. A plan the form would not offer, and a Custom weight that is missing, not a
  number, not above 0, over 100 or with more than two decimals, is `{:error, changeset}` with the
  reason on the field, and nothing is written. Setting what is already set is `{:ok, credential}` and
  records nothing; a change is `credential.plan_changed`, by the owner, with no project and no
  ticket, naming the credential and its old and new plan in one transaction with the update.
  """
  @spec set_plan(User.t(), String.t(), map()) ::
          {:ok, Credential.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def set_plan(%User{} = user, id, attrs) do
    case get(user, id) do
      %Credential{revoked_at: nil} = credential -> change_plan(user, credential, stringify(attrs))
      _missing_or_revoked -> {:error, :not_found}
    end
  end

  defp change_plan(user, credential, attrs) do
    changeset = Credential.plan_changeset(credential, attrs)

    cond do
      not changeset.valid? ->
        {:error, Map.put(changeset, :action, :update)}

      changeset.changes == %{} ->
        {:ok, credential}

      true ->
        Multi.new()
        |> Multi.update(:credential, changeset)
        |> Events.log(:event, "credential.plan_changed", {:user, user.id}, fn %{credential: c} ->
          %{
            payload: %{
              "credential_id" => c.id,
              "name" => c.name,
              "old" => Plans.describe(credential),
              "new" => Plans.describe(c)
            }
          }
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{credential: credential}} ->
            # It draws on `/usage`, whose card for it is in the viewer's set already.
            Events.notify_credentials([credential.id])
            {:ok, credential}

          {:error, :credential, changeset, _changes} ->
            {:error, changeset}
        end
    end
  end

  defp insert(changeset, user_id) do
    Multi.new()
    |> Multi.insert(:credential, changeset)
    |> Events.log(:event, "credential.added", {:user, user_id}, fn %{credential: c} ->
      %{payload: describe(c)}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{credential: credential}} ->
        Events.notify_credentials_owner(user_id)
        {:ok, credential}

      {:error, :credential, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @doc """
  Asks the provider again, and records what it says: the models on success, the reason on
  anything else. A credential the provider now refuses is kept and marked, not revoked — revoking
  is the owner's decision, and a refusal may be the provider's outage rather than the token's.
  """
  @spec recheck(User.t(), String.t()) :: {:ok, Credential.t()} | {:error, :not_found}
  def recheck(%User{} = user, id) do
    with {:ok, credential, sealed} <- live_with_secret(user, id) do
      # A kind checked by its shape has nothing to ask the provider: it is returned as it is, and
      # its first job is the check.
      if Harness.traits(credential.harness, credential.kind).checked == :shape do
        {:ok, credential}
      else
        credential
        |> Ecto.Changeset.change(recheck_attrs(credential, sealed))
        |> Repo.update()
      end
    end
  end

  defp recheck_attrs(credential, sealed) do
    {:ok, driver} = Harness.driver(credential.harness)

    with {:ok, secret} <- Credential.open(sealed),
         {:ok, models} <- driver.check(credential.kind, secret) do
      %{models: models, checked_at: now(), check_error: nil}
    else
      :error -> %{check_error: "cannot be decrypted on this node; add it again"}
      {:error, :refused} -> %{check_error: "refused by the provider", checked_at: now()}
      {:error, {:unreachable, why}} -> %{check_error: why}
    end
  end

  # The one read of the secret column, and it is by name: `load_in_query: false` keeps it out of
  # every other query in the platform.
  defp live_with_secret(%User{id: user_id}, id) do
    with {:ok, id} <- cast_id(id),
         {%Credential{} = credential, sealed} <-
           Repo.one(
             from c in Credential,
               where: c.id == ^id and c.user_id == ^user_id and is_nil(c.revoked_at),
               select: {c, c.secret}
           ) do
      {:ok, credential, sealed}
    else
      _missing -> {:error, :not_found}
    end
  end

  @doc """
  Revokes a credential, and destroys its secret in the same statement.

  **The secret is overwritten with nothing, not left behind a flag.** A revoked credential is one
  its owner wants to stop existing and nothing will ever need it back; a flag would leave the
  token in the database, in every backup, for as long as the row lives. The row itself stays,
  because jobs reference it.

  An update statement rather than a changeset, deliberately: the struct never carries the secret,
  so `change(credential, secret: nil)` compares nil with nil, records no change, and writes
  nothing — the secret would survive a revocation that reported success.
  """
  @spec revoke(User.t(), String.t()) :: {:ok, Credential.t()} | {:error, :not_found}
  def revoke(%User{} = user, id) do
    case get(user, id) do
      %Credential{revoked_at: nil} = credential -> revoke_live(credential)
      _missing_or_revoked -> {:error, :not_found}
    end
  end

  # The owner is `get/2`'s to check, once: repeated here it guarded nothing — a credential's owner
  # never changes — and it hid the removal of the check in `get/2`, since either copy alone refused
  # somebody else's id (`docs/design/secrets.md` § Sequencing, step 2, found the same in
  # `Forge.Secrets`). The not-yet-revoked condition does repeat the match in `revoke/2`, and
  # removing it — or `:won`, which reads its count — is an **equivalent mutant** in every
  # sequential test: both are for two revocations racing, where the second must find nothing to
  # update and write no second event.
  defp revoke_live(%Credential{} = credential) do
    now = now()

    Multi.new()
    |> Multi.update_all(
      :revoke,
      from(c in Credential, where: c.id == ^credential.id and is_nil(c.revoked_at)),
      set: [revoked_at: now, secret: nil, ruleset_id: nil, updated_at: now]
    )
    |> Multi.run(:won, fn _repo, %{revoke: {count, _rows}} ->
      if count == 1, do: {:ok, count}, else: {:error, :already_revoked}
    end)
    |> Events.log(:event, "credential.revoked", {:user, credential.user_id}, %{
      payload: describe(credential)
    })
    |> Repo.transaction()
    |> case do
      {:ok, _changes} ->
        Events.notify_credentials_owner(credential.user_id)
        {:ok, %{credential | revoked_at: now}}

      {:error, _step, _reason, _changes} ->
        {:error, :not_found}
    end
  end

  # -- the pool --------------------------------------------------------------------------------

  @doc """
  Puts a credential in a project's pool, so a job in that project may spend it.

  Refused unless the caller owns the credential, it is not revoked, *and* the caller is a member
  of the project (`docs/design/credentials.md` § The pool). The first stops an admin spending
  somebody else's money; the second stops an owner pointing their money at a project they have
  nothing to do with.

  Tickets stuck because no credential could fund their job are brought back, since this may be
  what they were waiting for.
  """
  @spec assign(User.t(), String.t(), String.t()) ::
          {:ok, ProjectCredential.t()}
          | {:error, :not_found | :not_a_member | Ecto.Changeset.t()}
  def assign(%User{} = user, credential_id, project_id) do
    with %Credential{revoked_at: nil} = credential <- get(user, credential_id),
         :ok <- member(user, project_id) do
      Multi.new()
      |> Multi.insert(
        :assignment,
        ProjectCredential.changeset(%ProjectCredential{}, %{
          project_id: project_id,
          credential_id: credential.id
        })
      )
      |> Events.log(:event, "credential.assigned", {:user, user.id}, %{
        project_id: project_id,
        payload: Map.put(describe(credential), "project_id", project_id)
      })
      |> Repo.transaction()
      |> case do
        {:ok, %{assignment: assignment}} ->
          Engine.resume_placement(project_id, {:user, user.id})
          {:ok, assignment}

        {:error, :assignment, changeset, _changes} ->
          {:error, changeset}
      end
    else
      {:error, :not_a_member} -> {:error, :not_a_member}
      _missing_or_revoked -> {:error, :not_found}
    end
  end

  @doc "Takes a credential out of a project's pool. The owner's, and only for a project they are in."
  @spec unassign(User.t(), String.t(), String.t()) :: :ok | {:error, :not_found | :not_a_member}
  def unassign(%User{} = user, credential_id, project_id) do
    with %Credential{} = credential <- get(user, credential_id),
         :ok <- member(user, project_id) do
      Multi.new()
      |> Multi.delete_all(
        :assignment,
        from(a in ProjectCredential,
          where: a.credential_id == ^credential.id and a.project_id == ^project_id
        )
      )
      |> Events.log(:event, "credential.unassigned", {:user, user.id}, %{
        project_id: project_id,
        payload: Map.put(describe(credential), "project_id", project_id)
      })
      |> Repo.transaction()

      :ok
    else
      {:error, :not_a_member} -> {:error, :not_a_member}
      nil -> {:error, :not_found}
    end
  end

  @doc "The projects this credential funds, by name."
  @spec projects(Credential.t()) :: [Forge.Projects.Project.t()]
  def projects(%Credential{id: id}) do
    Repo.all(
      from p in Forge.Projects.Project,
        join: a in ProjectCredential,
        on: a.project_id == p.id,
        where: a.credential_id == ^id,
        order_by: p.name
    )
  end

  @doc """
  A project's pool for one harness: its assigned credentials that are not revoked, oldest first.

  **Revoked is filtered here and nowhere else**, so a revocation reaches every job that has not
  started yet and every job that starts again, on the next pass. Its assignments are left in
  place as history of what the credential funded.
  """
  @spec pool(String.t(), String.t()) :: [Credential.t()]
  def pool(project_id, harness) do
    Repo.all(
      from c in Credential,
        join: a in ProjectCredential,
        on: a.credential_id == c.id,
        where: a.project_id == ^project_id and c.harness == ^harness and is_nil(c.revoked_at),
        order_by: [asc: c.inserted_at, asc: c.id]
    )
  end

  @doc """
  The credential `job` runs on (`docs/design/credentials.md` § How a job picks).

  **At a job's first start**, from its project's pool: drop the credentials that are rate-limited
  now, held by another run or switched off by their owner's rules now; keep the ones of the lowest
  priority now (`Forge.Credentials.Priority`); of those take the one that has used least today for its size, the
  oldest on a tie, which is the pool's order (`Forge.Credentials.Pick`).
  **Used least is for its size**: spend divided by the plan's five-hour weight (`Forge.Credentials.Plans`),
  1 when no plan is set. **With nothing free the
  answer says why**: `{:limited, until}` (the earliest reset), `:off`, `{:limited_or_off, until}` or
  `{:held, harness}`, and the job waits, so nobody is being asked to do anything.

  **At every later start it keeps the one it is on** while that is usable — still in the pool, not
  limited, not held, not off — a resumed session keeps the account whose prompt cache it built,
  **unless a free credential has a better priority now**: it moves up a tier and never sideways.
  Limited, held or off, it picks again by the same rule; revoked or taken out of the project, it
  picks again. `Forge.Jobs` records a move as `job.credential_changed`, and the job's spend follows
  its runs, each on its own credential (`Forge.Jobs.Runs`).

  **Conditions about the work are read from this job** (its project, whether it is a chat, its model),
  so a credential may rank differently for two jobs at the same moment.
  """
  @spec for_job(Job.t(), DateTime.t()) ::
          {:ok, Credential.t()}
          | {:error,
             {:no_credential, :none_assigned}
             | {:limited, DateTime.t()}
             | {:limited_or_off, DateTime.t()}
             | :off
             | {:held, atom()}}
  def for_job(%Job{} = job, now \\ DateTime.utc_now()) do
    harness = Forge.Jobs.harness(job)

    case pool(job.project_id, harness) do
      [] -> {:error, {:no_credential, :none_assigned}}
      pool -> choose(job, pool, harness, now)
    end
  end

  defp choose(job, pool, harness, now) do
    ids = Enum.map(pool, & &1.id)
    windows = windows(ids, now)
    limited = limited_from(windows)
    held = held(ids, job.id)
    used = used_today(ids, DateTime.to_date(now))
    rules = Rules.for_credentials(ids)

    work = %{
      project_id: job.project_id,
      chat?: job.kind == :chat,
      model: Forge.Jobs.model_for(job)
    }

    candidates =
      pool
      |> Enum.with_index()
      |> Enum.map(fn {credential, order} ->
        facts =
          Map.merge(work, %{
            now: now,
            windows: Map.get(windows, credential.id, %{}),
            used: Map.get(used, credential.id, 0)
          })

        %{
          id: credential.id,
          order: order,
          limited_until: Map.get(limited, credential.id),
          held?: credential.id in held,
          priority: rules |> Map.get(credential.id, []) |> Priority.effect(facts),
          used: Map.get(used, credential.id, 0),
          size: Plans.size(credential)
        }
      end)

    case Pick.choose(candidates, job.credential_id) do
      {:ok, %{id: id}} -> {:ok, Enum.find(pool, &(&1.id == id))}
      # **Busy is not stuck**, and a limit is time's to resolve where a hold is a run's: when
      # nothing is merely limited or off the job waits on the holds.
      :held -> {:error, {:held, String.to_existing_atom(harness)}}
      other -> {:error, other}
    end
  end

  # **A credential is held while another run of an exclusive kind is live on it** — a ChatGPT
  # login, which rotates and so runs one job at a time across every machine and project it is
  # assigned to (`docs/design/credentials.md` § Holding a login). The job's own runs are not
  # another's: it restarts on the login it already holds.
  @spec held([String.t()], String.t()) :: [String.t()]
  def held([], _job_id), do: []

  def held(ids, job_id) do
    query =
      from r in Run,
        where: r.credential_id in ^ids and is_nil(r.finished_at) and r.exclusive,
        select: r.credential_id

    # A job with no id yet has no runs of its own to leave out.
    query = if job_id, do: from(r in query, where: r.job_id != ^job_id), else: query
    Repo.all(query)
  end

  @doc """
  Which of these credentials a live run holds *now*, by anyone: what an owner's page says of a
  ChatGPT login (*in use* or *free*). The owner's alone to see — nobody else reads this page, and
  the waiting sentence a job gets names nothing (`docs/design/credentials.md` § Holding a login).
  """
  @spec in_use([String.t()]) :: MapSet.t(String.t())
  def in_use([]), do: MapSet.new()

  def in_use(ids) do
    from(r in Run,
      where: r.credential_id in ^ids and is_nil(r.finished_at) and r.exclusive,
      select: r.credential_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  What each of these credentials has used today, in UTC, by id, in weighted tokens: the sum of
  `usage` over the runs that used it and *started* today (`docs/design/credentials.md` § Spend). Over runs and not
  jobs, because a job may move between credentials and each run used only its own.

  The day and the rows are `Forge.Spend.day_total/1`'s, so a credential's figure and the node's
  add up. A credential that has used nothing is absent rather than zero.
  """
  @spec used_today([String.t()], Date.t()) :: %{String.t() => non_neg_integer()}
  def used_today(ids, date \\ Date.utc_today()) do
    {from_time, until} = Spend.day(date)

    Repo.all(
      from r in Run,
        where: r.credential_id in ^ids and r.started_at >= ^from_time and r.started_at < ^until,
        group_by: r.credential_id,
        select: {r.credential_id, type(sum(r.usage), :integer)}
    )
    |> Map.new()
  end

  @typedoc """
  A group of the tokens a credential used today: by the class of the model that used them, by name
  for a model in no class, or `:unrecorded` for what no model name accounts for.
  """
  @type group :: {:class, String.t()} | {:model, String.t()} | :unrecorded

  @doc """
  What each of these credentials used today beyond the one figure: the tokens by kind behind it,
  **the same tokens by group** (`parts`, below), and Claude Code's own dollar figure, summed over the
  same runs as `used_today/2` (`docs/design/credentials.md` § Spend).

  A group is a model class (`{:class, "opus"}`), a model in no class under its own name
  (`{:model, name}`), or `:unrecorded`: what no model name accounts for, whether the remainder of a
  run that has models or the whole of one that has none (recorded before ticket 120 and not
  restated, or by an older worker). `parts` are `%{group:, tokens:, units:}` ordered by units, the
  largest first, `:unrecorded` last (`ForgeCore.Usage.parts/2`).

  A run converted from dollars has no kinds and adds none; a harness with no dollar figure adds none.
  A credential with no run today is absent.
  """
  @spec detail_today([String.t()], Date.t()) :: %{
          String.t() => %{
            tokens: %{atom() => non_neg_integer()},
            parts: [
              %{group: group(), tokens: %{atom() => non_neg_integer()}, units: non_neg_integer()}
            ],
            claude_cost_usd: Decimal.t() | nil
          }
        }
  def detail_today(ids, date \\ Date.utc_today()) do
    {from_time, until} = Spend.day(date)

    Repo.all(
      from r in Run,
        where: r.credential_id in ^ids and r.started_at >= ^from_time and r.started_at < ^until,
        select: {r.credential_id, r.tokens, r.claude_cost_usd, r.models}
    )
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {id, rows} ->
      {id,
       %{
         tokens: Enum.reduce(rows, ForgeCore.Usage.empty(), &add_tokens(&1, &2)),
         parts: rows |> Enum.flat_map(&run_parts/1) |> group_parts(),
         claude_cost_usd:
           rows
           |> Enum.map(&elem(&1, 2))
           |> Enum.reject(&is_nil/1)
           |> Enum.reduce(nil, fn cost, sum -> Decimal.add(sum || 0, cost) end)
       }}
    end)
  end

  defp add_tokens({_id, tokens, _cost, _models}, acc) do
    counted = ForgeCore.Usage.normalize(tokens)
    Map.new(acc, fn {kind, n} -> {kind, n + Map.fetch!(counted, kind)} end)
  end

  defp run_parts({_id, tokens, _cost, models}) do
    for {name, used, units} <- ForgeCore.Usage.parts(ForgeCore.Usage.normalize(tokens), models) do
      group =
        cond do
          is_nil(name) -> :unrecorded
          class = ForgeCore.Usage.class(name) -> {:class, class}
          true -> {:model, name}
        end

      %{group: group, tokens: used, units: units}
    end
  end

  defp group_parts(parts) do
    parts
    |> Enum.group_by(& &1.group)
    |> Enum.map(fn {group, same} ->
      %{
        group: group,
        tokens: Enum.reduce(same, ForgeCore.Usage.empty(), &ForgeCore.Usage.add(&1.tokens, &2)),
        units: same |> Enum.map(& &1.units) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(fn %{group: group, units: units} ->
      {group == :unrecorded, -units, inspect(group)}
    end)
  end

  @doc """
  The credentials among these that are rate-limited at `now`, each with when it is free again:
  the latest reset among its windows that block, since it is free only once all of them have
  (`docs/design/credentials.md` § Rate limits are per credential).
  """
  @spec limited([String.t()], DateTime.t()) :: %{String.t() => DateTime.t()}
  def limited(ids, now \\ DateTime.utc_now()), do: ids |> windows(now) |> limited_from()

  @doc """
  `limited/2` over windows already read (`windows/2`), which a pick reads once for the rules and the
  limit, and `/usage` for a card's state.
  """
  @spec limited_from(%{String.t() => %{String.t() => map()}}) :: %{String.t() => DateTime.t()}
  def limited_from(windows) do
    for {id, windows} <- windows,
        blocking = for({_type, %{limited: true, resets_at: at}} <- windows, do: at),
        blocking != [],
        into: %{},
        do: {id, Enum.max(blocking, DateTime)}
  end

  # Where window reports come from. The harness's own, stamped as they arrive; and the platform's
  # record of a run its limit stopped, which carries the same fields under the same stamp because
  # the timeline's copy is unacked — lost, it would leave the pick believing the credential free
  # and sending the job straight back to it.
  @reports ["job.harness.rate_limit", "job.rate_limited"]

  # The windows the top bar draws. Others — a model's own weekly limit, say — still block a pick;
  # they are on each credential's row, and not in a gauge built for two.
  @gauged ["five_hour", "seven_day"]

  @doc """
  When one window report stops blocking, if it blocks at `now` — read by exactly the rule
  `windows/2` reads a credential's reports by. For a run's own last report, which is how
  `Forge.Jobs.complete/2` tells a run its limit stopped from one that failed
  (`docs/design/credentials.md` § A limit reached mid-run).
  """
  @spec blocks_until(map() | nil, DateTime.t()) :: DateTime.t() | nil
  defdelegate blocks_until(report, now), to: ForgeCore.RateLimit

  @doc """
  Each credential's current windows, by `rate_limit_type`: its utilization when the provider gave
  one, when it resets, and whether it blocks. A credential with none known is absent, and so is a
  window whose reset has passed — it rolled over, and nothing is known about the new one
  (`docs/design/capacity.md` § Engine support).

  **Whether a window blocks is its own latest report's.** Each report has one type, and the
  latest of each type is read per credential *and* type: a status beginning `allowed` permits and
  anything else blocks until the reset; a report with no reset has no end to wait for and blocks
  nothing. A report about the five-hour window says nothing about the week, so it cannot free one.

  **Its figure and its reset are the newest report's that names it** — as its own type, or as an
  entry in `windows`, which is `unifiedWindows`. A report that leaves a window out leaves it as it
  was (Claude Code has sent one naming both and then one naming only the five-hour window), until
  its reset passes. When a report names a window both ways, the `windows` entry is the one read.
  An entry never decides whether a window blocks: it carries no status. A window that blocks
  keeps its blocking report's reset, which is what it blocks until, **and only while it blocks**:
  a blocking report whose reset has passed, or that has none, blocks nothing and gives way to the
  newest report naming the window, so a week that was once blocked is drawn again when a later
  report names it (ticket 90).

  **A figure is carried within a window.** When the newest report naming a window gives no
  utilization, the newest figure given for the same reset, from either kind of naming, is used;
  a different reset is a new window and starts with none.
  """
  @spec windows([String.t()], DateTime.t()) :: %{String.t() => %{String.t() => map()}}
  def windows(ids, now \\ DateTime.utc_now()) do
    reports =
      Repo.all(
        from e in Event,
          where: e.type in @reports and fragment("?->>'credential_id'", e.payload) in ^ids,
          distinct: [
            fragment("?->>'credential_id'", e.payload),
            fragment("?->>'rate_limit_type'", e.payload)
          ],
          order_by: [desc: e.seq],
          select: {e.seq, e.payload}
      )
      |> Enum.group_by(fn {_seq, payload} -> payload["credential_id"] end)

    named = newest_naming(ids)
    carried = carried_figures(named, now)

    # Every naming is of a report the first query also returns for that credential, so the ids of
    # `reports` are all of them.
    for {id, own} <- reports,
        windows = current(own, named[id] || %{}, carried, id, now),
        map_size(windows) > 0,
        into: %{},
        do: {id, windows}
  end

  # Every report's naming of a window, one row each: a `windows` entry, and a report's own type.
  # Of the two that one report can make of the same window the entry is the one read (`rank`).
  # **`jsonb_each` raises on anything that is not an object**, and Postgres may evaluate it before
  # a `WHERE` that guards it, so the guard is inside the call; an entry that is not an object
  # names nothing. Everything else here is the worker's and is checked in Elixir.
  defp namings(ids) do
    entries =
      from e in Event,
        join:
          w in fragment(
            "jsonb_each(CASE WHEN jsonb_typeof(?->'windows') = 'object' THEN ?->'windows' ELSE '{}'::jsonb END)",
            e.payload,
            e.payload
          ),
        on: fragment("jsonb_typeof(?) = 'object'", w.value),
        where: e.type in @reports and fragment("?->>'credential_id'", e.payload) in ^ids,
        select: %{
          seq: e.seq,
          rank: fragment("0"),
          credential_id: fragment("?->>'credential_id'", e.payload),
          type: w.key,
          utilization: fragment("?->'utilization'", w.value),
          resets_at: fragment("?->'resets_at'", w.value)
        }

    own =
      from e in Event,
        where:
          e.type in @reports and fragment("?->>'credential_id'", e.payload) in ^ids and
            fragment("jsonb_typeof(?->'rate_limit_type') = 'string'", e.payload),
        select: %{
          seq: e.seq,
          rank: fragment("1"),
          credential_id: fragment("?->>'credential_id'", e.payload),
          type: fragment("?->>'rate_limit_type'", e.payload),
          utilization: fragment("?->'utilization'", e.payload),
          resets_at: fragment("?->'resets_at'", e.payload)
        }

    union_all(entries, ^own)
  end

  # The newest naming of each window of each credential: `%{credential_id => %{type => row}}`.
  defp newest_naming(ids) do
    Repo.all(
      from n in subquery(namings(ids)),
        distinct: [n.credential_id, n.type],
        order_by: [desc: n.seq, asc: n.rank],
        select: n
    )
    |> Enum.group_by(& &1.credential_id)
    |> Map.new(fn {id, rows} -> {id, Map.new(rows, &{&1.type, &1})} end)
  end

  # For the windows whose newest naming gave no figure and is still ahead of its reset: the newest
  # figure given in the *same* window, `%{{credential_id, type, resets_at} => figure}`. The rows it
  # returns are one per current window asked about and not one per report in the credential's
  # history; the scan that finds them still reads the credentials' reports, as the query in
  # `windows/2` does.
  #
  # **The `WHERE` on the reset is an equivalent mutant**: it narrows what is returned, and the key
  # (see `merge/6`) already picks the reset a window asked for, so dropping the `WHERE` alone
  # changes how many rows come back and not the answer. The reset *in the key* is the guard, and
  # the test "does not carry a figure from another window's reset" fails without it.
  defp carried_figures(named, now) do
    wanted =
      for {id, rows} <- named,
          {type, row} <- rows,
          # **The `is_nil` condition is an equivalent mutant**: `merge/6` prefers a naming's own
          # figure to a carried one, so asking about a window that has one only reads a row that
          # is never used. `ahead/2` is not: a blocking window keeps its own reset, so `open/3`
          # does not drop it when its newest naming is over, and a figure of that old window would
          # be attached ("carries no figure from a window already over").
          is_nil(fraction(row.utilization)),
          reset = ahead(row.resets_at, now),
          do: {id, type, reset}

    if wanted == [] do
      %{}
    else
      resets = wanted |> Enum.map(fn {_id, _type, reset} -> to_string(reset) end) |> Enum.uniq()

      Repo.all(
        from n in subquery(namings(Enum.map(wanted, &elem(&1, 0)) |> Enum.uniq())),
          where:
            fragment("jsonb_typeof(?) = 'number'", n.utilization) and
              fragment("?::text", n.resets_at) in ^resets,
          distinct: [n.credential_id, n.type, fragment("?::text", n.resets_at)],
          order_by: [desc: n.seq, asc: n.rank],
          select: {n.credential_id, n.type, n.resets_at, n.utilization}
      )
      |> Map.new(fn {id, type, reset, figure} -> {{id, type, reset}, figure} end)
    end
  end

  defp ahead(unix, now) do
    case at(unix) do
      %DateTime{} = reset -> if DateTime.compare(reset, now) == :gt, do: unix
      nil -> nil
    end
  end

  @doc """
  The top bar's gauge over these credentials, per window drawn — five-hour and weekly
  (`docs/design/credentials.md` § Showing the windows):

    * `mean` — the **weighted** mean utilization of the credentials that reported one: each one's
      utilization times its plan's weight for that window, over the sum of those weights
      (`Forge.Credentials.Plans`, ticket 116), a limited credential counting as full at its own
      weight; `nil` when none reported, and then there is no gauge to draw. With every weight
      equal it is exactly the plain mean. The key stays `:mean`.
    * `reporting` of `known` — how many of those with a current window of the kind gave a
      figure, which is what the mean is over: credentials, not weight.
    * `soonest` — the earliest reset among them, which the countdown is to.

  A window no credential has a current report of is absent: there is nothing truthful to draw.
  """
  @spec gauge([String.t()], DateTime.t()) :: %{String.t() => map()}
  def gauge(ids, now \\ DateTime.utc_now()) do
    windows = windows(ids, now)
    weights = weights(Map.keys(windows))

    for type <- @gauged,
        known =
          for({id, %{^type => window}} <- windows, do: {window, weight_of(weights, id, type)}),
        known != [],
        into: %{} do
      figures = for {window, weight} <- known, figure = figure(window), do: {figure, weight}

      {type,
       %{
         mean: weighted_mean(figures),
         reporting: length(figures),
         known: length(known),
         soonest:
           known |> Enum.map(fn {window, _weight} -> window.resets_at end) |> Enum.min(DateTime)
       }}
    end
  end

  defp weighted_mean([]), do: nil

  # Each weight is divided by the smallest in the set first, so that equal weights — 5 and 5, 6.25
  # and 6.25 — become exactly 1.0 and the figure is the plain mean to the last digit, not a hair under
  # it (two Ultras at 100 % and 99 % would otherwise draw 99 % where the plain mean draws 100 %).
  # Weights are above 0 (`Plans`), so the smallest is never 0.
  defp weighted_mean(figures) do
    smallest = figures |> Enum.map(&elem(&1, 1)) |> Enum.min()
    scaled = for {figure, weight} <- figures, do: {figure, weight / smallest}
    total = scaled |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    Enum.sum(for {figure, weight} <- scaled, do: figure * weight) / total
  end

  defp weight_of(weights, id, type), do: weights |> Map.get(id, %{}) |> Map.get(type, 1.0)

  @doc """
  What each of these credentials counts as in a figure over a set, by id: its weight per window type
  (`Forge.Credentials.Plans.weights/1`). For a set whose credentials are not loaded, which is
  where a weighted figure is drawn from; a credential that is not here is absent.
  """
  @spec weights([String.t()]) :: %{String.t() => %{String.t() => float()}}
  def weights([]), do: %{}

  def weights(ids) do
    Repo.all(
      from c in Credential,
        where: c.id in ^ids,
        select: struct(c, [:id, :weight_plan, :weight_five_hour, :weight_weekly])
    )
    |> Map.new(&{&1.id, Plans.weights(&1)})
  end

  # A limited window is full whatever it last said. A figure outside 0..1 is the worker's and is
  # drawn as the nearest end rather than as a gauge that overflows.
  defp figure(%{limited: true}), do: 1.0
  defp figure(%{utilization: u}) when is_number(u), do: u |> max(0) |> min(1) |> Kernel.*(1.0)
  defp figure(_unreported), do: nil

  @doc """
  The names of this user's credentials, by id — revoked ones and ones out of every pool included,
  since a chat or a run names the credential it paid with whatever has become of it since. Another
  user's credential is absent whatever its id: its name is its owner's to read
  (`docs/design/credentials.md` § Swapping a credential in place).
  """
  @spec names(User.t()) :: %{String.t() => String.t()}
  def names(%User{id: user_id}) do
    Repo.all(from c in Credential, where: c.user_id == ^user_id, select: {c.id, c.name})
    |> Map.new()
  end

  @doc "The ids of this user's live credentials — what the top bar draws away from a project."
  @spec owned_ids(User.t()) :: [String.t()]
  def owned_ids(%User{id: user_id}) do
    Repo.all(
      from c in Credential, where: c.user_id == ^user_id and is_nil(c.revoked_at), select: c.id
    )
  end

  @doc """
  The ids of the live credentials in a project's pool, whatever their harness — what the top bar
  draws on a page about that project. The caller has already decided the viewer may see the
  project; this reads nothing about who is asking.
  """
  @spec pool_ids(String.t()) :: [String.t()]
  def pool_ids(project_id) do
    Repo.all(
      from c in Credential,
        join: a in ProjectCredential,
        on: a.credential_id == c.id,
        where: a.project_id == ^project_id and is_nil(c.revoked_at),
        select: c.id
    )
  end

  # Every field here is the worker's: a `windows` that is not an object has none, and a
  # utilization that is not a number is no figure. A report whose type is missing or not a string
  # is a window of type `"unknown"` rather than no window at all, so that a blocking report still
  # blocks — the rule fails towards not spending (`docs/design/capacity.md` § Engine support).
  defp current(reports, named, carried, id, now) do
    own =
      reports
      |> Enum.sort_by(fn {seq, _payload} -> seq end)
      |> Map.new(fn {_seq, report} -> {type(report), window(report)} end)

    for type <- Enum.uniq(Map.keys(own) ++ Map.keys(named)),
        window <- open(type, merge(own[type], named[type], type, carried, id, now), now),
        into: %{},
        do: window
  end

  # What blocks is the window's own report; the figure and the reset are the newest naming of it.
  # A window that blocks keeps its own reset, which is what it blocks until — **while it blocks**:
  # a blocking report whose reset has passed, or that has none, blocks nothing (`open/3` drops it),
  # and it must not then stand in for a newer naming of the same window, which is what hid a
  # current week behind an old block (ticket 90). That is the model `limited/2` and `blocks_until/2`
  # already read, so a window is blocked here exactly where they say it is.
  defp merge(own, nil, _type, _carried, _id, _now), do: own

  defp merge(own, row, type, carried, id, now) do
    figure = fraction(row.utilization) || fraction(carried[{id, type, row.resets_at}])

    case own do
      %{limited: true, resets_at: %DateTime{} = reset} = blocking ->
        if DateTime.compare(reset, now) == :gt,
          do: %{blocking | utilization: figure},
          else: newest(figure, row)

      _permits ->
        newest(figure, row)
    end
  end

  defp newest(figure, row),
    do: %{utilization: figure, resets_at: at(row.resets_at), limited: false}

  defp type(%{"rate_limit_type" => type}) when is_binary(type), do: type
  defp type(_report), do: "unknown"

  defp fraction(value) when is_number(value), do: value
  defp fraction(_other), do: nil

  defp window(report) do
    %{
      utilization: fraction(report["utilization"]),
      resets_at: at(report["resets_at"]),
      limited: blocks?(report["status"])
    }
  end

  # Only a window still ahead of its reset is current, so this is where "until the reset" is
  # enforced for blocking too. One past it rolled over and nothing is known about the next; one
  # with no reset has no end, and a job waiting on it would be waiting on nothing.
  defp open(type, %{resets_at: %DateTime{} = at} = window, now) do
    if DateTime.compare(at, now) == :gt, do: [{type, window}], else: []
  end

  defp open(_type, _window, _now), do: []

  defp blocks?(status), do: ForgeCore.RateLimit.blocks?(status)

  # `resets_at` is the worker's integer, and `DateTime.from_unix!/1` raises on one outside the
  # calendar: a single report like that would crash every scheduler pass that read it, so it is a
  # report that says nothing, like one without a reset at all (`ForgeCore.RateLimit.at/1`).
  defp at(unix), do: ForgeCore.RateLimit.at(unix)

  # -- what a run hands back ---------------------------------------------------------------------

  @doc """
  Adds to the caller's transaction the acceptance, or the refusal, of the credential a run hands
  back changed (`docs/design/credentials.md` § A login comes back). **It runs before the run
  closes**, in the result's own transaction or the chat turn's: the run is live while it is
  asked, and a return that arrives after its run ended is the stale one the rule exists to refuse.

  Accepted only when **every** condition holds, each refused with a fixed reason and recorded as
  `credential.renewal_refused`: the job has a live run, on the worker the job is on, on a credential
  of a kind that comes back; the return opens under that worker's key *for this job* (so it is
  sealed by the worker holding the job); it passes the shape check; and it names **the same
  account** as the stored one, so a job cannot change whose account every later job on the
  credential sends its work to. An accepted return replaces the stored login, sealed with the
  Vault again, and is recorded as `credential.renewed`.

  **Neither outcome touches the job's own**: a refusal is a recorded answer and not an error, it
  keeps the stored login, and the events name the credential and the job and never the content.
  """
  @revoked "the credential was revoked"

  @spec put_renew(Multi.t(), Job.t(), term()) :: Multi.t()
  def put_renew(multi, %Job{} = job, sealed) when is_binary(sealed) do
    Multi.run(multi, :renewal, fn _repo, _changes -> {:ok, renew(job, sealed)} end)
  end

  def put_renew(multi, _job, _nothing_returned), do: multi

  defp renew(job, sealed) do
    case judge(job, sealed) do
      {:ok, credential, login} ->
        now = now()

        # Not on a revoked row, which has had its secret erased: the check in `judge/2` is on a
        # read, and a revoke can land between that and this write. **The condition here is an
        # equivalent mutant in every sequential test** — `not_revoked/1` has refused first, so
        # removing either one alone fails nothing (both were removed and watched failing the test
        # that revokes first); it is for a revoke that commits between the two statements.
        {written, _} =
          Repo.update_all(
            from(c in Credential, where: c.id == ^credential.id and is_nil(c.revoked_at)),
            set: [secret: Credential.seal(login), renewed_at: now, updated_at: now]
          )

        if written == 1 do
          renewal_event("credential.renewed", job, credential.id, nil)
          :accepted
        else
          renewal_event("credential.renewal_refused", job, credential.id, @revoked)
          {:refused, @revoked}
        end

      {:refused, credential_id, reason} ->
        renewal_event("credential.renewal_refused", job, credential_id, reason)
        {:refused, reason}
    end
  end

  defp judge(job, sealed) do
    with {:ok, run, credential} <- live_run(job),
         :ok <- on_this_worker(run, job),
         :ok <- comes_back(credential),
         :ok <- not_revoked(credential),
         {:ok, login} <- open_return(job, sealed),
         :ok <- shaped(credential, login),
         :ok <- same_account(credential, login) do
      {:ok, credential, login}
    else
      {:refused, reason} -> {:refused, nil, reason}
      {:refused, credential_id, reason} -> {:refused, credential_id, reason}
    end
  end

  # Not the latest run of the job but the live one: a run that has ended is no one's to renew.
  defp live_run(job) do
    case Repo.one(
           from r in Run,
             join: c in Credential,
             on: c.id == r.credential_id,
             where: r.job_id == ^job.id and is_nil(r.finished_at),
             order_by: [desc: r.started_at, desc: r.inserted_at],
             limit: 1,
             select: {r, c}
         ) do
      {run, credential} -> {:ok, run, credential}
      nil -> {:refused, "the job has no live run on a credential"}
    end
  end

  defp on_this_worker(%Run{worker_id: worker_id}, %Job{worker_id: worker_id})
       when is_binary(worker_id),
       do: :ok

  defp on_this_worker(_run, _job), do: {:refused, "the run is not on the job's worker"}

  # A revoke erases the secret, and a run that was holding the login when it happened must not put
  # a live one back: the owner took it away.
  defp not_revoked(%Credential{revoked_at: nil}), do: :ok
  defp not_revoked(credential), do: {:refused, credential.id, @revoked}

  defp comes_back(credential) do
    if Harness.traits(credential.harness, credential.kind).returns,
      do: :ok,
      else: {:refused, credential.id, "this kind of credential does not come back"}
  end

  defp open_return(%Job{worker_id: worker_id, id: job_id}, sealed) do
    with %Worker{token_hash: hash} when is_binary(hash) <- Repo.get(Worker, worker_id),
         {:ok, login} <- ForgeCore.Job.Credential.open(sealed, hash, job_id, :return) do
      {:ok, login}
    else
      _unopenable -> {:refused, "not sealed by the job's worker for this job"}
    end
  end

  defp shaped(credential, login) do
    {:ok, driver} = Harness.driver(credential.harness)

    case driver.check(credential.kind, %{"token" => login}) do
      {:ok, _} -> :ok
      {:error, _fixed_phrase} -> {:refused, credential.id, "not a login of the right shape"}
    end
  end

  defp same_account(credential, login) do
    stored = Repo.one(from c in Credential, where: c.id == ^credential.id, select: c.account_id)
    {:ok, driver} = Harness.driver(credential.harness)
    returned = Harness.attributes(driver, credential.kind, %{"token" => login})[:account_id]

    if is_binary(stored) and stored == returned,
      do: :ok,
      else: {:refused, credential.id, "names a different account"}
  end

  defp renewal_event(type, job, credential_id, reason) do
    payload = %{"credential_id" => credential_id, "job_id" => job.id}
    payload = if reason, do: Map.put(payload, "reason", reason), else: payload

    {:ok, _event} =
      Events.append(type, :system, %{ticket_id: job.ticket_id, job_id: job.id, payload: payload})
  end

  @doc """
  The credential as the worker receives it: harness, kind, and the secret sealed for that worker
  and that job (`ForgeCore.Job.Credential`). The Vault is opened and the secret sealed again in
  this one function, so the plaintext is never in an assignment, a message or a process state.
  """
  @spec for_wire(Credential.t(), Worker.t(), String.t()) :: {:ok, map()} | {:error, :unreadable}
  def for_wire(%Credential{id: id} = credential, %Worker{token_hash: token_hash}, job_id) do
    sealed = Repo.one(from c in Credential, where: c.id == ^id, select: c.secret)

    case Credential.open(sealed) do
      {:ok, %{"token" => secret}} ->
        {:ok,
         %{
           "harness" => credential.harness,
           "kind" => credential.kind,
           "sealed" => ForgeCore.Job.Credential.seal(secret, token_hash, job_id)
         }}

      _unreadable ->
        {:error, :unreadable}
    end
  end

  @doc """
  The models the credentials in a project's pool may use, each once — what a model picker for
  that project offers (`docs/design/credentials.md` § Checked on save). None for no project.
  """
  @spec models(String.t() | nil) :: [%{id: String.t(), name: String.t()}]
  def models(nil), do: []

  def models(project_id) do
    Repo.all(
      from c in Credential,
        join: a in ProjectCredential,
        on: a.credential_id == c.id,
        where: a.project_id == ^project_id and is_nil(c.revoked_at),
        select: c.models
    )
    |> Enum.flat_map(&(&1 || []))
    |> Enum.flat_map(fn
      %{"id" => id} = model when is_binary(id) -> [%{id: id, name: model["name"] || id}]
      _other -> []
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp member(%User{} = user, project_id) do
    with {:ok, id} <- Ecto.UUID.cast(project_id),
         role when not is_nil(role) <- Projects.role(%Forge.Projects.Project{id: id}, user) do
      :ok
    else
      _not_a_member -> {:error, :not_a_member}
    end
  end

  @doc "Whether this credential has been revoked."
  @spec revoked?(Credential.t()) :: boolean()
  def revoked?(%Credential{revoked_at: revoked_at}), do: not is_nil(revoked_at)

  # What the event log may say about a credential: which one, never what it is.
  defp describe(%Credential{} = c),
    do: %{"credential_id" => c.id, "name" => c.name, "harness" => c.harness, "kind" => c.kind}

  defp cast_id(nil), do: :error
  defp cast_id(id), do: Ecto.UUID.cast(id)

  defp stringify(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp now, do: DateTime.utc_now(:second)
end
