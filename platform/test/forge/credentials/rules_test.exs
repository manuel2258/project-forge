defmodule Forge.Credentials.RulesTest do
  @moduledoc """
  A person's credential rules and rulesets (`docs/design/credentials.md` § Rules and rulesets): that
  they are the owner's alone in every read and every write, that what is in use cannot be deleted,
  what each change records, and the pick reading them.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures

  import Forge.ForgeFixtures,
    only: [
      chat_fixture: 1,
      credential_fixture: 1,
      credential_fixture: 2,
      join!: 3,
      pool!: 2,
      project_fixture: 0,
      run!: 2
    ]

  alias Forge.Credentials
  alias Forge.Credentials.{Condition, Credential, Rule, Rules, Ruleset, RulesetRule}
  alias Forge.Events.Event

  # A Sunday, at noon.
  @now ~U[2026-09-20 12:00:00Z]

  setup do
    %{user: user_fixture(), stranger: user_fixture()}
  end

  defp always(extra),
    do: Map.merge(%{"kind" => "always", "effect" => "priority", "priority" => "0"}, extra)

  defp weekend_off(name),
    do: %{"name" => name, "kind" => "days", "days" => ["6", "7"], "effect" => "off"}

  defp rule!(user, name, params \\ %{}) do
    {:ok, rule} = Rules.create_rule(user, Map.merge(always(%{"name" => name}), params))
    rule
  end

  defp ruleset!(user, name, rules) do
    {:ok, ruleset} =
      Rules.create_ruleset(user, %{"name" => name, "rules" => Enum.map(rules, & &1.id)})

    ruleset
  end

  defp events(prefix) do
    Repo.all(from e in Event, where: like(e.type, ^"#{prefix}%"), order_by: [asc: e.seq])
  end

  defp counts do
    {Repo.aggregate(Rule, :count), Repo.aggregate(Ruleset, :count),
     Repo.aggregate(RulesetRule, :count), Repo.aggregate(Event, :count)}
  end

  describe "a rule" do
    test "is made from a form, with its condition and effect", %{user: user} do
      assert {:ok, rule} = Rules.create_rule(user, weekend_off("weekend-off"))
      assert rule.name == "weekend-off"
      assert rule.off
      assert rule.priority == nil
      assert rule.condition == %{"kind" => "days", "days" => [6, 7]}

      assert {:ok, ranked} =
               Rules.create_rule(user, always(%{"name" => "default", "priority" => "7"}))

      refute ranked.off
      assert ranked.priority == 7
    end

    test "refuses what is not valid, by field, and stores nothing", %{user: user} do
      before = counts()

      assert {:error, %{"name" => _}} = Rules.create_rule(user, always(%{"name" => "  "}))

      assert {:error, %{"name" => "must be at most 100 characters"}} =
               Rules.create_rule(user, always(%{"name" => String.duplicate("n", 101)}))

      assert {:error, %{"priority" => _}} =
               Rules.create_rule(user, always(%{"name" => "x", "priority" => "100"}))

      assert {:error, %{"priority" => _}} =
               Rules.create_rule(user, always(%{"name" => "x", "priority" => "-1"}))

      assert {:error, %{"priority" => _}} =
               Rules.create_rule(user, always(%{"name" => "x", "priority" => ""}))

      assert {:error, %{"within" => _, "name" => _}} =
               Rules.create_rule(user, %{
                 "name" => "",
                 "kind" => "resets_within",
                 "within" => "9d",
                 "effect" => "off"
               })

      assert counts() == before
    end

    test "accepts the highest legal values: a name of 100 characters and priority 99", %{
      user: user
    } do
      name = String.duplicate("n", 100)
      assert {:ok, rule} = Rules.create_rule(user, always(%{"name" => name, "priority" => "99"}))
      assert rule.name == name and rule.priority == 99

      assert {:ok, zero} = Rules.create_rule(user, always(%{"name" => "zero", "priority" => "0"}))
      assert zero.priority == 0
    end

    test "takes a name once among the owner's, but another owner may use it", %{
      user: user,
      stranger: stranger
    } do
      rule!(user, "same")
      assert {:error, %{"name" => message}} = Rules.create_rule(user, always(%{"name" => "same"}))
      assert message =~ "already"
      assert {:ok, _} = Rules.create_rule(stranger, always(%{"name" => "same"}))
    end

    test "names a project only when its owner is in it", %{user: user} do
      inside = project_fixture() |> join!(user, :member)
      outside = project_fixture()
      params = %{"name" => "p", "kind" => "project", "projects" => [inside.id], "effect" => "off"}

      assert {:ok, _} = Rules.create_rule(user, params)

      assert {:error, %{"projects" => _}} =
               Rules.create_rule(user, %{params | "name" => "q", "projects" => [outside.id]})

      assert {:error, %{"projects" => _}} =
               Rules.create_rule(user, %{
                 params
                 | "name" => "r",
                   "projects" => [inside.id, outside.id]
               })
    end

    test "changes, and says what it was and is", %{user: user} do
      rule = rule!(user, "r", %{"priority" => "1"})

      assert {:ok, changed} =
               Rules.update_rule(user, rule.id, always(%{"name" => "renamed", "priority" => "2"}))

      assert changed.name == "renamed" and changed.priority == 2

      assert [_created, %Event{payload: payload, actor: actor, project_id: nil, ticket_id: nil}] =
               events("credential_rule.")

      assert payload["old"]["name"] == "r" and payload["old"]["effect"] == "priority 1"
      assert payload["new"]["name"] == "renamed" and payload["new"]["effect"] == "priority 2"
      assert payload["rule_id"] == rule.id
      assert actor == %{"kind" => "user", "id" => user.id}
    end

    test "an unchanged save records nothing", %{user: user} do
      rule = rule!(user, "r")
      before = Repo.aggregate(Event, :count)
      assert {:ok, _} = Rules.update_rule(user, rule.id, always(%{"name" => "r"}))
      assert Repo.aggregate(Event, :count) == before
    end

    test "is deleted, and the deletion recorded with what it was", %{user: user} do
      rule = rule!(user, "gone")
      assert {:ok, _} = Rules.delete_rule(user, rule.id)
      assert Repo.get(Rule, rule.id) == nil

      assert [
               _created,
               %Event{type: "credential_rule.deleted", payload: %{"old" => %{"name" => "gone"}}}
             ] = events("credential_rule.")
    end

    test "is refused deletion while a ruleset holds it, naming the rulesets", %{user: user} do
      rule = rule!(user, "shared")
      ruleset!(user, "b-set", [rule])
      ruleset!(user, "a-set", [rule])
      before = counts()

      assert Rules.delete_rule(user, rule.id) == {:error, {:in_use, ["a-set", "b-set"]}}
      assert counts() == before
      assert Repo.get(Rule, rule.id)
    end

    test "a rule in two rulesets lists both, and a change reaches both", %{user: user} do
      rule = rule!(user, "shared", %{"priority" => "3"})
      one = ruleset!(user, "one", [rule])
      two = ruleset!(user, "two", [rule])
      %{rulesets: held} = Rules.get_rule(user, rule.id)
      assert Enum.map(held, & &1.name) == ["one", "two"]

      {:ok, _} =
        Rules.update_rule(user, rule.id, always(%{"name" => "shared", "priority" => "9"}))

      assert [%{rules: [%{priority: 9}]}] =
               Rules.list_rulesets(user) |> Enum.filter(&(&1.ruleset.id == one.id))

      assert [%{rules: [%{priority: 9}]}] =
               Rules.list_rulesets(user) |> Enum.filter(&(&1.ruleset.id == two.id))
    end
  end

  describe "a ruleset" do
    test "holds its owner's rules in the order given", %{user: user} do
      [a, b, c] = for n <- ~w(a b c), do: rule!(user, n)
      ruleset = ruleset!(user, "set", [c, a, b])
      assert %{rules: rules} = Rules.get_ruleset(user, ruleset.id)
      assert Enum.map(rules, & &1.name) == ["c", "a", "b"]

      assert {:ok, _} =
               Rules.update_ruleset(user, ruleset.id, %{"name" => "set", "rules" => [b.id, c.id]})

      assert %{rules: rules} = Rules.get_ruleset(user, ruleset.id)
      assert Enum.map(rules, & &1.name) == ["b", "c"]
    end

    test "takes a rule once, and refuses what it cannot take without changing anything", %{
      user: user
    } do
      rule = rule!(user, "r")
      ruleset = ruleset!(user, "set", [rule])
      before = counts()

      assert {:error, %{"rules" => _}} =
               Rules.create_ruleset(user, %{"name" => "dup", "rules" => [rule.id, rule.id]})

      assert {:error, %{"name" => _}} = Rules.create_ruleset(user, %{"name" => "", "rules" => []})

      assert {:error, %{"name" => _}} =
               Rules.create_ruleset(user, %{"name" => "set", "rules" => []})

      assert {:error, %{"rules" => _}} =
               Rules.update_ruleset(user, ruleset.id, %{
                 "name" => "set",
                 "rules" => [rule.id, rule.id]
               })

      assert {:error, :not_found} =
               Rules.create_ruleset(user, %{"name" => "junk", "rules" => ["not-an-id"]})

      # An id is read as the database reads it: upper case is the same rule, so it is also twice.
      assert {:error, %{"rules" => _}} =
               Rules.create_ruleset(user, %{
                 "name" => "twice",
                 "rules" => [rule.id, String.upcase(rule.id)]
               })

      assert counts() == before
      assert %{rules: [_]} = Rules.get_ruleset(user, ruleset.id)

      assert {:ok, upper} =
               Rules.create_ruleset(user, %{
                 "name" => "upper",
                 "rules" => [String.upcase(rule.id)]
               })

      assert %{rules: [%{id: id}]} = Rules.get_ruleset(user, upper.id)
      assert id == rule.id
    end

    test "an unchanged save records nothing", %{user: user} do
      rule = rule!(user, "r")
      ruleset = ruleset!(user, "set", [rule])

      assert {:ok, _} =
               Rules.update_ruleset(user, ruleset.id, %{"name" => "set", "rules" => [rule.id]})

      assert [%{type: "credential_ruleset.created"}] = events("credential_ruleset.")
    end

    test "records its making, change and deletion with the rules in order", %{user: user} do
      [a, b] = for n <- ~w(a b), do: rule!(user, n)
      ruleset = ruleset!(user, "set", [a])

      {:ok, _} =
        Rules.update_ruleset(user, ruleset.id, %{"name" => "set2", "rules" => [b.id, a.id]})

      {:ok, _} = Rules.delete_ruleset(user, ruleset.id)

      assert [created, changed, deleted] = events("credential_ruleset.")
      assert created.type == "credential_ruleset.created"

      assert created.payload["new"] == %{
               "name" => "set",
               "rules" => [%{"id" => a.id, "name" => "a"}]
             }

      assert changed.payload["old"]["name"] == "set" and changed.payload["new"]["name"] == "set2"
      assert Enum.map(changed.payload["new"]["rules"], & &1["name"]) == ["b", "a"]
      assert deleted.payload["old"]["name"] == "set2"

      assert Enum.all?(
               [created, changed, deleted],
               &(&1.project_id == nil and &1.actor == %{"kind" => "user", "id" => user.id})
             )
    end

    test "is refused deletion while a credential follows it, naming the credentials", %{
      user: user
    } do
      ruleset = ruleset!(user, "set", [])
      credential = credential_fixture(user, name: "work-max")
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)
      before = counts()

      assert Rules.delete_ruleset(user, ruleset.id) == {:error, {:in_use, ["work-max"]}}
      assert counts() == before
      assert Repo.get!(Credential, credential.id).ruleset_id == ruleset.id
    end

    test "a deleted ruleset takes its places and not its rules", %{user: user} do
      rule = rule!(user, "r")
      ruleset = ruleset!(user, "set", [rule])
      assert {:ok, _} = Rules.delete_ruleset(user, ruleset.id)
      assert Repo.aggregate(RulesetRule, :count) == 0
      assert Repo.get(Rule, rule.id)
    end
  end

  describe "following" do
    test "is one ruleset or none, and is recorded as a change", %{user: user} do
      credential = credential_fixture(user)
      one = ruleset!(user, "one", [])
      two = ruleset!(user, "two", [])

      assert {:ok, %{ruleset_id: id}} = Rules.follow(user, credential.id, one.id)
      assert id == one.id
      assert {:ok, %{ruleset_id: id}} = Rules.follow(user, credential.id, two.id)
      assert id == two.id
      assert {:ok, %{ruleset_id: nil}} = Rules.follow(user, credential.id, nil)

      assert [first, second, third] = events("credential.ruleset_changed")
      assert first.payload["old"] == nil and first.payload["new"]["name"] == "one"
      assert second.payload["old"]["name"] == "one" and second.payload["new"]["name"] == "two"
      assert third.payload["new"] == nil

      assert Enum.all?(
               [first, second, third],
               &(&1.project_id == nil and &1.payload["credential_id"] == credential.id)
             )
    end

    test "choosing what it already follows records nothing", %{user: user} do
      credential = credential_fixture(user)
      one = ruleset!(user, "one", [])
      {:ok, _} = Rules.follow(user, credential.id, one.id)
      before = Repo.aggregate(Event, :count)
      assert {:ok, _} = Rules.follow(user, credential.id, one.id)
      assert {:ok, _} = Rules.follow(user, credential_fixture(user).id, nil)
      assert Repo.aggregate(Event, :count) == before
    end

    test "is refused for a revoked credential", %{user: user} do
      credential = credential_fixture(user)
      one = ruleset!(user, "one", [])
      {:ok, _} = Credentials.revoke(user, credential.id)
      assert Rules.follow(user, credential.id, one.id) == {:error, :not_found}
    end

    test "revoking a credential lets go of its ruleset, so the ruleset can be deleted", %{
      user: user
    } do
      credential = credential_fixture(user)
      ruleset = ruleset!(user, "one", [])
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)

      {:ok, _} = Credentials.revoke(user, credential.id)
      assert Repo.get!(Credential, credential.id).ruleset_id == nil
      assert {:ok, _} = Rules.delete_ruleset(user, ruleset.id)
    end
  end

  describe "the kinds" do
    test "the table's check names exactly the kinds the code reads" do
      %{rows: [[definition]]} =
        Repo.query!(
          "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'condition_kind'"
        )

      # The check reads `condition ->> 'kind'`: that key is not one of the kinds.
      named = ~r/'([a-z_]+)'/ |> Regex.scan(definition) |> Enum.map(&List.last/1)
      assert Enum.sort(named -- ["kind"]) == Enum.sort(Enum.map(Condition.kinds(), &elem(&1, 0)))
    end
  end

  describe "only the owner" do
    setup %{user: user, stranger: stranger} do
      rule = rule!(user, "mine")
      ruleset = ruleset!(user, "mine", [rule])
      credential = credential_fixture(user)

      %{
        rule: rule,
        ruleset: ruleset,
        credential: credential,
        theirs: credential_fixture(stranger)
      }
    end

    test "reads nothing of another's", %{stranger: stranger, rule: rule, ruleset: ruleset} do
      assert Rules.list_rules(stranger) == []
      assert Rules.list_rulesets(stranger) == []
      assert Rules.get_rule(stranger, rule.id) == nil
      assert Rules.get_ruleset(stranger, ruleset.id) == nil
      assert Rules.get_rule(stranger, "not-an-id") == nil
    end

    test "writes nothing of another's: every id is not found and nothing changes", ctx do
      %{stranger: stranger, rule: rule, ruleset: ruleset, credential: credential, theirs: theirs} =
        ctx

      own_rule = rule!(stranger, "theirs")
      own_set = ruleset!(stranger, "theirs", [own_rule])
      before = counts()

      assert Rules.update_rule(stranger, rule.id, always(%{"name" => "stolen"})) ==
               {:error, :not_found}

      assert Rules.delete_rule(stranger, rule.id) == {:error, :not_found}

      assert Rules.update_ruleset(stranger, ruleset.id, %{"name" => "stolen", "rules" => []}) ==
               {:error, :not_found}

      assert Rules.delete_ruleset(stranger, ruleset.id) == {:error, :not_found}
      assert Rules.follow(stranger, credential.id, own_set.id) == {:error, :not_found}
      assert Rules.follow(stranger, theirs.id, ruleset.id) == {:error, :not_found}

      assert Rules.create_ruleset(stranger, %{"name" => "x", "rules" => [rule.id]}) ==
               {:error, :not_found}

      assert Rules.update_ruleset(stranger, own_set.id, %{
               "name" => "x",
               "rules" => [rule.id, own_rule.id]
             }) == {:error, :not_found}

      assert counts() == before
      assert Repo.get!(Rule, rule.id).name == "mine"
      assert Repo.get!(Credential, credential.id).ruleset_id == nil
      assert Repo.get!(Credential, theirs.id).ruleset_id == nil
    end

    test "follows only its own ruleset, whoever asks", %{
      user: user,
      ruleset: ruleset,
      theirs: theirs
    } do
      assert Rules.follow(user, theirs.id, ruleset.id) == {:error, :not_found}
    end

    test "the database refuses a ruleset of somebody else's behind the guard", %{
      ruleset: ruleset,
      theirs: theirs
    } do
      assert_raise Postgrex.Error, ~r/credentials_ruleset_fkey/, fn ->
        Repo.update_all(from(c in Credential, where: c.id == ^theirs.id),
          set: [ruleset_id: ruleset.id]
        )
      end
    end

    test "the database refuses a rule of somebody else's in a ruleset", %{
      stranger: stranger,
      rule: rule
    } do
      theirs = ruleset!(stranger, "theirs", [])

      assert_raise Postgrex.Error, ~r/credential_ruleset_rules_rule_fkey/, fn ->
        Repo.insert_all(RulesetRule, [
          %{ruleset_id: theirs.id, rule_id: rule.id, user_id: stranger.id, position: 1}
        ])
      end
    end
  end

  describe "the pick" do
    setup %{user: user} do
      project = project_fixture()
      join!(project, user, :member)
      %{project: project}
    end

    defp job_in(project, attrs \\ []) do
      struct!(
        %Forge.Jobs.Job{project_id: project.id, kind: :chat},
        attrs
      )
    end

    defp credentials_in(project, user, n) do
      for i <- 1..n do
        credential = pool!(project, credential_fixture(user))

        Repo.update_all(from(c in Credential, where: c.id == ^credential.id),
          set: [inserted_at: DateTime.add(DateTime.utc_now(:second), (i - n - 1) * 60)]
        )

        credential
      end
    end

    defp follow!(user, credential, rules) do
      {:ok, _} =
        Rules.follow(
          user,
          credential.id,
          ruleset!(user, "set-#{System.unique_integer([:positive])}", rules).id
        )
    end

    test "prefers the better priority over the one that has used least", %{
      user: user,
      project: project
    } do
      [big, small] = credentials_in(project, user, 2)
      follow!(user, big, [rule!(user, "big-first", %{"priority" => "0"})])
      follow!(user, small, [rule!(user, "small-last", %{"priority" => "5"})])
      run!(chat_fixture(%{project: project}), credential: big, usage: 9_000_000, started_at: @now)

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == big.id
    end

    test "falls through when the best is off, and names the wait when all are", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)
      follow!(user, a, [rule!(user, "a-off", %{"effect" => "off"})])
      follow!(user, b, [rule!(user, "b-late", %{"priority" => "9"})])

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == b.id

      follow!(user, b, [rule!(user, "b-off", %{"effect" => "off"})])
      assert Credentials.for_job(job_in(project), @now) == {:error, :off}
    end

    test "limited beside off is its own wait, with the reset", %{user: user, project: project} do
      [a, b] = credentials_in(project, user, 2)
      follow!(user, a, [rule!(user, "a-off", %{"effect" => "off"})])
      reset = DateTime.add(@now, 3600)

      :ok =
        Forge.Jobs.record_harness_event(on_job(project, b).id, %{
          type: "job.harness.rate_limit",
          payload: %{
            status: "rejected",
            resets_at: DateTime.to_unix(reset),
            rate_limit_type: "five_hour"
          }
        })

      assert Credentials.for_job(job_in(project), @now) == {:error, {:limited_or_off, reset}}
    end

    defp on_job(project, credential) do
      job = chat_fixture(%{project: project})

      Repo.update_all(from(j in Forge.Jobs.Job, where: j.id == ^job.id),
        set: [credential_id: credential.id]
      )

      job
    end

    test "the first rule of a ruleset that holds decides, in the order the ruleset keeps", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)
      three = rule!(user, "three", %{"priority" => "3"})
      off = rule!(user, "off", %{"effect" => "off"})

      follow!(user, a, [three, off])
      follow!(user, b, [off, three])

      # a is at 3 (its first rule holds), b is off (its first rule holds): only a is free.
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == a.id
    end

    test "a rule by the day: the weekend is off, read through the clock the pick is given", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)

      follow!(user, a, [
        rule!(user, "weekend-off", %{"kind" => "days", "days" => ["6", "7"], "effect" => "off"})
      ])

      _ = b

      # @now is a Sunday: a is off. The day after it is on again, and the older one wins the tie.
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == b.id
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), DateTime.add(@now, 1, :day))
      assert id == a.id
    end

    test "a rule about a model is read from the job's model", %{user: user, project: project} do
      [a, b] = credentials_in(project, user, 2)

      follow!(user, a, [
        rule!(user, "no-opus", %{
          "kind" => "model",
          "model_op" => "one_of",
          "models" => "opus",
          "effect" => "off"
        })
      ])

      _ = b

      # The older one wins a tie, so it is a unless its rule holds for the job's model.
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project, model: "sonnet"), @now)
      assert id == a.id
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project, model: "opus"), @now)
      assert id == b.id
    end

    test "a rule about a chat or a job is read from the job picking", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)

      follow!(user, a, [
        rule!(user, "chats-only", %{"kind" => "chat_or_job", "is" => "job", "effect" => "off"})
      ])

      _ = b

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project, kind: :chat), @now)
      assert id == a.id

      assert {:ok, %{id: id}} =
               Credentials.for_job(job_in(project, kind: :workflow, spec: %{}), @now)

      assert id == b.id
    end

    test "a rule about the project is read from the job's project", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)
      other = project_fixture() |> join!(user, :member)

      follow!(user, a, [
        rule!(user, "not-here", %{
          "kind" => "project",
          "project_op" => "one_of",
          "projects" => [project.id],
          "effect" => "off"
        })
      ])

      pool!(other, a)
      pool!(other, b)

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == b.id
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(other), @now)
      assert id == a.id
    end

    test "a rule about used today reads what the credential has used", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)

      follow!(user, a, [
        rule!(user, "enough", %{
          "kind" => "used_today",
          "op" => "above",
          "tokens" => "1M",
          "effect" => "off"
        })
      ])

      _ = b
      run!(chat_fixture(%{project: project}), credential: a, usage: 1_000_001, started_at: @now)

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == b.id
    end

    test "a rule about a window's reset reads the credential's own reports", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)
      follow!(user, b, [rule!(user, "late", %{"priority" => "5"})])

      follow!(user, a, [
        rule!(user, "before-reset", %{
          "kind" => "resets_within",
          "window" => "five_hour",
          "within" => "30m",
          "priority" => "0"
        }),
        rule!(user, "otherwise", %{"priority" => "5"})
      ])

      # a's five-hour window resets in 20 minutes, which puts it at 0 against b's 5.
      :ok =
        Forge.Jobs.record_harness_event(on_job(project, a).id, %{
          type: "job.harness.rate_limit",
          payload: %{
            status: "allowed",
            resets_at: DateTime.to_unix(DateTime.add(@now, 1200)),
            rate_limit_type: "five_hour"
          }
        })

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == a.id
    end

    test "a job moves up when a better credential is free at a later start, and never sideways",
         %{user: user, project: project} do
      [a, b, c] = credentials_in(project, user, 3)
      follow!(user, a, [rule!(user, "top", %{"priority" => "0"})])
      follow!(user, b, [rule!(user, "low", %{"priority" => "4"})])
      follow!(user, c, [rule!(user, "low-too", %{"priority" => "4"})])
      run!(chat_fixture(%{project: project}), credential: c, usage: 5_000_000, started_at: @now)

      # On the lower tier with the better one free, it moves up.
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project, credential_id: c.id), @now)
      assert id == a.id

      # With the better one off, it stays on c, though b has used less: sideways is no reason to move.
      follow!(user, a, [rule!(user, "top-off", %{"effect" => "off"})])
      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project, credential_id: c.id), @now)
      assert id == c.id
    end

    test "with no ruleset anywhere the pick is the one it always was", %{
      user: user,
      project: project
    } do
      [a, b] = credentials_in(project, user, 2)
      run!(chat_fixture(%{project: project}), credential: a, usage: 10, started_at: @now)

      assert {:ok, %{id: id}} = Credentials.for_job(job_in(project), @now)
      assert id == b.id
    end
  end

  describe "the line on a credential's row" do
    test "lists the cases a chat or a job, and a project, make together", %{user: user} do
      credential = credential_fixture(user)
      game = project_fixture() |> join!(user, :member)
      site = project_fixture() |> join!(user, :member)
      pool!(game, credential)
      pool!(site, credential)

      chats = rule!(user, "chats-0", %{"kind" => "chat_or_job", "is" => "chat"})

      in_game =
        rule!(user, "game-1", %{"kind" => "project", "projects" => [game.id], "priority" => "1"})

      rest = rule!(user, "rest-off", %{"effect" => "off"})

      {:ok, _} =
        Rules.follow(user, credential.id, ruleset!(user, "mixed", [chats, in_game, rest]).id)

      funds = %{credential.id => [game, site]}
      names = %{game.id => "game", site.id => "site"}
      context = %{funds: funds, windows: %{}, spent: %{}, names: names}
      [live] = Credentials.list(user)

      assert %{text: text, off?: true} =
               Rules.now_lines(user, [live], context, @now)[credential.id]

      assert text ==
               "now: chats in game 0, by chats-0; chats in site 0, by chats-0; " <>
                 "jobs in game 1, by game-1; jobs in site off, by rest-off"
    end

    test "says what is now, by which rule, and only for the owner's live credentials", %{
      user: user,
      stranger: stranger
    } do
      live = credential_fixture(user)
      none = credential_fixture(user)
      revoked = credential_fixture(user)

      follow = fn credential, rules ->
        ruleset = ruleset!(user, "set-#{System.unique_integer([:positive])}", rules)
        {:ok, _} = Rules.follow(user, credential.id, ruleset.id)
      end

      follow.(live, [rule!(user, "weekend-off", weekend_off("weekend-off") |> Map.delete("name"))])

      {:ok, _} = Credentials.revoke(user, revoked.id)

      credentials = Credentials.list(user)
      lines = Rules.now_lines(user, credentials, %{funds: %{}, windows: %{}, spent: %{}}, @now)

      assert lines[live.id] == %{
               text: "now: off, by weekend-off",
               off?: true,
               foot: "off · by weekend-off",
               all_off: ["weekend-off"]
             }

      assert lines[none.id] == %{
               text: "now: priority 0, no ruleset",
               off?: false,
               foot: "priority 0 · no ruleset",
               all_off: nil
             }

      refute Map.has_key?(lines, revoked.id)
      assert Rules.now_lines(stranger, credentials, %{}, @now) == %{}
    end
  end
end
