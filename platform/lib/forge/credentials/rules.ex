defmodule Forge.Credentials.Rules do
  @moduledoc """
  A person's credential rules and rulesets, and which ruleset each credential follows
  (`docs/design/credentials.md` § Rules and rulesets).

  **Every function that takes an id takes the acting user and reads the row scoped to them.** An id
  that is not theirs — somebody else's rule, ruleset or credential, or none — answers `:not_found`
  and changes nothing, so the answer says nothing about what is on the node. There is no node-admin
  path. The system's read of rulesets (`for_credentials/1`, which the pick and `now_lines/4` use) takes no user and is
  never the answer to a request.

  The guard is here and not in the changesets, because the rule is about the caller; the database's
  composite keys (`user_id` in every reference) are what is left if this guard is ever wrong.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.{Changeset, Multi}
  alias Forge.Accounts.User
  alias Forge.Credentials.{Condition, Credential, Priority, Rule, Ruleset, RulesetRule}
  alias Forge.{Events, Projects, Repo}

  @name_max 100

  @type errors :: %{String.t() => String.t()}

  # -- reading -------------------------------------------------------------------------------

  @doc "This user's rules by name, each with the rulesets that hold it (`%{id:, name:}`)."
  @spec list_rules(User.t()) :: [
          %{rule: Rule.t(), rulesets: [%{id: String.t(), name: String.t()}]}
        ]
  def list_rules(%User{id: user_id}) do
    rules =
      Repo.all(from r in Rule, where: r.user_id == ^user_id, order_by: [asc: r.name, asc: r.id])

    holders = holders(Enum.map(rules, & &1.id))
    Enum.map(rules, &%{rule: &1, rulesets: Map.get(holders, &1.id, [])})
  end

  @doc "A rule of this user's, as `list_rules/1` gives it, or nil. Never another user's."
  @spec get_rule(User.t(), String.t() | nil) :: map() | nil
  def get_rule(%User{id: user_id}, id) do
    with {:ok, id} <- cast(id),
         %Rule{} = rule <- Repo.one(from r in Rule, where: r.id == ^id and r.user_id == ^user_id) do
      %{rule: rule, rulesets: holders([rule.id]) |> Map.get(rule.id, [])}
    else
      _none -> nil
    end
  end

  @doc """
  This user's rulesets by name, each with its rules in order and the live credentials that follow it
  (`%{id:, name:}`).
  """
  @spec list_rulesets(User.t()) :: [
          %{
            ruleset: Ruleset.t(),
            rules: [Rule.t()],
            credentials: [%{id: String.t(), name: String.t()}]
          }
        ]
  def list_rulesets(%User{id: user_id}) do
    rulesets =
      Repo.all(
        from s in Ruleset, where: s.user_id == ^user_id, order_by: [asc: s.name, asc: s.id]
      )

    ids = Enum.map(rulesets, & &1.id)
    rules = rules_of(ids)
    followers = followers(ids)

    Enum.map(
      rulesets,
      &%{
        ruleset: &1,
        rules: Map.get(rules, &1.id, []),
        credentials: Map.get(followers, &1.id, [])
      }
    )
  end

  @doc "A ruleset of this user's, as `list_rulesets/1` gives it, or nil. Never another user's."
  @spec get_ruleset(User.t(), String.t() | nil) :: map() | nil
  def get_ruleset(%User{id: user_id}, id) do
    with {:ok, id} <- cast(id),
         %Ruleset{} = ruleset <-
           Repo.one(from s in Ruleset, where: s.id == ^id and s.user_id == ^user_id) do
      %{
        ruleset: ruleset,
        rules: rules_of([id]) |> Map.get(id, []),
        credentials: followers([id]) |> Map.get(id, [])
      }
    else
      _none -> nil
    end
  end

  defp holders([]), do: %{}

  defp holders(rule_ids) do
    Repo.all(
      from rr in RulesetRule,
        join: s in Ruleset,
        on: s.id == rr.ruleset_id,
        where: rr.rule_id in ^rule_ids,
        order_by: [asc: s.name],
        select: {rr.rule_id, %{id: s.id, name: s.name}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp rules_of([]), do: %{}

  defp rules_of(ruleset_ids) do
    Repo.all(
      from rr in RulesetRule,
        join: r in Rule,
        on: r.id == rr.rule_id,
        where: rr.ruleset_id in ^ruleset_ids,
        order_by: [asc: rr.position],
        select: {rr.ruleset_id, r}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp followers([]), do: %{}

  defp followers(ruleset_ids) do
    Repo.all(
      from c in Credential,
        where: c.ruleset_id in ^ruleset_ids and is_nil(c.revoked_at),
        order_by: [asc: c.name],
        select: {c.ruleset_id, %{id: c.id, name: c.name}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  The rules each of these credentials follows, in order, by credential id; a credential with no
  ruleset, or an empty one, is absent. **The system's read, for the pick**: one query, scoped to
  nobody because the credentials were chosen by the pool and the answer never reaches a person.
  """
  @spec for_credentials([String.t()]) :: %{String.t() => [Rule.t()]}
  def for_credentials([]), do: %{}

  def for_credentials(ids) do
    Repo.all(
      from c in Credential,
        join: rr in RulesetRule,
        on: rr.ruleset_id == c.ruleset_id,
        join: r in Rule,
        on: r.id == rr.rule_id,
        where: c.id in ^ids,
        order_by: [asc: rr.position],
        select: {c.id, r}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # -- rules ---------------------------------------------------------------------------------

  @doc """
  Makes a rule of the user's from a form's fields: `name`, the condition's fields (`kind` and what
  that kind reads, `Forge.Credentials.Condition.parse/2`) and the effect, `effect` of `priority` or
  `off` and `priority` 0–99. A refused value is `{:error, %{field => message}}` and stores nothing.
  """
  @spec create_rule(User.t(), map()) :: {:ok, Rule.t()} | {:error, errors()}
  def create_rule(%User{} = user, params) do
    with {:ok, attrs} <- rule_attrs(user, params) do
      changeset =
        %Rule{user_id: user.id} |> Changeset.change(attrs) |> unique(:credential_rules)

      Multi.new()
      |> Multi.insert(:rule, changeset)
      |> Events.log(:event, "credential_rule.created", {:user, user.id}, fn %{rule: rule} ->
        %{payload: %{"rule_id" => rule.id, "new" => rule_content(rule)}}
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{rule: rule}} -> {:ok, rule}
        {:error, :rule, changeset, _changes} -> {:error, errors(changeset)}
      end
    end
  end

  @doc "Changes a rule of the user's. Every ruleset that holds it reads the change from the next pick."
  @spec update_rule(User.t(), String.t(), map()) ::
          {:ok, Rule.t()} | {:error, :not_found | errors()}
  def update_rule(%User{} = user, id, params) do
    with %{rule: old} <- get_rule(user, id) || {:error, :not_found},
         {:ok, attrs} <- rule_attrs(user, params) do
      changeset = old |> Changeset.change(attrs) |> unique(:credential_rules)

      Multi.new()
      |> Multi.update(:rule, changeset)
      |> log_if_changed(changeset, "credential_rule.changed", user, fn rule ->
        %{"rule_id" => rule.id, "old" => rule_content(old), "new" => rule_content(rule)}
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{rule: rule}} -> {:ok, rule}
        {:error, :rule, changeset, _changes} -> {:error, errors(changeset)}
      end
    end
  end

  @doc """
  Deletes a rule of the user's. **A rule that is in a ruleset is refused**, `{:error, {:in_use,
  ruleset_names}}`, and nothing is deleted or detached: a shared rule could change how credentials
  the person is not looking at are spent. The check is made before the transaction, and the foreign
  key is what holds when a ruleset takes the rule in between.
  """
  @spec delete_rule(User.t(), String.t()) ::
          {:ok, Rule.t()} | {:error, :not_found | {:in_use, [String.t()]}}
  def delete_rule(%User{} = user, id) do
    with %{rule: rule, rulesets: held} <- get_rule(user, id) || {:error, :not_found},
         [] <- held do
      Multi.new()
      |> Multi.delete(
        :rule,
        rule |> Changeset.change() |> in_use_constraint(:credential_ruleset_rules_rule_fkey)
      )
      |> Events.log(:event, "credential_rule.deleted", {:user, user.id}, %{
        payload: %{"rule_id" => rule.id, "old" => rule_content(rule)}
      })
      |> Repo.transaction()
      |> case do
        {:ok, %{rule: rule}} -> {:ok, rule}
        {:error, :rule, _changeset, _changes} -> {:error, {:in_use, names_holding(user, rule.id)}}
      end
    else
      {:error, :not_found} -> {:error, :not_found}
      held when is_list(held) -> {:error, {:in_use, Enum.map(held, & &1.name)}}
    end
  end

  defp names_holding(user, rule_id) do
    case get_rule(user, rule_id) do
      %{rulesets: held} -> Enum.map(held, & &1.name)
      nil -> []
    end
  end

  defp rule_attrs(user, params) do
    name = name(params["name"])
    condition = Condition.parse(params, member_project_ids(user))
    effect = effect(params)

    errors =
      [name, condition, effect]
      |> Enum.flat_map(fn
        {:error, errors} -> [errors]
        {:ok, _value} -> []
      end)
      |> Enum.reduce(%{}, &Map.merge(&2, &1))

    if errors == %{} do
      {:ok, name} = name
      {:ok, condition} = condition
      {:ok, effect} = effect
      {:ok, Map.merge(%{name: name, condition: condition}, effect)}
    else
      {:error, errors}
    end
  end

  defp effect(%{"effect" => "off"}), do: {:ok, %{off: true, priority: nil}}

  defp effect(params) do
    case Integer.parse(String.trim(to_string(params["priority"] || ""))) do
      {n, ""} when n in 0..99 -> {:ok, %{off: false, priority: n}}
      _other -> {:error, %{"priority" => "must be a whole number from 0 to 99"}}
    end
  end

  defp name(value) do
    name = String.trim(to_string(value || ""))

    cond do
      name == "" ->
        {:error, %{"name" => "can't be blank"}}

      String.length(name) > @name_max ->
        {:error, %{"name" => "must be at most #{@name_max} characters"}}

      true ->
        {:ok, name}
    end
  end

  # The projects the owner is in *now*: the only ones a project condition may name when saved. The
  # model is `Forge.Credentials.assign/3`'s membership check, `Projects.role/2`.
  defp member_project_ids(%User{} = user) do
    for project <- Projects.list(user), Projects.role(project, user) != nil, do: project.id
  end

  defp rule_content(%Rule{} = rule),
    do: %{
      "name" => rule.name,
      "condition" => rule.condition,
      "effect" => Priority.effect_text(rule)
    }

  # -- rulesets ------------------------------------------------------------------------------

  @doc """
  Makes a ruleset of the user's: a `name`, and `rules`, the ids of their rules in order. A rule that
  is not theirs is `{:error, :not_found}` and nothing is made; one named twice is refused.
  """
  @spec create_ruleset(User.t(), map()) :: {:ok, Ruleset.t()} | {:error, :not_found | errors()}
  def create_ruleset(%User{} = user, params) do
    with {:ok, name} <- name(params["name"]),
         {:ok, rules} <- own_rules(user, params["rules"]) do
      changeset =
        %Ruleset{user_id: user.id}
        |> Changeset.change(name: name)
        |> unique(:credential_rulesets)

      Multi.new()
      |> Multi.insert(:ruleset, changeset)
      |> Multi.run(:entries, fn repo, %{ruleset: ruleset} ->
        {:ok, put_entries(repo, ruleset, rules)}
      end)
      |> Events.log(:event, "credential_ruleset.created", {:user, user.id}, fn %{ruleset: ruleset} ->
        %{payload: %{"ruleset_id" => ruleset.id, "new" => ruleset_content(name, rules)}}
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{ruleset: ruleset}} -> {:ok, ruleset}
        {:error, :ruleset, changeset, _changes} -> {:error, errors(changeset)}
      end
    end
  end

  @doc """
  Changes a ruleset of the user's: its `name` and `rules`, the ids of their rules in order, written
  as given. Every credential that follows it reads the change from the next pick.
  """
  @spec update_ruleset(User.t(), String.t(), map()) ::
          {:ok, Ruleset.t()} | {:error, :not_found | errors()}
  def update_ruleset(%User{} = user, id, params) do
    with %{ruleset: old, rules: old_rules} <- get_ruleset(user, id) || {:error, :not_found},
         {:ok, name} <- name(params["name"]),
         {:ok, rules} <- own_rules(user, params["rules"]) do
      changeset =
        old |> Changeset.change(name: name) |> unique(:credential_rulesets)

      Multi.new()
      |> Multi.update(:ruleset, changeset)
      |> Multi.delete_all(:cleared, from(rr in RulesetRule, where: rr.ruleset_id == ^old.id))
      |> Multi.run(:entries, fn repo, _changes -> {:ok, put_entries(repo, old, rules)} end)
      |> log_ruleset_change(user, old, old_rules, name, rules)
      |> Repo.transaction()
      |> case do
        {:ok, %{ruleset: ruleset}} -> {:ok, ruleset}
        {:error, :ruleset, changeset, _changes} -> {:error, errors(changeset)}
      end
    end
  end

  defp log_ruleset_change(multi, user, old, old_rules, name, rules) do
    before_content = ruleset_content(old.name, old_rules)
    after_content = ruleset_content(name, rules)

    if before_content == after_content do
      multi
    else
      Events.log(multi, :event, "credential_ruleset.changed", {:user, user.id}, %{
        payload: %{"ruleset_id" => old.id, "old" => before_content, "new" => after_content}
      })
    end
  end

  @doc """
  Deletes a ruleset of the user's. **One that a credential follows is refused**, `{:error,
  {:in_use, credential_names}}`, and nothing is deleted or detached.
  """
  @spec delete_ruleset(User.t(), String.t()) ::
          {:ok, Ruleset.t()} | {:error, :not_found | {:in_use, [String.t()]}}
  def delete_ruleset(%User{} = user, id) do
    with %{ruleset: ruleset, rules: rules, credentials: followers} <-
           get_ruleset(user, id) || {:error, :not_found},
         [] <- followers do
      Multi.new()
      |> Multi.delete(
        :ruleset,
        ruleset |> Changeset.change() |> in_use_constraint(:credentials_ruleset_fkey)
      )
      |> Events.log(:event, "credential_ruleset.deleted", {:user, user.id}, %{
        payload: %{"ruleset_id" => ruleset.id, "old" => ruleset_content(ruleset.name, rules)}
      })
      |> Repo.transaction()
      |> case do
        {:ok, %{ruleset: ruleset}} ->
          {:ok, ruleset}

        {:error, :ruleset, _changeset, _changes} ->
          {:error, {:in_use, names_following(user, ruleset.id)}}
      end
    else
      {:error, :not_found} -> {:error, :not_found}
      followers when is_list(followers) -> {:error, {:in_use, Enum.map(followers, & &1.name)}}
    end
  end

  defp names_following(user, ruleset_id) do
    case get_ruleset(user, ruleset_id) do
      %{credentials: followers} -> Enum.map(followers, & &1.name)
      nil -> []
    end
  end

  # The rules named, in the order given, every one the user's and each once. A rule that is not the
  # user's is `:not_found`, as an id of somebody else's is everywhere here.
  #
  # Ids are read as the database reads them (`Ecto.UUID.cast/1`, which accepts upper case), and
  # looked up in that form, so that the form a person's id arrives in is not what decides.
  defp own_rules(%User{id: user_id}, ids) do
    casts = ids |> List.wrap() |> Enum.map(&cast/1)
    ids = for {:ok, id} <- casts, do: id

    cond do
      :error in casts ->
        {:error, :not_found}

      length(Enum.uniq(ids)) != length(ids) ->
        {:error, %{"rules" => "a rule can be in a ruleset only once"}}

      true ->
        found =
          Repo.all(from r in Rule, where: r.id in ^ids and r.user_id == ^user_id)
          |> Map.new(&{&1.id, &1})

        if map_size(found) == length(ids),
          do: {:ok, Enum.map(ids, &Map.fetch!(found, &1))},
          else: {:error, :not_found}
    end
  end

  defp put_entries(_repo, _ruleset, []), do: 0

  defp put_entries(repo, %Ruleset{id: id, user_id: user_id}, rules) do
    entries =
      rules
      |> Enum.with_index(1)
      |> Enum.map(fn {rule, position} ->
        %{ruleset_id: id, rule_id: rule.id, user_id: user_id, position: position}
      end)

    {count, _} = repo.insert_all(RulesetRule, entries)
    count
  end

  defp ruleset_content(name, rules),
    do: %{"name" => name, "rules" => Enum.map(rules, &%{"id" => &1.id, "name" => &1.name})}

  # -- following -----------------------------------------------------------------------------

  @doc """
  Makes `credential_id` follow `ruleset_id`, or none when it is nil. **The credential and the ruleset
  must both be the caller's**, and the credential not revoked: otherwise `{:error, :not_found}` and
  nothing changes. Recorded as `credential.ruleset_changed` when it is a change.
  """
  @spec follow(User.t(), String.t(), String.t() | nil) ::
          {:ok, Credential.t()} | {:error, :not_found}
  def follow(%User{} = user, credential_id, ruleset_id) do
    with %Credential{revoked_at: nil} = credential <- Forge.Credentials.get(user, credential_id),
         {:ok, ruleset} <- own_ruleset(user, ruleset_id) do
      old = credential.ruleset_id && Repo.get(Ruleset, credential.ruleset_id)

      if credential.ruleset_id == (ruleset && ruleset.id) do
        {:ok, credential}
      else
        change(user, credential, old, ruleset)
      end
    else
      _not_found -> {:error, :not_found}
    end
  end

  defp change(user, credential, old, ruleset) do
    Multi.new()
    |> Multi.update(:credential, Changeset.change(credential, ruleset_id: ruleset && ruleset.id))
    |> Events.log(:event, "credential.ruleset_changed", {:user, user.id}, %{
      payload: %{
        "credential_id" => credential.id,
        "name" => credential.name,
        "old" => described(old),
        "new" => described(ruleset)
      }
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{credential: credential}} -> {:ok, credential}
      {:error, _step, _reason, _changes} -> {:error, :not_found}
    end
  end

  defp described(nil), do: nil
  defp described(%Ruleset{} = ruleset), do: %{"ruleset_id" => ruleset.id, "name" => ruleset.name}

  defp own_ruleset(_user, nil), do: {:ok, nil}
  defp own_ruleset(_user, ""), do: {:ok, nil}

  defp own_ruleset(user, id) do
    case get_ruleset(user, id) do
      %{ruleset: ruleset} -> {:ok, ruleset}
      nil -> :error
    end
  end

  # -- the You page --------------------------------------------------------------------------

  @doc """
  The *now* line of each of these credentials, by id, for its owner's page
  (`docs/design/ui.md` § Account settings): its priority now and the rule that set it, or the cases
  when it depends on the work. `context` holds what the page has already read: `:funds` (credential
  id to the projects it funds), `:windows` and `:spent`, both as `Credentials` gives them, and
  `:names`, project id to name. Credentials that are not the user's, or are revoked, have no line.
  Each is `%{text: line, off?: whether any of the work it names is switched off, foot: the line as a
  card on `/usage` says it, all_off: the names of the rules when every kind of work is off, else nil}`,
  so that the page draws *off* in the warning colour from what was decided and not from the words of
  the line.
  """
  @spec now_lines(User.t(), [Credential.t()], map(), DateTime.t()) ::
          %{
            String.t() => %{
              text: String.t(),
              off?: boolean(),
              foot: String.t(),
              all_off: [String.t()] | nil
            }
          }
  def now_lines(%User{id: user_id}, credentials, context, now) do
    live = Enum.filter(credentials, &(&1.user_id == user_id and is_nil(&1.revoked_at)))
    rules = for_credentials(Enum.map(live, & &1.id))
    names = context[:names] || %{}

    Map.new(live, fn credential ->
      facts = %{
        now: now,
        windows: Map.get(context[:windows] || %{}, credential.id, %{}),
        used: Map.get(context[:spent] || %{}, credential.id, 0)
      }

      own = Map.get(rules, credential.id, [])
      funded = for project <- Map.get(context[:funds] || %{}, credential.id, []), do: project.id

      cases = Priority.cases(own, facts, works(own, funded), names)

      ruleset? = credential.ruleset_id != nil

      {credential.id,
       %{
         text: Priority.line(cases, ruleset?),
         off?: Priority.off?(cases),
         # What `/usage`'s card says in its foot, and the names of the rules when every kind of
         # work is off, which is its state (`Forge.Usage.credentials/3`).
         foot: Priority.foot(cases, ruleset?),
         all_off: Priority.all_off(cases)
       }}
    end)
  end

  # The sample works: a chat and a job, in each project the credential funds (or in none, when it
  # funds none), asking for each model a rule names and for none.
  defp works(rules, project_ids) do
    models =
      for %{condition: %{"kind" => "model", "models" => models}} <- rules,
          model <- models,
          do: model

    for chat? <- [true, false],
        project_id <- if(project_ids == [], do: [nil], else: project_ids),
        model <- Enum.uniq(models) ++ [nil] do
      %{chat?: chat?, project_id: project_id, model: model}
    end
  end

  # -- plumbing ------------------------------------------------------------------------------

  defp log_if_changed(multi, changeset, type, user, payload) do
    if changeset.changes == %{} do
      multi
    else
      Events.log(multi, :event, type, {:user, user.id}, fn %{rule: rule} ->
        %{payload: payload.(rule)}
      end)
    end
  end

  defp unique(changeset, table) do
    Changeset.unique_constraint(changeset, :name,
      name: :"#{table}_user_id_name_index",
      message: "is already one of yours"
    )
  end

  defp in_use_constraint(changeset, name),
    do: Changeset.foreign_key_constraint(changeset, :id, name: name, message: "is in use")

  defp errors(%Changeset{} = changeset) do
    changeset
    |> Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Map.new(fn {field, [message | _]} -> {Atom.to_string(field), message} end)
  end

  defp cast(nil), do: :error
  defp cast(id), do: Ecto.UUID.cast(id)
end
