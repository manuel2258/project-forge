defmodule Forge.Credentials.PriorityTest do
  @moduledoc """
  A credential's priority now: the first rule that holds decides, and none is 0
  (`docs/design/credentials.md` § Rules and rulesets); and the cases and line the You page draws
  (`docs/design/ui.md` § Account settings).
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Credentials.Priority

  # A Saturday.
  @facts %{now: ~U[2026-12-05 15:10:00Z], windows: %{}, used: 0}
  @game "game-id"
  @site "site-id"

  defp rule(name, condition, effect),
    do: %{
      name: name,
      condition: condition,
      off: effect == :off,
      priority: if(effect == :off, do: nil, else: effect)
    }

  defp weekend, do: %{"kind" => "days", "days" => [6, 7]}
  defp always, do: %{"kind" => "always"}
  @names %{@game => "game", @site => "site"}

  defp project(id), do: %{"kind" => "project", "op" => "one_of", "project_ids" => [id]}
  defp model(name), do: %{"kind" => "model", "op" => "one_of", "models" => [name]}
  defp chat, do: %{"kind" => "chat_or_job", "is" => "chat"}
  defp job, do: %{"kind" => "chat_or_job", "is" => "job"}

  describe "now" do
    test "is 0 with no rule, and 0 when none holds" do
      assert Priority.now([], @facts) == {0, nil}

      assert Priority.now([rule("monday", %{"kind" => "days", "days" => [1]}, 4)], @facts) ==
               {0, nil}
    end

    test "is the effect of the first rule that holds, not the last" do
      rules = [
        rule("first", weekend(), 3),
        rule("second", weekend(), 7),
        rule("otherwise", always(), 9)
      ]

      assert {3, %{name: "first"}} = Priority.now(rules, @facts)
    end

    test "falls to an always rule placed last" do
      rules = [
        rule("monday", %{"kind" => "days", "days" => [1]}, 3),
        rule("otherwise", always(), 9)
      ]

      assert {9, %{name: "otherwise"}} = Priority.now(rules, @facts)
    end

    test "off is an effect of its own" do
      assert {:off, %{name: "weekend-off"}} =
               Priority.now([rule("weekend-off", weekend(), :off)], @facts)

      assert Priority.effect([rule("weekend-off", weekend(), :off)], @facts) == :off
    end

    test "a condition that cannot be known does not hold, so the next rule is read" do
      rules = [
        rule(
          "soon",
          %{"kind" => "resets_within", "window" => "five_hour", "seconds" => 600},
          :off
        ),
        rule("otherwise", always(), 2)
      ]

      assert Priority.effect(rules, @facts) == 2
    end
  end

  describe "cases" do
    defp works(chats, projects \\ [@game]),
      do:
        for(
          chat? <- chats,
          project_id <- projects,
          do: %{chat?: chat?, project_id: project_id, model: nil}
        )

    test "one answer when no rule is about the work" do
      rules = [rule("weekend-off", weekend(), :off)]

      assert {:one, {:off, %{name: "weekend-off"}}} =
               Priority.cases(rules, @facts, works([true, false]))
    end

    test "no works and no rules is priority 0" do
      assert {:one, {0, nil}} = Priority.cases([], @facts, [])
    end

    test "splits by chat and job when that is what the rules turn on" do
      rules = [rule("chats-first", chat(), 0), rule("jobs-off", job(), :off)]

      assert {:split,
              [{"chats", {0, %{name: "chats-first"}}}, {"jobs", {:off, %{name: "jobs-off"}}}]} =
               Priority.cases(rules, @facts, works([true, false]))
    end

    test "splits by project, named" do
      rules = [
        rule("game-first", %{"kind" => "project", "op" => "one_of", "project_ids" => [@game]}, 0),
        rule("rest", always(), 5)
      ]

      names = %{@game => "game", @site => "site"}

      assert {:split, [{"game", {0, _}}, {"site", {5, _}}]} =
               Priority.cases(rules, @facts, works([false], [@game, @site]), names)
    end

    test "lists the combinations when two things decide it together" do
      rules = [
        rule("chats-first", chat(), 0),
        rule("game-1", %{"kind" => "project", "op" => "one_of", "project_ids" => [@game]}, 1),
        rule("rest", always(), :off)
      ]

      names = %{@game => "game", @site => "site"}
      works = works([true, false], [@game, @site])

      # Neither the chat nor the project alone decides it: a chat is 0 anywhere, a job is 1 in the
      # game and off elsewhere.
      assert {:split, parts} = Priority.cases(rules, @facts, works, names)

      assert [
               {"chats in game", {0, %{name: "chats-first"}}},
               {"chats in site", {0, %{name: "chats-first"}}},
               {"jobs in game", {1, %{name: "game-1"}}},
               {"jobs in site", {:off, %{name: "rest"}}}
             ] = parts

      assert Priority.line({:split, parts}) ==
               "now: chats in game 0, by chats-first; chats in site 0, by chats-first; " <>
                 "jobs in game 1, by game-1; jobs in site off, by rest"
    end

    test "names the model beside the rest when the model decides with something else" do
      rules = [
        rule("chat-0", chat(), 0),
        rule("x-off", %{"kind" => "model", "op" => "one_of", "models" => ["x"]}, :off),
        rule("rest", always(), 5)
      ]

      works =
        for chat? <- [true, false], model <- ["x", nil] do
          %{chat?: chat?, project_id: @game, model: model}
        end

      assert {:split, parts} = Priority.cases(rules, @facts, works, %{@game => "game"})

      assert Enum.map(parts, &elem(&1, 0)) == [
               "chats on no model",
               "chats on x",
               "jobs on no model",
               "jobs on x"
             ]
    end

    # The rules read in order, each about one thing, so the result depends on two things together
    # when a later rule only decides what an earlier one did not. Jobs only, three works: the
    # model decides at game (5 or off) and the project decides at x (5 or 1).
    test "names the project and the model together when they decide it and the chat does not" do
      rules = [
        rule("y-off", model("y"), :off),
        rule("site-1", project(@site), 1),
        rule("rest", always(), 5)
      ]

      works = [
        %{chat?: false, project_id: @game, model: "x"},
        %{chat?: false, project_id: @game, model: "y"},
        %{chat?: false, project_id: @site, model: "x"}
      ]

      assert {:split, parts} = Priority.cases(rules, @facts, works, @names)

      assert Enum.map(parts, &elem(&1, 0)) == ["game on x", "game on y", "site on x"]

      assert Priority.line({:split, parts}) ==
               "now: game on x 5, by rest; game on y off, by y-off; site on x 1, by site-1"
    end

    # Four works, each of the last three differing from the first in one thing only, and each of
    # those changing the result: no two of the three things decide it, so all three are named.
    test "names the chat, the project and the model together when only all three decide it" do
      rules = [
        rule("y-off", model("y"), :off),
        rule("site-1", project(@site), 1),
        rule("chat-2", chat(), 2),
        rule("rest", always(), 5)
      ]

      works = [
        %{chat?: true, project_id: @game, model: "x"},
        %{chat?: true, project_id: @game, model: "y"},
        %{chat?: true, project_id: @site, model: "x"},
        %{chat?: false, project_id: @game, model: "x"}
      ]

      assert {:split, parts} = Priority.cases(rules, @facts, works, @names)

      assert Priority.line({:split, parts}) ==
               "now: chats in game on x 2, by chat-2; chats in game on y off, by y-off; " <>
                 "chats in site on x 1, by site-1; jobs in game on x 5, by rest"
    end

    test "two works that share an effect from different rules are not merged" do
      # Both are priority 0, by different rules: the line must say which rule for which work.
      rules = [rule("chats-0", chat(), 0), rule("jobs-0", job(), 0)]

      assert {:split, [{"chats", {0, %{name: "chats-0"}}}, {"jobs", {0, %{name: "jobs-0"}}}]} =
               Priority.cases(rules, @facts, works([true, false]))
    end

    test "depends when the split would not fit a line" do
      long = String.duplicate("n", 100)
      rules = [rule(long, chat(), 0), rule(long <> "2", job(), :off)]
      assert Priority.cases(rules, @facts, works([true, false])) == :depends
    end

    # The line is drawn whole up to 160 characters and is *depends* from 161: `now: chats 0, by `
    # and `; jobs off, by ` are 32 characters, and the two rule names are the rest.
    test "a line of exactly 160 characters is drawn and one of 161 is not" do
      split = fn jobs_rule ->
        rules = [rule(String.duplicate("a", 64), chat(), 0), rule(jobs_rule, job(), :off)]
        Priority.cases(rules, @facts, works([true, false]))
      end

      assert {:split, parts} = split.(String.duplicate("b", 64))
      assert String.length(Priority.line({:split, parts})) == 160

      assert split.(String.duplicate("b", 65)) == :depends
    end

    test "reads each model a rule names, and none" do
      rules = [
        rule("opus", %{"kind" => "model", "op" => "one_of", "models" => ["opus"]}, 0),
        rule("rest", always(), 3)
      ]

      works = [
        %{chat?: false, project_id: @game, model: "opus"},
        %{chat?: false, project_id: @game, model: nil}
      ]

      assert {:split, [{"no model", {3, _}}, {"opus", {0, _}}]} =
               Priority.cases(rules, @facts, works)
    end
  end

  describe "off?" do
    test "is whether any of the work the cases name is switched off, and not for depends" do
      off = {:off, %{name: "x"}}
      zero = {0, %{name: "y"}}

      assert Priority.off?({:one, off})
      refute Priority.off?({:one, zero})
      assert Priority.off?({:split, [{"chats", zero}, {"jobs", off}]})
      refute Priority.off?({:split, [{"chats", zero}, {"jobs", {5, nil}}]})
      # Nothing says it is off: the line draws in the ordinary colour.
      refute Priority.off?(:depends)
    end
  end

  describe "line" do
    test "says the priority and the rule, off, and a ruleset or none" do
      assert Priority.line({:one, {:off, %{name: "weekend-off"}}}) == "now: off, by weekend-off"

      assert Priority.line({:one, {0, %{name: "before-5h-reset"}}}) ==
               "now: priority 0, by before-5h-reset"

      assert Priority.line({:one, {0, nil}}, false) == "now: priority 0, no ruleset"
      assert Priority.line({:one, {0, nil}}, true) == "now: priority 0, no rule holds"
      assert Priority.line(:depends) == "now: depends on the work"
    end

    test "lists the cases of a split" do
      split =
        {:split, [{"chats", {0, %{name: "chats-first"}}}, {"jobs", {:off, %{name: "jobs-off"}}}]}

      assert Priority.line(split) == "now: chats 0, by chats-first; jobs off, by jobs-off"
    end
  end

  describe "foot (the card on /usage)" do
    test "says the row's words with a dot where the row has a comma" do
      assert Priority.foot({:one, {0, %{name: "max-first"}}}, true) == "priority 0 · by max-first"
      assert Priority.foot({:one, {:off, %{name: "weekend-off"}}}, true) == "off · by weekend-off"
      assert Priority.foot({:one, {0, nil}}, false) == "priority 0 · no ruleset"
      assert Priority.foot({:one, {0, nil}}, true) == "priority 0 · no rule holds"
    end

    test "lists the cases of a split as the row does, and says when it depends" do
      split =
        {:split, [{"chats", {0, %{name: "chats-first"}}}, {"jobs", {:off, %{name: "jobs-off"}}}]}

      assert Priority.foot(split, true) == "chats 0, by chats-first; jobs off, by jobs-off"
      assert Priority.foot(:depends, true) == "depends on the work"
    end
  end

  describe "all_off" do
    test "names the rules when every kind of work is off, once each" do
      assert Priority.all_off({:one, {:off, %{name: "weekend-off"}}}) == ["weekend-off"]

      split = {:split, [{"chats", {:off, %{name: "a"}}}, {"jobs", {:off, %{name: "b"}}}]}
      assert Priority.all_off(split) == ["a", "b"]

      same = {:split, [{"chats", {:off, %{name: "a"}}}, {"jobs", {:off, %{name: "a"}}}]}
      assert Priority.all_off(same) == ["a"]
    end

    test "is nil when any work can still be given the credential" do
      assert Priority.all_off({:one, {0, nil}}) == nil

      assert Priority.all_off({:split, [{"chats", {0, nil}}, {"jobs", {:off, %{name: "b"}}}]}) ==
               nil

      assert Priority.all_off(:depends) == nil
    end
  end

  test "a rule is said as its condition and what it does" do
    names = %{}
    assert Priority.sentence(rule("a", weekend(), :off), names) == "days Sat, Sun → off"
    assert Priority.sentence(rule("a", always(), 5), names) == "always → priority 5"
  end
end
