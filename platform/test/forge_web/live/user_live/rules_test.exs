defmodule ForgeWeb.UserLive.RulesTest do
  @moduledoc """
  The Credential rules page (`docs/design/ui.md` § Credential rules): the two tabs and their empty
  states, writing and deleting a rule and a ruleset, a refused value kept beside its field, a refused
  delete said at the top, what a rejoin puts back, long and hostile names, and that nobody sees or
  reaches another's.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Forge.AccountsFixtures

  alias Forge.Credentials.{Rule, Rules, Ruleset}
  alias Forge.{ForgeFixtures, Repo}

  @path "/users/settings/rules"

  setup :register_and_log_in_user

  defp rule!(user, name, params \\ %{}) do
    {:ok, rule} =
      Rules.create_rule(
        user,
        Map.merge(
          %{"name" => name, "kind" => "always", "effect" => "priority", "priority" => "0"},
          params
        )
      )

    rule
  end

  defp ruleset!(user, name, rules) do
    {:ok, ruleset} =
      Rules.create_ruleset(user, %{"name" => name, "rules" => Enum.map(rules, & &1.id)})

    ruleset
  end

  defp saved_rule(user, name), do: Enum.find(Rules.list_rules(user), &(&1.rule.name == name))

  describe "the two tabs" do
    test "each says what a rule and a ruleset do when there are none, and offers a new rule", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, @path)
      assert html =~ "are UTC"
      assert has_element?(view, "#rulesets-empty", "priority 0")
      assert has_element?(view, "#rulesets-empty", "used today")
      assert has_element?(view, "#rulesets-empty-new", "+ New rule")
      refute has_element?(view, "#rulesets")

      # A first ruleset is made from this page: nothing else links to it.
      assert has_element?(view, "#rulesets-empty #new-ruleset", "+ New ruleset")
      view |> element("#new-ruleset") |> render_click()
      assert_patch(view, @path <> "?ruleset=new")
      assert has_element?(view, "#ruleset-editor h2", "New ruleset")

      {:ok, view, _html} = live(conn, @path <> "?tab=rules")
      refute has_element?(view, "#new-ruleset")
      assert has_element?(view, "#rules-empty", "priority 0")
      assert has_element?(view, "#rules-empty-new", "+ New rule")
      refute has_element?(view, "#new-rule")
    end

    test "Rulesets lists each with its rules numbered, their sentences and who follows it", %{
      conn: conn,
      user: user
    } do
      weekend =
        rule!(user, "weekend-off", %{"kind" => "days", "days" => ["6", "7"], "effect" => "off"})

      default = rule!(user, "default-5", %{"priority" => "5"})
      ruleset = ruleset!(user, "spare", [weekend, default])
      ruleset!(user, "holiday", [])
      credential = ForgeFixtures.credential_fixture(user, name: "spare-pro")
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#ruleset-#{ruleset.id}", "2 rules · followed by spare-pro")
      assert has_element?(view, "#ruleset-#{ruleset.id}", "days Sat, Sun → off")
      assert has_element?(view, "#ruleset-#{ruleset.id}", "always → priority 5")
      assert has_element?(view, "#rulesets", "0 rules · followed by no credential")
      assert has_element?(view, "#new-ruleset", "+ New ruleset")

      assert has_element?(
               view,
               ~s(#ruleset-#{ruleset.id} a[href="#{@path}?ruleset=#{ruleset.id}"]),
               "Edit"
             )
    end

    test "Rules lists each with its sentence and the rulesets that hold it", %{
      conn: conn,
      user: user
    } do
      shared =
        rule!(user, "shared", %{
          "kind" => "resets_within",
          "window" => "seven_day",
          "within" => "1d"
        })

      alone = rule!(user, "alone")
      ruleset!(user, "one", [shared])
      ruleset!(user, "two", [shared])

      {:ok, view, _html} = live(conn, @path <> "?tab=rules")

      assert has_element?(view, "#rule-#{shared.id}", "weekly resets within 1d → priority 0")
      assert has_element?(view, "#rule-#{shared.id}", "in one, two")
      assert has_element?(view, "#rule-#{alone.id}", "in no ruleset")
      assert has_element?(view, "#new-rule", "+ New rule")
      refute has_element?(view, "#rules-empty-new")
    end

    test "never shows another person's rules or rulesets", %{conn: conn} do
      stranger = user_fixture()
      theirs = rule!(stranger, "their-secret-rule")
      ruleset!(stranger, "their-secret-set", [theirs])

      {:ok, _view, html} = live(conn, @path)
      refute html =~ "their-secret"
      {:ok, _view, html} = live(conn, @path <> "?tab=rules")
      refute html =~ "their-secret"
    end
  end

  describe "a rule" do
    test "is made from the editor, and the list shows it", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, @path <> "?rule=new")
      assert has_element?(view, "#rule-editor h2", "New rule")
      assert has_element?(view, "#rule-kind option", "always")

      render_change(view, "rule:change", %{
        "rule" => %{"name" => "weekend-off", "kind" => "days", "effect" => "off"}
      })

      assert has_element?(view, "#rule-days input[type=checkbox][value=\"6\"]")
      refute has_element?(view, "#rule-priority")
      refute has_element?(view, "#rule-always-hint")

      render_change(view, "rule:change", %{"rule" => %{"name" => "x", "kind" => "always"}})
      assert has_element?(view, "#rule-always-hint", "otherwise")

      render_change(view, "rule:change", %{
        "rule" => %{"name" => "weekend-off", "kind" => "days", "effect" => "off"}
      })

      render_submit(view, "rule:save", %{
        "rule" => %{
          "name" => "weekend-off",
          "kind" => "days",
          "days" => ["", "6", "7"],
          "effect" => "off"
        }
      })

      assert_patch(view, @path <> "?tab=rules")

      assert %{rule: %{off: true, condition: %{"days" => [6, 7]}}} =
               saved_rule(user, "weekend-off")

      assert has_element?(view, "#rules", "days Sat, Sun → off")
    end

    test "is edited on what was saved, and saved again", %{conn: conn, user: user} do
      rule =
        rule!(user, "before-reset", %{
          "kind" => "resets_within",
          "window" => "five_hour",
          "within" => "30m",
          "priority" => "3"
        })

      {:ok, view, _html} = live(conn, @path <> "?rule=#{rule.id}")
      assert has_element?(view, "#rule-editor h2", "Edit rule")
      assert has_element?(view, ~s(#rule-name[value="before-reset"]))
      assert has_element?(view, ~s(#rule-within[value="30m"]))
      assert has_element?(view, ~s(#rule-priority[value="3"]))
      assert has_element?(view, "#rule-kind option[selected][value=resets_within]")

      render_submit(view, "rule:save", %{
        "rule" => %{
          "name" => "before-reset",
          "kind" => "resets_within",
          "window" => "seven_day",
          "within" => "2h",
          "effect" => "priority",
          "priority" => "9"
        }
      })

      assert %{rule: %{priority: 9, condition: %{"seconds" => 7200, "window" => "seven_day"}}} =
               saved_rule(user, "before-reset")
    end

    test "says which ruleset holds it, and that a change reaches them", %{conn: conn, user: user} do
      rule = rule!(user, "shared")
      ruleset!(user, "max-account", [rule])
      ruleset!(user, "spare", [rule])

      {:ok, view, _html} = live(conn, @path <> "?rule=#{rule.id}")
      assert has_element?(view, "#rule-holders", "In 2 rulesets, max-account, spare")
      assert has_element?(view, "#rule-holders", "from the next pick")
    end

    test "a refused value is said beside its field, keeps what was typed and stores nothing", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, @path <> "?rule=new")

      params = %{
        "name" => "",
        "kind" => "resets_within",
        "window" => "five_hour",
        "within" => "9d",
        "effect" => "priority",
        "priority" => "100"
      }

      render_change(view, "rule:change", %{"rule" => params})
      html = render_submit(view, "rule:save", %{"rule" => params})

      assert has_element?(view, "#rule-name-error", "can't be blank")
      assert has_element?(view, "#rule-within-error", "up to 7d")
      assert has_element?(view, "#rule-priority-error", "0 to 99")
      assert html =~ ~s(value="9d")
      assert Rules.list_rules(user) == []

      # The next change is a fresh start for the messages, and keeps what is typed.
      render_change(view, "rule:change", %{"rule" => %{params | "name" => "ok"}})
      refute has_element?(view, "#rule-name-error")
      refute has_element?(view, "#rule-within-error")
      assert render(view) =~ ~s(value="ok")
    end

    test "a name already used is refused beside the name", %{conn: conn, user: user} do
      rule!(user, "taken")
      {:ok, view, _html} = live(conn, @path <> "?rule=new")

      render_submit(view, "rule:save", %{
        "rule" => %{"name" => "taken", "kind" => "always", "effect" => "off"}
      })

      assert has_element?(view, "#rule-name-error", "already")
      assert length(Rules.list_rules(user)) == 1
    end

    test "is deleted, and the list no longer has it", %{conn: conn, user: user} do
      rule = rule!(user, "doomed")
      {:ok, view, _html} = live(conn, @path <> "?rule=#{rule.id}")
      render_click(view, "rule:delete", %{})
      assert_patch(view, @path <> "?tab=rules")
      assert Rules.list_rules(user) == []
      assert has_element?(view, "#rules-empty")
    end

    test "is refused deletion while a ruleset holds it, naming them in a notice at the top", %{
      conn: conn,
      user: user
    } do
      rule = rule!(user, "shared")
      ruleset!(user, "max-account", [rule])
      ruleset!(user, "spare", [rule])
      {:ok, view, _html} = live(conn, @path <> "?rule=#{rule.id}")

      render_click(view, "rule:delete", %{})

      assert has_element?(view, "#refusal.ui-notice--danger", "max-account")
      assert has_element?(view, "#refusal", "spare")
      assert has_element?(view, "#refusal", "Take it out of them first")
      assert Repo.get(Rule, rule.id)
    end

    test "an edit after a refused deletion takes the notice away", %{conn: conn, user: user} do
      rule = rule!(user, "shared")
      ruleset!(user, "max-account", [rule])
      {:ok, view, _html} = live(conn, @path <> "?rule=#{rule.id}")

      render_click(view, "rule:delete", %{})
      assert has_element?(view, "#refusal")

      render_change(view, "rule:change", %{"rule" => %{"name" => "shared-2", "kind" => "always"}})
      refute has_element?(view, "#refusal")
    end

    test "names a project only of the viewer's, and offers theirs as toggles", %{
      conn: conn,
      user: user
    } do
      mine = ForgeFixtures.project_fixture() |> ForgeFixtures.join!(user, :member)
      theirs = ForgeFixtures.project_fixture()
      {:ok, view, _html} = live(conn, @path <> "?rule=new")

      render_change(view, "rule:change", %{
        "rule" => %{"name" => "p", "kind" => "project", "effect" => "off"}
      })

      assert has_element?(view, ~s(#rule-project input[value="#{mine.id}"]))
      refute has_element?(view, ~s(#rule-project input[value="#{theirs.id}"]))

      # By hand, with a project the viewer is not in.
      render_submit(view, "rule:save", %{
        "rule" => %{
          "name" => "p",
          "kind" => "project",
          "effect" => "off",
          "projects" => ["", theirs.id]
        }
      })

      assert has_element?(view, "#rule-projects-note", "not in")
      assert Rules.list_rules(user) == []
    end

    test "a project the owner has left is drawn as such, so it can be taken out", %{
      conn: conn,
      user: user
    } do
      project = ForgeFixtures.project_fixture() |> ForgeFixtures.join!(user, :member)

      rule =
        rule!(user, "game-only", %{
          "kind" => "project",
          "projects" => [project.id],
          "effect" => "off"
        })

      Repo.delete_all(from m in Forge.Projects.Member, where: m.project_id == ^project.id)

      {:ok, _view, html} = live(conn, @path <> "?rule=#{rule.id}")
      assert html =~ "a project you are no longer in"
      {:ok, _view, html} = live(conn, @path <> "?tab=rules")
      assert html =~ "a project you are no longer in"
    end

    test "a hostile name of 100 characters is text, cut in the list and whole in its title", %{
      conn: conn,
      user: user
    } do
      name = "<script>alert(1)</script>" <> String.duplicate("x", 75)
      assert String.length(name) == 100
      rule = rule!(user, name)

      {:ok, view, html} = live(conn, @path <> "?tab=rules")
      refute html =~ "<script>alert(1)"
      assert html =~ "&lt;script&gt;"

      row = view |> element("#rule-#{rule.id} .you-credential-name") |> render()
      assert row =~ ~s|title="&lt;script&gt;alert(1)&lt;/script&gt;|
      assert row =~ String.duplicate("x", 75)
    end

    test "a foreign id in the address is the not-found page, and another's rule stays hers", %{
      conn: conn
    } do
      stranger = user_fixture()
      theirs = rule!(stranger, "theirs")

      assert_error_sent(404, fn -> get(conn, @path <> "?rule=#{theirs.id}") end)
      assert_error_sent(404, fn -> get(conn, @path <> "?rule=not-an-id") end)
      assert Repo.get(Rule, theirs.id)
    end

    test "a hand-sent save or delete in the editor of another's rule changes nothing", %{
      conn: conn,
      user: user
    } do
      mine = rule!(user, "mine")
      stranger = user_fixture()
      theirs = rule!(stranger, "theirs")

      {:ok, view, _html} = live(conn, @path <> "?rule=#{mine.id}")
      # The id is the server's, from the address: nothing the client sends names another.
      render_submit(view, "rule:save", %{
        "rule" => %{"id" => theirs.id, "name" => "stolen", "kind" => "always", "effect" => "off"}
      })

      assert Repo.get!(Rule, theirs.id).name == "theirs"
      assert Repo.get!(Rule, mine.id).name == "stolen"
    end
  end

  describe "a ruleset" do
    test "a refused save keeps the name and the rules chosen, and the next change clears the message",
         %{conn: conn, user: user} do
      a = rule!(user, "rule-a")
      {:ok, view, _html} = live(conn, @path <> "?ruleset=new")

      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "", "add" => a.id}})
      render_click(view, "ruleset:add", %{})

      render_submit(view, "ruleset:save", %{"ruleset" => %{"name" => "", "rules" => [a.id]}})
      assert has_element?(view, "#ruleset-name-error", "can't be blank")
      assert has_element?(view, "#entry-#{a.id}")
      assert Rules.list_rulesets(user) == []

      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "mine", "rules" => [a.id]}})

      refute has_element?(view, "#ruleset-name-error")
      assert has_element?(view, "#entry-#{a.id}")
      assert render(view) =~ ~s(value="mine")
    end

    test "is made with rules added in order, and saved in that order", %{conn: conn, user: user} do
      a = rule!(user, "rule-a")
      b = rule!(user, "rule-b")
      {:ok, view, _html} = live(conn, @path <> "?ruleset=new")
      assert has_element?(view, "#ruleset-editor h2", "New ruleset")
      assert has_element?(view, "#ruleset-none")

      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "mine", "add" => b.id}})
      render_click(view, "ruleset:add", %{})

      render_change(view, "ruleset:change", %{
        "ruleset" => %{"name" => "mine", "rules" => [b.id], "add" => a.id}
      })

      render_click(view, "ruleset:add", %{})

      assert has_element?(view, "#entry-#{b.id}")
      assert has_element?(view, "#entry-#{a.id}")
      refute has_element?(view, ~s(#ruleset-add option[value="#{a.id}"]))

      render_click(view, "ruleset:up", %{"id" => a.id})

      render_submit(view, "ruleset:save", %{
        "ruleset" => %{"name" => "mine", "rules" => [a.id, b.id]}
      })

      assert_patch(view, @path)
      assert %{rules: [%{name: "rule-a"}, %{name: "rule-b"}]} = Rules.list_rulesets(user) |> hd()
    end

    test "moves, takes out and refuses a move past either end", %{conn: conn, user: user} do
      [a, b, c] = for n <- ~w(a b c), do: rule!(user, "rule-" <> n)
      ruleset = ruleset!(user, "set", [a, b, c])
      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")

      order = fn ->
        view
        |> element("#ruleset-rules")
        |> render()
        |> then(&Regex.scan(~r/entry-([0-9a-f-]{36})/, &1))
        |> Enum.map(&List.last/1)
      end

      assert order.() == [a.id, b.id, c.id]

      render_click(view, "ruleset:down", %{"id" => a.id})
      assert order.() == [b.id, a.id, c.id]
      render_click(view, "ruleset:up", %{"id" => b.id})
      assert order.() == [b.id, a.id, c.id]
      render_click(view, "ruleset:down", %{"id" => c.id})
      assert order.() == [b.id, a.id, c.id]
      render_click(view, "ruleset:remove", %{"id" => a.id})
      assert order.() == [b.id, c.id]
      render_click(view, "ruleset:up", %{"id" => "not-in-it"})
      assert order.() == [b.id, c.id]

      # Not stored until it is saved.
      assert %{rules: [_, _, _]} = Rules.get_ruleset(user, ruleset.id)
    end

    test "each of ↑, ↓ and × is a button of its own, the first up and the last down being off", %{
      conn: conn,
      user: user
    } do
      [a, b] = for n <- ~w(a b), do: rule!(user, "rule-" <> n)
      ruleset = ruleset!(user, "set", [a, b])
      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")

      assert has_element?(view, ~s(#entry-#{a.id} button[phx-click="ruleset:up"][disabled]))
      refute has_element?(view, ~s(#entry-#{a.id} button[phx-click="ruleset:down"][disabled]))
      assert has_element?(view, ~s(#entry-#{b.id} button[phx-click="ruleset:down"][disabled]))
      assert has_element?(view, ~s(#entry-#{a.id} button[phx-click="ruleset:remove"]))
    end

    test "adds only the viewer's own rules, and only once", %{conn: conn, user: user} do
      mine = rule!(user, "mine")
      stranger = user_fixture()
      theirs = rule!(stranger, "theirs")
      {:ok, view, _html} = live(conn, @path <> "?ruleset=new")

      refute render(view) =~ "theirs"
      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "x", "add" => theirs.id}})
      render_click(view, "ruleset:add", %{})
      refute has_element?(view, "#entry-#{theirs.id}")

      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "x", "add" => mine.id}})
      render_click(view, "ruleset:add", %{})

      render_change(view, "ruleset:change", %{
        "ruleset" => %{"name" => "x", "rules" => [mine.id], "add" => mine.id}
      })

      render_click(view, "ruleset:add", %{})
      assert render(view) |> String.split("entry-#{mine.id}") |> length() == 2

      # By hand, a save naming another's rule is refused whole.
      render_submit(view, "ruleset:save", %{
        "ruleset" => %{"name" => "x", "rules" => [mine.id, theirs.id]}
      })

      assert has_element?(view, "#ruleset-rules-error")
      assert Rules.list_rulesets(user) == []
    end

    test "says what the priority is when none holds, and what its catch-all makes it", %{
      conn: conn,
      user: user
    } do
      weekend =
        rule!(user, "weekend-off", %{"kind" => "days", "days" => ["6", "7"], "effect" => "off"})

      default = rule!(user, "default-5", %{"priority" => "5"})
      plain = ruleset!(user, "plain", [weekend])
      full = ruleset!(user, "full", [weekend, default])

      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{plain.id}")
      assert has_element?(view, "#ruleset-otherwise", "When none holds the priority is 0.")
      refute has_element?(view, "#ruleset-otherwise", "always holds")

      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{full.id}")

      assert has_element?(
               view,
               "#ruleset-otherwise",
               "Its last rule, default-5, always holds, so here it is 5."
             )
    end

    test "says which credentials follow it", %{conn: conn, user: user} do
      ruleset = ruleset!(user, "set", [])
      credential = ForgeFixtures.credential_fixture(user, name: "work-max")
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)

      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")
      assert has_element?(view, "#ruleset-followers", "Followed by work-max.")
    end

    test "is deleted, and the rules in it stay", %{conn: conn, user: user} do
      rule = rule!(user, "stays")
      ruleset = ruleset!(user, "goes", [rule])
      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")

      render_click(view, "ruleset:delete", %{})
      assert_patch(view, @path)
      assert Repo.get(Ruleset, ruleset.id) == nil
      assert Repo.get(Rule, rule.id)
    end

    test "is refused deletion while a credential follows it, naming it", %{conn: conn, user: user} do
      ruleset = ruleset!(user, "kept", [])
      credential = ForgeFixtures.credential_fixture(user, name: "work-max")
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)
      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")

      render_click(view, "ruleset:delete", %{})

      assert has_element?(view, "#refusal.ui-notice--danger", "work-max")
      assert has_element?(view, "#refusal", "Choose another ruleset")
      assert Repo.get(Ruleset, ruleset.id)
    end

    test "an edit after a refused deletion takes the notice away", %{conn: conn, user: user} do
      ruleset = ruleset!(user, "kept", [])
      credential = ForgeFixtures.credential_fixture(user, name: "work-max")
      {:ok, _} = Rules.follow(user, credential.id, ruleset.id)
      {:ok, view, _html} = live(conn, @path <> "?ruleset=#{ruleset.id}")

      render_click(view, "ruleset:delete", %{})
      assert has_element?(view, "#refusal")

      render_change(view, "ruleset:change", %{"ruleset" => %{"name" => "kept-2", "rules" => []}})
      refute has_element?(view, "#refusal")
    end

    test "a refused name is said beside it and stores nothing", %{conn: conn, user: user} do
      ruleset!(user, "taken", [])
      {:ok, view, _html} = live(conn, @path <> "?ruleset=new")

      render_submit(view, "ruleset:save", %{"ruleset" => %{"name" => "taken"}})
      assert has_element?(view, "#ruleset-name-error", "already")
      render_submit(view, "ruleset:save", %{"ruleset" => %{"name" => ""}})
      assert has_element?(view, "#ruleset-name-error", "can't be blank")
      assert length(Rules.list_rulesets(user)) == 1
    end

    test "a foreign id in the address is the not-found page", %{conn: conn} do
      stranger = user_fixture()
      theirs = ruleset!(stranger, "theirs", [])
      assert_error_sent(404, fn -> get(conn, @path <> "?ruleset=#{theirs.id}") end)
    end

    test "a hostile name of 100 characters is text, cut in the list, whole in its title", %{
      conn: conn,
      user: user
    } do
      name = "<b>bold</b>" <> String.duplicate("y", 89)
      ruleset = ruleset!(user, name, [])

      {:ok, _view, html} = live(conn, @path)
      refute html =~ "<b>bold</b>"
      assert html =~ "&lt;b&gt;bold&lt;/b&gt;"
      assert html =~ ~s(id="ruleset-#{ruleset.id}")
    end
  end

  # What a rejoin does: LiveView re-mounts at the same address and replays the form's change with
  # what was in the DOM. `render_change/3` on the form is that event (`ForgeWeb.ReconnectTest`).
  describe "a reconnect is not a reload" do
    test "the rule editor gets back the kind and what was typed in it", %{conn: conn} do
      draft = %{
        "name" => "weekends",
        "kind" => "days",
        "days" => ["", "6", "7"],
        "effect" => "off"
      }

      {:ok, view, _html} = live(conn, @path <> "?rule=new")
      render_change(view, "rule:change", %{"rule" => draft})
      assert has_element?(view, "#rule-days")

      # The socket drops; the page mounts again at the same address, fresh, and the client replays.
      {:ok, rejoined, fresh} = live(conn, @path <> "?rule=new")
      refute fresh =~ "rule-days"
      html = render_change(rejoined, "rule:change", %{"rule" => draft})

      assert html =~ ~s(value="weekends")
      assert has_element?(rejoined, "#rule-kind option[selected][value=days]")
      assert has_element?(rejoined, ~s(#rule-days input[value="6"][checked]))
      assert has_element?(rejoined, ~s(#rule-days input[value="7"][checked]))
      refute has_element?(rejoined, ~s(#rule-days input[value="1"][checked]))
    end

    test "the ruleset editor gets back its order", %{conn: conn, user: user} do
      [a, b] = for n <- ~w(a b), do: rule!(user, "rule-" <> n)
      {:ok, _view, _html} = live(conn, @path <> "?ruleset=new")
      {:ok, rejoined, _fresh} = live(conn, @path <> "?ruleset=new")

      html =
        render_change(rejoined, "ruleset:change", %{
          "ruleset" => %{"name" => "kept", "rules" => [b.id, a.id], "add" => ""}
        })

      assert html =~ ~s(value="kept")
      [first, second] = Regex.scan(~r/entry-([0-9a-f-]{36})/, html) |> Enum.map(&List.last/1)
      assert {first, second} == {b.id, a.id}
    end

    test "both editors are forms with an id and a phx-change, which is what a rejoin replays", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, @path <> "?rule=new")

      assert has_element?(
               view,
               ~s(form#rule-form[phx-change="rule:change"][phx-submit="rule:save"])
             )

      ruleset!(user, "x", [])
      {:ok, view, _html} = live(conn, @path <> "?ruleset=new")

      assert has_element?(
               view,
               ~s(form#ruleset-form[phx-change="ruleset:change"][phx-submit="ruleset:save"])
             )
    end
  end
end
