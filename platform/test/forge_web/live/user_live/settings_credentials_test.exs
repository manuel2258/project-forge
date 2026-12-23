defmodule ForgeWeb.UserLive.SettingsCredentialsTest do
  @moduledoc """
  The section of `/users/settings` where a person adds, checks and revokes their inference
  credentials (`docs/design/credentials.md`).

  The assertions that matter are about the token: it is typed into this page and must never come
  back out of it — not into the rendered HTML, and not into the LiveView's state, which is what a
  crash report prints. The ownership guard itself is `Forge.CredentialsTest`'s; here it is only
  checked that the page hands the context the acting user rather than something else.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Forge.AccountsFixtures

  alias Forge.{Credentials, Repo}

  @token "sk-ant-oat01-typed-into-the-page"

  setup :register_and_log_in_user

  defp stub(status) do
    Req.Test.stub(Forge.Harness.ClaudeCode, fn conn ->
      case status do
        200 -> Req.Test.json(conn, %{"data" => [%{"id" => "claude-opus-5"}]})
        status -> Plug.Conn.send_resp(conn, status, "")
      end
    end)
  end

  # The LiveView runs in its own process and asks the provider from there.
  defp open(conn) do
    {:ok, view, html} = live(conn, ~p"/users/settings")
    Req.Test.allow(Forge.Harness.ClaudeCode, self(), view.pid)
    {view, html}
  end

  defp state(view),
    do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

  # Criterion 36: a long name is cut to its row and whole in its title, as names are elsewhere.
  test "a long credential name is truncated in its row and whole in its title", %{
    conn: conn,
    user: user
  } do
    name = String.duplicate("a-very-long-name ", 12) |> String.trim()
    credential = Forge.ForgeFixtures.credential_fixture(user, %{name: name})

    {view, _html} = open(conn)
    row = view |> element("#credential-#{credential.id} [title]") |> render()
    assert row =~ ~s(title="#{name}")
    # Cut to one line by `.you-credential-name` (an ellipsis, `areas/account.css`).
    assert row =~ ~s(class="you-credential-name")
  end

  test "a credential is added, and its token is in neither the page nor the state", %{conn: conn} do
    stub(200)
    {view, html} = open(conn)
    assert html =~ "Inference credentials"
    assert html =~ "None yet"

    # Every keystroke sends the whole form, the token included.
    changed =
      view
      |> form("#credential-form", credential: %{name: "work", kind: "oauth", secret: @token})
      |> render_change()

    refute changed =~ @token
    refute state(view) =~ @token

    html =
      view
      |> form("#credential-form", credential: %{name: "work", kind: "oauth", secret: @token})
      |> render_submit()

    assert html =~ "work"
    assert html =~ "Subscription token"
    assert html =~ "1 model"
    refute html =~ @token
    refute state(view) =~ @token
  end

  test "a token the provider refuses is not saved, and is not echoed back", %{
    conn: conn,
    user: user
  } do
    stub(401)
    {view, _html} = open(conn)

    html =
      view
      |> form("#credential-form", credential: %{name: "typo", secret: @token})
      |> render_submit()

    assert html =~ "was refused by the provider"
    refute html =~ @token
    refute state(view) =~ @token
    assert Credentials.list(user) == []
  end

  test "an unreachable provider is said so on the row", %{conn: conn} do
    stub(503)
    {view, _html} = open(conn)

    html =
      view
      |> form("#credential-form", credential: %{name: "offline", secret: @token})
      |> render_submit()

    assert html =~ "not checked: HTTP 503"
  end

  test "revoking one marks it and takes its buttons away", %{conn: conn, user: user} do
    stub(200)

    {:ok, credential} =
      Credentials.create(user, %{
        name: "old",
        harness: "claude_code",
        kind: "api_key",
        secret: @token
      })

    {view, _html} = open(conn)

    assert view |> element("#revoke-credential-#{credential.id}-confirm") |> render() =~
             "No job will start on it again"

    html = view |> element("#revoke-credential-#{credential.id}", "Revoke it") |> render_click()

    assert html =~ "revoked"

    refute has_element?(
             view,
             ~s(#credential-#{credential.id} button[phx-click="revoke-credential"])
           )

    assert Credentials.get(user, credential.id).revoked_at
  end

  # The id is the client's. The page must pass the context the acting user, so an id belonging to
  # somebody else revokes nothing.
  test "somebody else's credential cannot be revoked or checked from here", %{conn: conn} do
    stub(200)
    other = user_fixture()

    {:ok, theirs} =
      Credentials.create(other, %{
        name: "theirs",
        harness: "claude_code",
        kind: "api_key",
        secret: @token
      })

    {view, _html} = open(conn)
    # A check that did reach their row would record this refusal on it.
    stub(401)

    render_click(view, "revoke-credential", %{"id" => theirs.id})
    render_click(view, "check-credential", %{"id" => theirs.id})

    assert %{revoked_at: nil, check_error: nil} = Credentials.get(other, theirs.id)
  end

  test "a credential is put in a project's pool from its row, and taken out again", %{
    conn: conn,
    user: user
  } do
    project = Forge.ForgeFixtures.project_fixture()
    Forge.ForgeFixtures.join!(project, user, :member)
    credential = Forge.ForgeFixtures.credential_fixture(user)

    {view, html} = open(conn)
    assert html =~ "no project yet"

    html =
      view
      |> element("#credential-#{credential.id} form[phx-submit=assign-credential]")
      |> render_submit(%{"credential" => credential.id, "project" => project.id})

    assert html =~ project.name
    assert [%{id: pooled}] = Credentials.pool(project.id, "claude_code")
    assert pooled == credential.id

    # The × is a target like any other: the 46px floor has no phone exception.
    remove =
      view
      |> element(~s(#credential-#{credential.id} button[phx-click=unassign-credential]))
      |> render()

    assert remove =~ "min-h-[46px]"
    assert remove =~ "min-w-[46px]"

    view
    |> element(~s(#credential-#{credential.id} button[phx-click=unassign-credential]))
    |> render_click()

    assert Credentials.pool(project.id, "claude_code") == []
  end

  # The select offers the projects this credential does not fund yet, from a blank, and goes once
  # it funds them all (UX pass, D5).
  test "Assign offers only the projects the credential does not fund yet", %{
    conn: conn,
    user: user
  } do
    funded = Forge.ForgeFixtures.project_fixture()
    other = Forge.ForgeFixtures.project_fixture()
    Forge.ForgeFixtures.join!(funded, user, :member)
    Forge.ForgeFixtures.join!(other, user, :member)
    credential = Forge.ForgeFixtures.credential_fixture(user)
    {:ok, _} = Credentials.assign(user, credential.id, funded.id)

    {view, _html} = open(conn)

    select =
      view
      |> element("#credential-#{credential.id} form[phx-submit=assign-credential] select")
      |> render()

    refute select =~ ~s(value="#{funded.id}")
    assert select =~ ~s(value="#{other.id}")
    assert select =~ ~r/<option value="" disabled="" selected="">add a project…/

    {:ok, _} = Credentials.assign(user, credential.id, other.id)
    {view, _html} = open(conn)
    refute has_element?(view, "#credential-#{credential.id} form[phx-submit=assign-credential]")
  end

  # What each has used today and whether it is rate-limited now are what an owner of several
  # needs to see which one the pool is leaning on (`docs/design/credentials.md` § Spend). The
  # limit is beside the figure and says it is not enforced, because it is not.
  test "a row says what the credential spent today and whether it is rate-limited", %{
    conn: conn,
    user: user
  } do
    project = Forge.ForgeFixtures.project_fixture()
    spending = Forge.ForgeFixtures.credential_fixture(user)
    limited = Forge.ForgeFixtures.credential_fixture(user)

    Repo.update_all(from(c in Forge.Credentials.Credential, where: c.id == ^spending.id),
      set: [daily_limit: 1_000_000]
    )

    ran(project, spending, 250_000)
    ran(project, spending, 100_000)
    resets_at = DateTime.add(DateTime.utc_now(:second), 3600)

    :ok =
      Forge.Jobs.record_harness_event(ran(project, limited, 0).id, %{
        type: "job.harness.rate_limit",
        payload: %{
          status: "rejected",
          rate_limit_type: "five_hour",
          resets_at: DateTime.to_unix(resets_at)
        }
      })

    {view, _html} = open(conn)

    spending_row = view |> element("#credential-#{spending.id}") |> render()
    assert spending_row =~ "0.35 windows today (350k weighted tokens) of 1M/day, not enforced"
    refute spending_row =~ "rate-limited"

    limited_row = view |> element("#credential-#{limited.id}") |> render()
    assert limited_row =~ "0 windows today (0 weighted tokens)"

    assert view |> element("#credential-#{limited.id}-five_hour.text-warning") |> render() =~
             "5h · resets #{Calendar.strftime(resets_at, "%H:%M")} UTC · rate-limited"

    # A limited credential counts as full: its line is drawn at 100 though it reported no figure.
    assert has_element?(
             view,
             ~s(#credential-#{limited.id}-five_hour [role=meter][aria-valuenow="100"])
           )
  end

  # The tokens counted behind the figure, by kind, and — only on a Claude API key, which is billed
  # in dollars — Claude Code's own figure; a subscription token and a login show no dollars.
  test "a row shows today's tokens by kind, and a Claude API key its dollar figure", %{
    conn: conn,
    user: user
  } do
    project = Forge.ForgeFixtures.project_fixture()
    key = Forge.ForgeFixtures.credential_fixture(user, %{kind: "api_key"})
    token = Forge.ForgeFixtures.credential_fixture(user)

    for credential <- [key, token] do
      for input <- [1_000, 2_000] do
        job = Forge.ForgeFixtures.chat_fixture(%{project: project})

        Forge.ForgeFixtures.run!(job,
          credential: credential,
          usage: 10_000,
          tokens: %{"input" => input, "cache_write" => 0, "cache_read" => 500_000, "output" => 40},
          claude_cost_usd: Decimal.new("0.504")
        )
      end
    end

    {view, _html} = open(conn)

    key_tokens = view |> element("#credential-#{key.id}-tokens") |> render()
    # Runs with no tokens per model are summed into one line of their own.
    assert key_tokens =~ "model not recorded"
    assert key_tokens =~ "3k fresh input · 0 cache write · 1M cache read · 80 output"
    refute key_tokens =~ "by kind"

    assert view |> element("#credential-#{key.id}-dollars") |> render() =~
             "Claude Code&#39;s figure: $1.01 today"

    assert has_element?(view, "#credential-#{token.id}-tokens")
    refute has_element?(view, "#credential-#{token.id}-dollars")
  end

  # **One line per model class the credential's runs used today** (ticket 120), a model in no class
  # under its own name and flagged where the credential is Claude's, what no name accounts for under
  # *model not recorded*, which is not flagged.
  describe "today's tokens by model class" do
    defp ran_on(credential, models, tokens) do
      job = Forge.ForgeFixtures.chat_fixture(%{project: Forge.ForgeFixtures.project_fixture()})

      Forge.ForgeFixtures.run!(job,
        credential: credential,
        usage: 1,
        tokens: tokens,
        models: models
      )
    end

    defp input(n), do: %{"input" => n, "cache_write" => 0, "cache_read" => 0, "output" => 0}

    test "a line for each class, the heaviest first, the flag on a Claude model in no class", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)

      ran_on(
        credential,
        %{"claude-opus-5-5" => input(1_000), "claude-nova-6" => input(100)},
        input(1_700)
      )

      ran_on(credential, %{"claude-3-opus" => input(2_000)}, input(2_000))
      ran_on(credential, %{"claude-haiku-5-5" => input(8_000)}, input(8_000))

      {view, _html} = open(conn)
      row = "#credential-#{credential.id}-tokens"

      groups =
        view
        |> element(row)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(".you-credential-group")

      texts = groups |> Enum.map(&LazyHTML.text/1) |> Enum.map(&String.replace(&1, ~r/\s+/, " "))

      assert [opus, haiku, nova, unrecorded] = texts
      assert opus =~ "opus: 3k fresh input"
      assert haiku =~ "haiku: 8k fresh input"
      assert nova =~ "claude-nova-6: 100 fresh input"
      assert nova =~ "in no model class: counted at the common weights"
      assert unrecorded =~ "model not recorded: 600 fresh input"

      # The flag is on the one line of a model in no class and nowhere else.
      assert view |> element(row) |> render() |> String.split("in no model class") |> length() ==
               2
    end

    test "a Codex model is in no class and is not flagged", %{conn: conn, user: user} do
      credential =
        Forge.ForgeFixtures.credential_fixture(user, %{harness: "codex", kind: "access_token"})

      ran_on(credential, %{"gpt-5-codex" => input(100)}, input(100))

      {view, _html} = open(conn)
      row = view |> element("#credential-#{credential.id}-tokens") |> render()
      assert row =~ "gpt-5-codex"
      refute row =~ "in no model class"
    end

    test "a hostile or long name is text, cut to the row with the whole in its title", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      long = String.duplicate("y", 300)

      ran_on(
        credential,
        %{"<script>alert(1)</script>" => input(10), long => input(20)},
        input(30)
      )

      {view, _html} = open(conn)
      row = view |> element("#credential-#{credential.id}-tokens") |> render()
      refute row =~ "<script>"
      assert row =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert has_element?(view, ~s(#credential-#{credential.id}-tokens [title="#{long}"]))
    end

    test "another member's runs on their credential are not drawn on this row", %{
      conn: conn,
      user: user
    } do
      mine = Forge.ForgeFixtures.credential_fixture(user)
      theirs = Forge.ForgeFixtures.credential_fixture(user_fixture())
      ran_on(theirs, %{"claude-opus-5-5" => input(10)}, input(10))

      {view, html} = open(conn)
      refute has_element?(view, "#credential-#{mine.id}-tokens")
      refute html =~ "claude-opus-5-5"
    end
  end

  # Each window the provider reported, five-hour then the week: its figure when it gave one, its
  # reset, and nothing in warning colour while nothing blocks. A credential that never reported
  # a window draws none.
  test "a row draws each window the provider reported", %{conn: conn, user: user} do
    project = Forge.ForgeFixtures.project_fixture()
    reported = Forge.ForgeFixtures.credential_fixture(user)
    silent = Forge.ForgeFixtures.credential_fixture(user)
    hour = DateTime.add(DateTime.utc_now(:second), 3600)
    week = DateTime.add(DateTime.utc_now(:second), 3 * 86_400)

    :ok =
      Forge.Jobs.record_harness_event(ran(project, reported, 0).id, %{
        type: "job.harness.rate_limit",
        payload: %{
          status: "allowed",
          rate_limit_type: "five_hour",
          resets_at: DateTime.to_unix(hour),
          windows: %{
            "five_hour" => %{utilization: 0.53, resets_at: DateTime.to_unix(hour)},
            "seven_day" => %{utilization: 0.15, resets_at: DateTime.to_unix(week)}
          }
        }
      })

    {view, _html} = open(conn)

    assert view |> element("#credential-#{reported.id}-five_hour") |> render() =~
             "5h 53% · resets #{Calendar.strftime(hour, "%H:%M")} UTC"

    assert view |> element("#credential-#{reported.id}-seven_day") |> render() =~
             "week 15% · resets #{Calendar.strftime(week, "%a %H:%M")} UTC"

    refute has_element?(view, "#credential-#{reported.id} .text-warning")

    for window <- ~w(five_hour seven_day),
        do: refute(has_element?(view, "#credential-#{silent.id}-#{window}"))

    # Each its usage line, the one the frame draws for that window.
    assert has_element?(
             view,
             ~s{#credential-#{reported.id}-five_hour .ui-usage:not(.ui-usage--week)[aria-valuenow="53"]}
           )

    assert has_element?(
             view,
             ~s(#credential-#{reported.id}-seven_day .ui-usage--week[aria-valuenow="15"])
           )
  end

  # Ticket 32: a window a newer report leaves out is still the week as last reported.
  test "a row keeps the week through a newer report that names only the five-hour window",
       %{conn: conn, user: user} do
    project = Forge.ForgeFixtures.project_fixture()
    credential = Forge.ForgeFixtures.credential_fixture(user)
    hour = DateTime.add(DateTime.utc_now(:second), 3600)
    week = DateTime.add(DateTime.utc_now(:second), 3 * 86_400)

    for windows <- [
          %{
            "five_hour" => %{utilization: 0.01, resets_at: DateTime.to_unix(hour)},
            "seven_day" => %{utilization: 0.3, resets_at: DateTime.to_unix(week)}
          },
          %{"five_hour" => %{utilization: 0.02, resets_at: DateTime.to_unix(hour)}}
        ] do
      :ok =
        Forge.Jobs.record_harness_event(ran(project, credential, 0).id, %{
          type: "job.harness.rate_limit",
          payload: %{
            status: "allowed",
            rate_limit_type: "five_hour",
            resets_at: DateTime.to_unix(hour),
            windows: windows
          }
        })
    end

    {view, _html} = open(conn)

    assert view |> element("#credential-#{credential.id}-five_hour") |> render() =~ "5h 2%"

    assert view |> element("#credential-#{credential.id}-seven_day") |> render() =~
             "week 30% · resets #{Calendar.strftime(week, "%a %H:%M")} UTC"
  end

  # Ticket 90: a week once blocked, its reset now past, hid the newest report's current week from
  # the row for good. The report is what a running platform received: typed `five_hour`, naming both.
  test "a row draws the week the newest report names after a week that was blocked",
       %{conn: conn, user: user} do
    project = Forge.ForgeFixtures.project_fixture()
    credential = Forge.ForgeFixtures.credential_fixture(user)
    now = DateTime.utc_now(:second)
    hour = DateTime.add(now, 3600)
    week = DateTime.add(now, 2 * 86_400)

    :ok =
      Forge.Jobs.record_harness_event(ran(project, credential, 0).id, %{
        type: "job.harness.rate_limit",
        payload: %{
          status: "rejected",
          rate_limit_type: "seven_day",
          resets_at: DateTime.to_unix(DateTime.add(now, -3 * 86_400))
        }
      })

    :ok =
      Forge.Jobs.record_harness_event(ran(project, credential, 0).id, %{
        type: "job.harness.rate_limit",
        payload: %{
          status: "allowed",
          rate_limit_type: "five_hour",
          resets_at: DateTime.to_unix(hour),
          windows: %{
            "five_hour" => %{utilization: 0.11, resets_at: DateTime.to_unix(hour)},
            "seven_day" => %{utilization: 0.66, resets_at: DateTime.to_unix(week)}
          }
        }
      })

    {view, _html} = open(conn)

    assert view |> element("#credential-#{credential.id}-seven_day") |> render() =~
             "week 66% · resets #{Calendar.strftime(week, "%a %H:%M")} UTC"

    refute has_element?(view, "#credential-#{credential.id} .text-warning")
  end

  # A job in `project` that started just now on `credential` and used `usage`.
  defp ran(project, credential, usage) do
    job = Forge.ForgeFixtures.chat_fixture(%{project: project})

    Repo.update_all(from(j in Forge.Jobs.Job, where: j.id == ^job.id),
      set: [credential_id: credential.id]
    )

    Forge.ForgeFixtures.run!(job, credential: credential, usage: usage)
    job
  end

  # The ids are the client's: somebody else's credential cannot be pointed at a project from here,
  # even one the viewer is in.
  test "somebody else's credential cannot be put in a pool from here", %{conn: conn, user: user} do
    project = Forge.ForgeFixtures.project_fixture()
    Forge.ForgeFixtures.join!(project, user, :admin)
    theirs = Forge.ForgeFixtures.credential_fixture(user_fixture())

    {view, _html} = open(conn)

    html =
      render_submit(view, "assign-credential", %{
        "credential" => theirs.id,
        "project" => project.id
      })

    assert html =~ "could not assign it"
    assert Credentials.pool(project.id, "claude_code") == []
  end

  # An empty list is the provider not saying, not a credential with no models (UX pass, D20);
  # and the form that adds one says what it is.
  test "a credential with no list of models says so, and the form is headed", %{
    conn: conn,
    user: user
  } do
    credential = Forge.ForgeFixtures.credential_fixture(user)
    {view, _html} = open(conn)

    assert has_element?(view, "#credential-#{credential.id}", "models not listed")
    refute has_element?(view, "#credential-#{credential.id}", "0 models")
    assert has_element?(view, "#credential-form h2", "Add a credential")
  end

  describe "Follows and the now line (ticket 100)" do
    alias Forge.Credentials.Rules

    defp rule!(user, name, params) do
      {:ok, rule} = Rules.create_rule(user, Map.put(params, "name", name))
      rule
    end

    defp ruleset!(user, name, rules) do
      {:ok, ruleset} =
        Rules.create_ruleset(user, %{"name" => name, "rules" => Enum.map(rules, & &1.id)})

      ruleset
    end

    defp follow_form(view, credential),
      do: form(view, "#follows-#{credential.id}")

    test "with no ruleset the row says priority 0 in plain text, and the link is there", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, html} = open(conn)

      assert has_element?(view, "#follows-none-#{credential.id}", "no ruleset · priority 0")
      refute has_element?(view, "#follows-#{credential.id}")
      assert has_element?(view, "#credential-#{credential.id}-now", "now: priority 0, no ruleset")
      assert has_element?(view, ~s(#credential-rules-link[href="/users/settings/rules"]))
      assert html =~ "lowest priority"
      assert html =~ "with none it is 0"
    end

    test "choosing a ruleset saves at once, the line follows, and choosing none undoes it", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      off = rule!(user, "always-off", %{"kind" => "always", "effect" => "off"})
      ruleset = ruleset!(user, "parked", [off])
      {view, _html} = open(conn)

      assert has_element?(view, "#follows-select-#{credential.id} option", "parked")

      # What the select shows as chosen is what the credential follows.
      assert has_element?(view, "#follows-select-#{credential.id} option[selected]", "no ruleset")
      refute has_element?(view, "#follows-select-#{credential.id} option[selected]", "parked")

      view |> follow_form(credential) |> render_change(%{"ruleset" => ruleset.id})
      assert Repo.get!(Credentials.Credential, credential.id).ruleset_id == ruleset.id
      assert has_element?(view, "#follows-select-#{credential.id} option[selected]", "parked")
      refute has_element?(view, "#follows-select-#{credential.id} option[selected]", "no ruleset")
      assert has_element?(view, "#credential-#{credential.id}-now", "now: off, by always-off")
      assert has_element?(view, "#credential-#{credential.id}-now.text-warning")

      view |> follow_form(credential) |> render_change(%{"ruleset" => ""})
      assert Repo.get!(Credentials.Credential, credential.id).ruleset_id == nil
      assert has_element?(view, "#credential-#{credential.id}-now", "now: priority 0, no ruleset")
      refute has_element?(view, "#credential-#{credential.id}-now.text-warning")
      assert has_element?(view, "#follows-select-#{credential.id} option[selected]", "no ruleset")
    end

    test "a rule's name never turns a live line warning-coloured, only an effect that is off", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      named = rule!(user, "an off, by hand", %{"kind" => "always", "priority" => "5"})
      {:ok, _} = Rules.follow(user, credential.id, ruleset!(user, "named", [named]).id)
      {view, _html} = open(conn)

      assert has_element?(
               view,
               "#credential-#{credential.id}-now",
               "now: priority 5, by an off, by hand"
             )

      refute has_element?(view, "#credential-#{credential.id}-now.text-warning")
    end

    test "the line says the priority and the rule, and the cases when it depends on the work", %{
      conn: conn,
      user: user
    } do
      one = Forge.ForgeFixtures.credential_fixture(user)
      split = Forge.ForgeFixtures.credential_fixture(user)
      project = Forge.ForgeFixtures.project_fixture() |> Forge.ForgeFixtures.join!(user, :member)
      Forge.ForgeFixtures.pool!(project, split)

      five =
        rule!(user, "default-5", %{"kind" => "always", "effect" => "priority", "priority" => "5"})

      chats =
        rule!(user, "chats-first", %{
          "kind" => "chat_or_job",
          "is" => "chat",
          "effect" => "priority",
          "priority" => "0"
        })

      jobs = rule!(user, "jobs-off", %{"kind" => "chat_or_job", "is" => "job", "effect" => "off"})

      {:ok, _} = Rules.follow(user, one.id, ruleset!(user, "plain", [five]).id)
      {:ok, _} = Rules.follow(user, split.id, ruleset!(user, "by-kind", [chats, jobs]).id)

      {_view, html} = open(conn)
      assert html =~ "now: priority 5, by default-5"
      assert html =~ "now: chats 0, by chats-first; jobs off, by jobs-off"
    end

    test "a revoked credential shows neither the select nor the line", %{conn: conn, user: user} do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      ruleset!(user, "one", [])
      {:ok, _} = Credentials.revoke(user, credential.id)

      {view, _html} = open(conn)
      refute has_element?(view, "#follows-#{credential.id}")
      refute has_element?(view, "#follows-none-#{credential.id}")
      refute has_element?(view, "#credential-#{credential.id}-now")
    end

    test "a hand-sent follow with somebody else's ruleset is refused and stores nothing", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      stranger = user_fixture()
      theirs = ruleset!(stranger, "theirs", [])
      ruleset!(user, "mine", [])
      {view, html} = open(conn)

      refute html =~ "theirs"
      render_change(view, "follow", %{"credential" => credential.id, "ruleset" => theirs.id})
      assert Repo.get!(Credentials.Credential, credential.id).ruleset_id == nil
    end

    test "a hand-sent follow of somebody else's credential changes nothing", %{
      conn: conn,
      user: user
    } do
      stranger = user_fixture()
      theirs = Forge.ForgeFixtures.credential_fixture(stranger)
      mine = ruleset!(user, "mine", [])
      {view, _html} = open(conn)

      render_change(view, "follow", %{"credential" => theirs.id, "ruleset" => mine.id})
      assert Repo.get!(Credentials.Credential, theirs.id).ruleset_id == nil
    end
  end

  describe "Plan (ticket 116)" do
    defp plan_form(view, credential), do: form(view, "#plan-#{credential.id}")

    defp custom(five, week),
      do: %{"weight_plan" => "custom", "weight_five_hour" => five, "weight_weekly" => week}

    defp stored(credential), do: Repo.get!(Credentials.Credential, credential.id)

    defp plan_options(view, credential),
      do:
        view
        |> element("#plan-select-#{credential.id}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("option")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    test "a row says its plan, offers all six, and what it counts as against Pro", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)

      assert plan_options(view, credential) ==
               [
                 "not set (counts as Pro)",
                 "Pro",
                 "Max",
                 "Ultra",
                 "Team Standard",
                 "Team Premium",
                 "Custom"
               ]

      assert has_element?(view, "#plan-select-#{credential.id} option[selected]", "not set")

      assert has_element?(
               view,
               "#credential-#{credential.id}-counts",
               "counts 1× on the 5h line and 1× on the week, against Pro"
             )

      # Above Follows, which it is written to sit with.
      html = render(view)
      {plan_at, _} = :binary.match(html, "plan-#{credential.id}")
      {follows_at, _} = :binary.match(html, "follows-none-#{credential.id}")
      assert plan_at < follows_at
    end

    test "choosing a plan saves at once and the row says what it counts as", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)

      plan_form(view, credential) |> render_change(%{"weight_plan" => "max"})

      assert stored(credential).weight_plan == "max"
      assert has_element?(view, "#plan-select-#{credential.id} option[selected]", "Max")

      assert has_element?(
               view,
               "#credential-#{credential.id}-counts",
               "counts 5× on the 5h line and 5× on the week, against Pro"
             )

      plan_form(view, credential) |> render_change(%{"weight_plan" => ""})
      assert stored(credential).weight_plan == nil
    end

    test "Custom waits for its numbers and a Save; a replayed change saves nothing", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)

      refute has_element?(view, "##{credential.id}-weight_five_hour")
      plan_form(view, credential) |> render_change(%{"weight_plan" => "custom"})

      # Chosen, not saved: the boxes are there and the row still counts what it did.
      assert stored(credential).weight_plan == nil
      assert has_element?(view, "##{credential.id}-weight_five_hour")
      assert has_element?(view, "##{credential.id}-weight_weekly")
      assert has_element?(view, "#plan-#{credential.id} button[type=submit]", "Save")

      plan_form(view, credential) |> render_change(custom("2", "3"))

      assert stored(credential).weight_plan == nil
      assert has_element?(view, ~s(##{credential.id}-weight_five_hour[value="2"]))

      plan_form(view, credential) |> render_submit(custom("2", "3"))

      assert %{weight_plan: "custom"} = saved = stored(credential)
      assert Decimal.equal?(saved.weight_five_hour, 2)
      assert Decimal.equal?(saved.weight_weekly, 3)

      assert has_element?(
               view,
               "#credential-#{credential.id}-counts",
               "counts 2× on the 5h line and 3× on the week, against Pro"
             )
    end

    test "a refused number keeps what was typed and says why beside its box", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)

      plan_form(view, credential) |> render_submit(custom("0", "101"))

      assert stored(credential).weight_plan == nil
      assert has_element?(view, "##{credential.id}-weight_five_hour-error", "must be above 0")
      assert has_element?(view, "##{credential.id}-weight_weekly-error", "must be at most 100")
      assert has_element?(view, ~s(##{credential.id}-weight_five_hour[value="0"]))
      assert has_element?(view, ~s(##{credential.id}-weight_weekly[value="101"]))

      plan_form(view, credential) |> render_submit(custom("1", "1.5"))

      assert stored(credential).weight_plan == "custom"
      refute has_element?(view, "##{credential.id}-weight_five_hour-error")
    end

    test "a Codex credential is offered not set and Custom, and refused a named plan", %{
      conn: conn,
      user: user
    } do
      codex = Forge.ForgeFixtures.credential_fixture(user, harness: "codex", kind: "access_token")
      {view, _html} = open(conn)

      assert plan_options(view, codex) == ["not set (counts as Pro)", "Custom"]

      render_change(view, "plan", %{"credential" => codex.id, "was" => "", "weight_plan" => "max"})

      assert stored(codex).weight_plan == nil
      assert has_element?(view, "#plan-error-#{codex.id}")
    end

    test "a revoked credential shows no plan", %{conn: conn, user: user} do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {:ok, _} = Credentials.revoke(user, credential.id)

      {view, _html} = open(conn)
      refute has_element?(view, "#plan-#{credential.id}")
      refute has_element?(view, "#credential-#{credential.id}-counts")
    end

    test "a hand-sent plan for somebody else's credential changes nothing", %{
      conn: conn,
      user: user
    } do
      _mine = Forge.ForgeFixtures.credential_fixture(user)
      theirs = Forge.ForgeFixtures.credential_fixture(user_fixture())
      {view, _html} = open(conn)

      # `was` is what a form drawn over a plan that is not set carries. Either refusal leaves the
      # credential as it is, so this cannot tell `set_plan/3`'s owner check from the stale-form guard's
      # `nil` branch (an equivalent mutant, said at `drawn_over_stored?/3`); what it does hold is that
      # nothing a hand-sent event names is saved for somebody else.
      sent = %{"credential" => theirs.id, "was" => "", "weight_plan" => "ultra"}
      render_change(view, "plan", sent)
      render_submit(view, "save-plan", sent)
      assert stored(theirs).weight_plan == nil
    end

    # LiveView replays a form's change after a reconnect with what the form showed, and a tab that
    # still shows the old plan would save it over the one chosen in another tab since.
    test "a form drawn over a plan that is not the stored one saves nothing", %{
      conn: conn,
      user: user
    } do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)
      assert has_element?(view, ~s(#plan-#{credential.id} input[name=was][value=""]))

      {:ok, _} = Credentials.set_plan(user, credential.id, %{"weight_plan" => "max"})

      plan_form(view, credential) |> render_change(%{"weight_plan" => "pro"})
      assert stored(credential).weight_plan == "max"
      assert has_element?(view, "#plan-select-#{credential.id} option[selected]", "Max")
      assert has_element?(view, ~s(#plan-#{credential.id} input[name=was][value="max"]))

      # Nor does a Custom choice keep a draft over it, and nor does a Save.
      {:ok, _} = Credentials.set_plan(user, credential.id, %{"weight_plan" => "ultra"})
      plan_form(view, credential) |> render_change(%{"weight_plan" => "custom"})
      refute has_element?(view, "##{credential.id}-weight_five_hour")

      {:ok, _} = Credentials.set_plan(user, credential.id, %{"weight_plan" => "pro"})
      plan_form(view, credential) |> render_submit(custom("2", "3"))
      assert stored(credential).weight_plan == "pro"
    end

    # A tab that holds a Custom draft while another tab changes the plan: its next change must not keep
    # the draft's boxes, or its Save would write Custom over the other tab's choice.
    test "a stale change drops the Custom draft the row held", %{conn: conn, user: user} do
      credential = Forge.ForgeFixtures.credential_fixture(user)
      {view, _html} = open(conn)

      plan_form(view, credential) |> render_change(%{"weight_plan" => "custom"})
      plan_form(view, credential) |> render_change(custom("2", "3"))
      assert has_element?(view, ~s(##{credential.id}-weight_five_hour[value="2"]))

      {:ok, _} = Credentials.set_plan(user, credential.id, %{"weight_plan" => "max"})
      plan_form(view, credential) |> render_change(custom("2", "4"))

      refute has_element?(view, "##{credential.id}-weight_five_hour")
      assert has_element?(view, "#plan-select-#{credential.id} option[selected]", "Max")
      assert stored(credential).weight_plan == "max"
    end

    test "the add form has a Plan, and the credential is created on it", %{conn: conn, user: user} do
      stub(200)
      {view, _html} = open(conn)

      assert has_element?(view, "#credential-form select[name='credential[weight_plan]']")

      view
      |> form("#credential-form",
        credential: %{name: "work", kind: "oauth", secret: @token, weight_plan: "max"}
      )
      |> render_submit()

      assert [%{weight_plan: "max"}] = Credentials.list(user)
    end

    # `/usage` open in another tab has never drawn it, so the owner is announced (`Events`).
    test "creating a credential announces its owner on the credentials topic", %{user: user} do
      stub(200)
      :ok = Forge.Events.subscribe_credentials()
      owner = user.id

      attrs = %{name: "work", kind: "oauth", secret: @token, harness: "claude_code"}
      {:ok, _created} = Credentials.create(user, attrs)

      # Other tests announce on the topic: this owner's is the one looked for.
      assert_received {:credentials_owner, ^owner}
    end

    test "the add form's Custom takes two numbers and refuses a bad one beside its box", %{
      conn: conn,
      user: user
    } do
      stub(200)
      {view, _html} = open(conn)

      view
      |> form("#credential-form", credential: %{weight_plan: "custom"})
      |> render_change()

      assert has_element?(view, "#credential-weight_five_hour")

      view
      |> form("#credential-form",
        credential: %{
          name: "work",
          kind: "oauth",
          secret: @token,
          weight_plan: "custom",
          weight_five_hour: "0",
          weight_weekly: "2"
        }
      )
      |> render_submit()

      assert Credentials.list(user) == []
      assert has_element?(view, "#credential-weight_five_hour-error", "must be above 0")
    end

    test "the add form offers a Codex credential not set and Custom only", %{conn: conn} do
      {view, _html} = open(conn)
      view |> form("#credential-form", credential: %{harness: "codex"}) |> render_change()

      html =
        view
        |> element("#credential-form select[name='credential[weight_plan]']")
        |> render()

      assert html =~ "Custom"
      refute html =~ "Team Premium"
      refute html =~ ">Max<"
    end
  end
end
