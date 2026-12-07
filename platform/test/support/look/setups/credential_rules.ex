defmodule Forge.Look.Setups.CredentialRules do
  @moduledoc """
  Credential rules (ticket 100, `docs/design/ui.md` § Credential rules): the data the `workbench`
  page drew. `member` has `work-max` following the ruleset `max-account` and `spare-pro` following
  `spare`, both reporting their windows (the five-hour one resetting in 26 minutes, so
  *before-5h-reset* holds), a third credential `chat-only-key` following `chats-only` — a chat
  at priority 0 and every job off, so its row lists the cases — and `holiday`, a ruleset nothing
  follows. `spare`'s first rule is `weekend-off`, so its *now* line reads *off, by weekend-off* on a
  Saturday or Sunday and *priority 5, by default-5* on any other day (the setup is drawn on the
  day it is run). One rule has a 55-character name and one a 100-character name that is markup; one
  ruleset has a 100-character name. `newcomer` has nothing.

  Users: `member`, `newcomer`. Paths: `settings`, `rules`, `rules_tab`, `new_rule`, `new_ruleset`,
  `rule` (*before-week-reset*, held by two rulesets), `days_rule` (*weekend-off*), `project_rule` (the
  100-character one that is markup), `ruleset` (*spare*), `long_ruleset`.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.UsageFixtures

  alias Forge.Credentials.Rules

  @impl true
  def build do
    member = user_fixture()
    newcomer = user_fixture()
    game = project_fixture(%{name: "game"}) |> join!(member)
    site = project_fixture(%{name: "site"}) |> join!(member)
    now = DateTime.utc_now(:second)

    work = pool!(game, credential_fixture(member, name: "work-max"))
    pool!(site, work)
    spare = pool!(game, credential_fixture(member, name: "spare-pro"))
    chat_only = pool!(game, credential_fixture(member, name: "chat-only-key"))

    five_hour = DateTime.add(now, 26 * 60)
    week = DateTime.add(now, 2 * 86_400 + 3 * 3_600)
    reported!(game, work, %{"five_hour" => {0.95, five_hour}, "seven_day" => {0.70, week}})
    reported!(game, spare, %{"five_hour" => {0.87, five_hour}, "seven_day" => {0.56, week}})

    rule = fn name, params ->
      {:ok, rule} = Rules.create_rule(member, Map.put(params, "name", name))
      rule
    end

    off = %{"effect" => "off"}
    zero = %{"effect" => "priority", "priority" => "0"}

    before_week =
      rule.(
        "before-week-reset",
        Map.merge(zero, %{"kind" => "resets_within", "window" => "seven_day", "within" => "1d"})
      )

    before_5h =
      rule.(
        "before-5h-reset",
        Map.merge(zero, %{"kind" => "resets_within", "window" => "five_hour", "within" => "30m"})
      )

    chats_first =
      rule.("chats-first", Map.merge(zero, %{"kind" => "chat_or_job", "is" => "chat"}))

    jobs_off = rule.("jobs-off", Map.merge(off, %{"kind" => "chat_or_job", "is" => "job"}))
    default_0 = rule.("default-0", Map.merge(zero, %{"kind" => "always"}))

    default_5 =
      rule.("default-5", %{"kind" => "always", "effect" => "priority", "priority" => "5"})

    weekend_off = rule.("weekend-off", Map.merge(off, %{"kind" => "days", "days" => ["6", "7"]}))

    a_fifth =
      rule.(
        "keep-a-fifth-of-my-week-for-myself-outside-forge-please",
        Map.merge(off, %{
          "kind" => "window_used",
          "window" => "seven_day",
          "op" => "above",
          "percent" => "80"
        })
      )

    holiday_off =
      rule.(
        "holiday-off",
        Map.merge(off, %{
          "kind" => "dates",
          "date_from" => "2026-12-24",
          "date_to" => "2027-01-02"
        })
      )

    # Markup, and exactly a credential's limit of characters: shown as text, cut in a list.
    hostile = String.slice("<b>bold</b> " <> String.duplicate("long-name-", 10), 0, 100)
    hostile_rule = rule.(hostile, Map.merge(off, %{"kind" => "project", "projects" => [game.id]}))

    set = fn name, rules ->
      {:ok, ruleset} =
        Rules.create_ruleset(member, %{"name" => name, "rules" => Enum.map(rules, & &1.id)})

      ruleset
    end

    max_account = set.("max-account", [before_week, before_5h, chats_first, default_0])
    spare_set = set.("spare", [weekend_off, a_fifth, before_week, default_5])
    chats_only = set.("chats-only", [chats_first, jobs_off])
    _holiday = set.("holiday", [holiday_off, default_0])

    long_name =
      String.slice("a-ruleset-with-a-very-long-name-" <> String.duplicate("long-", 20), 0, 100)

    long_set = set.(long_name, [a_fifth, hostile_rule, default_0])

    {:ok, _} = Rules.follow(member, work.id, max_account.id)
    {:ok, _} = Rules.follow(member, spare.id, spare_set.id)
    {:ok, _} = Rules.follow(member, chat_only.id, chats_only.id)

    %{
      users: %{"member" => member, "newcomer" => newcomer},
      paths: %{
        "settings" => "/users/settings",
        "rules" => "/users/settings/rules",
        "rules_tab" => "/users/settings/rules?tab=rules",
        "new_rule" => "/users/settings/rules?rule=new",
        "new_ruleset" => "/users/settings/rules?ruleset=new",
        "rule" => "/users/settings/rules?rule=#{before_week.id}",
        "days_rule" => "/users/settings/rules?rule=#{weekend_off.id}",
        "project_rule" => "/users/settings/rules?rule=#{hostile_rule.id}",
        "ruleset" => "/users/settings/rules?ruleset=#{spare_set.id}",
        "long_ruleset" => "/users/settings/rules?ruleset=#{long_set.id}"
      }
    }
  end
end
