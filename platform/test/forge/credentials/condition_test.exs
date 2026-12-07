defmodule Forge.Credentials.ConditionTest do
  @moduledoc """
  What a rule's one condition reads from a form, when it holds, and how it is said
  (`docs/design/credentials.md` § Rules and rulesets): every boundary the note states, and every
  refusal a person can meet.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Credentials.Condition

  # A Saturday.
  @now ~U[2026-12-05 15:10:00Z]
  @game "11111111-1111-1111-1111-111111111111"
  @site "22222222-2222-2222-2222-222222222222"

  defp parsed(params, projects \\ [@game, @site]) do
    {:ok, condition} = Condition.parse(params, projects)
    condition
  end

  defp holds?(params, facts \\ %{}),
    do: Condition.holds?(parsed(params), Map.merge(%{now: @now}, facts))

  defp refused(params, projects \\ [@game, @site]) do
    {:error, errors} = Condition.parse(params, projects)
    errors
  end

  defp window(resets_in, utilization \\ nil),
    do: %{
      resets_at: DateTime.add(@now, resets_in, :second),
      utilization: utilization,
      limited: false
    }

  describe "always" do
    test "holds for anything" do
      assert holds?(%{"kind" => "always"})
    end
  end

  describe "days" do
    test "holds on a chosen day, Monday being 1" do
      assert holds?(%{"kind" => "days", "days" => ["6", "7"]})
      refute holds?(%{"kind" => "days", "days" => ["1", "2"]})
      assert holds?(%{"kind" => "days", "days" => ["1"]}, %{now: ~U[2026-12-07 00:00:00Z]})
    end

    test "needs a day, and ignores what is not one" do
      assert refused(%{"kind" => "days", "days" => []}) == %{"days" => "choose at least one day"}
      assert refused(%{"kind" => "days", "days" => ["0", "8", "x"]})["days"]
      assert parsed(%{"kind" => "days", "days" => ["7", "6", "6"]})["days"] == [6, 7]
    end
  end

  describe "hours" do
    test "include the start and not the end" do
      params = %{"kind" => "hours", "from" => "15:10", "to" => "15:11"}
      assert holds?(params)
      refute holds?(params, %{now: ~U[2026-12-05 15:11:00Z]})
      refute holds?(params, %{now: ~U[2026-12-05 15:09:59Z]})
    end

    test "cross midnight when the end is before the start" do
      params = %{"kind" => "hours", "from" => "22:00", "to" => "06:00"}
      assert holds?(params, %{now: ~U[2026-12-05 23:30:00Z]})
      assert holds?(params, %{now: ~U[2026-12-05 05:59:00Z]})
      refute holds?(params, %{now: ~U[2026-12-05 06:00:00Z]})
      refute holds?(params, %{now: ~U[2026-12-05 12:00:00Z]})
      assert holds?(params, %{now: ~U[2026-12-05 22:00:00Z]})
    end

    test "refuse what is not a time of day, and the same start and end" do
      assert refused(%{"kind" => "hours", "from" => "9", "to" => "18:00"}) |> Map.has_key?("from")

      assert refused(%{"kind" => "hours", "from" => "09:00", "to" => "24:00"})
             |> Map.has_key?("to")

      assert refused(%{"kind" => "hours", "from" => "09:00", "to" => "09:00"})
             |> Map.has_key?("to")
    end
  end

  describe "dates" do
    test "include both ends" do
      params = %{"kind" => "dates", "date_from" => "2026-12-05", "date_to" => "2026-12-05"}
      assert holds?(params)
      refute holds?(params, %{now: ~U[2026-12-06 00:00:00Z]})
      refute holds?(params, %{now: ~U[2026-12-04 23:59:59Z]})
    end

    test "span a year's end" do
      params = %{"kind" => "dates", "date_from" => "2026-12-24", "date_to" => "2027-01-02"}
      assert holds?(params, %{now: ~U[2027-01-02 12:00:00Z]})
      refute holds?(params, %{now: ~U[2027-01-03 12:00:00Z]})
    end

    test "refuse an end before the start and what is not a date" do
      assert refused(%{"kind" => "dates", "date_from" => "2026-12-05", "date_to" => "2026-12-04"})
             |> Map.has_key?("date_to")

      assert refused(%{"kind" => "dates", "date_from" => "soon", "date_to" => "2026-12-04"})
             |> Map.has_key?("date_from")
    end
  end

  describe "resets within" do
    @params %{"kind" => "resets_within", "window" => "five_hour", "within" => "30m"}

    test "holds when the reset is ahead and within the time, the limit included" do
      assert holds?(@params, %{windows: %{"five_hour" => window(1_800)}})
      refute holds?(@params, %{windows: %{"five_hour" => window(1_801)}})
    end

    test "does not hold for a reset that has passed, or is now" do
      refute holds?(@params, %{windows: %{"five_hour" => window(0)}})
      refute holds?(@params, %{windows: %{"five_hour" => window(-60)}})
    end

    test "does not hold when the window is unknown or is the other window" do
      refute holds?(@params, %{windows: %{}})
      refute holds?(@params, %{})
      refute holds?(@params, %{windows: %{"seven_day" => window(60)}})

      assert holds?(%{@params | "window" => "seven_day"}, %{windows: %{"seven_day" => window(60)}})
    end

    test "reads minutes, hours and days, from a minute to seven days" do
      for {text, seconds} <- [
            {"1m", 60},
            {"2h", 7_200},
            {"1d", 86_400},
            {"7d", 604_800},
            {"168h", 604_800}
          ] do
        assert parsed(%{@params | "within" => text})["seconds"] == seconds
      end

      for bad <- ["0m", "8d", "169h", "10081m", "30", "m", "1.5h", "", "1 d", "30s"] do
        assert %{"within" => _} = refused(%{@params | "within" => bad}), bad
      end
    end

    test "is said in the largest whole unit" do
      assert Condition.sentence(parsed(%{@params | "within" => "24h"}), %{}) ==
               "5-hour resets within 1d"

      assert Condition.sentence(parsed(%{@params | "within" => "90m"}), %{}) ==
               "5-hour resets within 90m"
    end
  end

  describe "window used" do
    @params %{
      "kind" => "window_used",
      "window" => "seven_day",
      "op" => "above",
      "percent" => "80"
    }

    test "is strict, and a figure of 0.8 is 80 percent exactly" do
      refute holds?(@params, %{windows: %{"seven_day" => window(60, 0.8)}})
      assert holds?(@params, %{windows: %{"seven_day" => window(60, 0.81)}})
      assert holds?(%{@params | "op" => "below"}, %{windows: %{"seven_day" => window(60, 0.79)}})
      refute holds?(%{@params | "op" => "below"}, %{windows: %{"seven_day" => window(60, 0.8)}})
    end

    test "does not hold with no figure, either way" do
      refute holds?(@params, %{windows: %{"seven_day" => window(60, nil)}})
      refute holds?(%{@params | "op" => "below"}, %{windows: %{"seven_day" => window(60, nil)}})
      refute holds?(%{@params | "op" => "below"}, %{windows: %{}})
    end

    test "refuses a percentage outside 0 to 100" do
      for bad <- ["101", "-1", "8.5", "abc", ""] do
        assert %{"percent" => _} = refused(%{@params | "percent" => bad}), bad
      end

      assert parsed(%{@params | "percent" => "0"})["percent"] == 0
      assert parsed(%{@params | "percent" => "100"})["percent"] == 100
    end
  end

  describe "used today" do
    @params %{"kind" => "used_today", "op" => "above", "tokens" => "4M"}

    test "is strict against the figure, and no usage is zero" do
      refute holds?(@params, %{used: 4_000_000})
      assert holds?(@params, %{used: 4_000_001})
      assert holds?(%{@params | "op" => "below"}, %{used: 3_999_999})
      assert holds?(%{@params | "op" => "below"}, %{})
      refute holds?(@params, %{})
    end

    test "refuses a figure that is not in the token notation" do
      assert %{"tokens" => message} = refused(%{@params | "tokens" => "lots"})
      assert message =~ "weighted tokens"
      assert parsed(@params)["tokens"] == 4_000_000
    end
  end

  describe "project" do
    @params %{"kind" => "project", "project_op" => "one_of", "projects" => [@game]}

    test "one of holds in a listed project, none of everywhere else" do
      assert holds?(@params, %{project_id: @game})
      refute holds?(@params, %{project_id: @site})
      refute holds?(%{@params | "project_op" => "none_of"}, %{project_id: @game})
      assert holds?(%{@params | "project_op" => "none_of"}, %{project_id: @site})
    end

    test "needs one, and only the owner's projects" do
      assert refused(%{@params | "projects" => []}) == %{
               "projects" => "choose at least one project"
             }

      assert refused(@params, [@site])["projects"] =~ "not in"

      # One of the owner's and one that is not: refused too, though the list is not all foreign.
      assert refused(%{@params | "projects" => [@game, @site]}, [@game])["projects"] =~ "not in"
      assert parsed(%{@params | "projects" => [@game, @site]})["project_ids"] == [@game, @site]
    end
  end

  describe "chat or job" do
    test "a chat is a chat and anything else is a job" do
      assert holds?(%{"kind" => "chat_or_job", "is" => "chat"}, %{chat?: true})
      refute holds?(%{"kind" => "chat_or_job", "is" => "chat"}, %{chat?: false})
      assert holds?(%{"kind" => "chat_or_job", "is" => "job"}, %{chat?: false})
      refute holds?(%{"kind" => "chat_or_job", "is" => "job"}, %{chat?: true})
    end

    test "needs a choice" do
      assert %{"is" => _} = refused(%{"kind" => "chat_or_job"})
    end
  end

  describe "model" do
    @params %{
      "kind" => "model",
      "model_op" => "one_of",
      "models" => "claude-opus-5, claude-haiku-5 ,,"
    }

    test "is read as typed, separated by commas" do
      assert parsed(@params)["models"] == ["claude-opus-5", "claude-haiku-5"]
    end

    test "one of holds for a listed model only, and not for no model" do
      assert holds?(@params, %{model: "claude-opus-5"})
      refute holds?(@params, %{model: "other"})
      refute holds?(@params, %{model: nil})
    end

    test "none of holds for another model, and for no model" do
      params = %{@params | "model_op" => "none_of"}
      refute holds?(params, %{model: "claude-opus-5"})
      assert holds?(params, %{model: "other"})
      assert holds?(params, %{model: nil})
    end

    test "needs a model, of at most 100 characters" do
      assert %{"models" => _} = refused(%{@params | "models" => " , "})
      assert %{"models" => _} = refused(%{@params | "models" => String.duplicate("m", 101)})
      assert parsed(%{@params | "models" => String.duplicate("m", 100)})
    end
  end

  test "an unknown kind is refused" do
    assert %{"kind" => _} = refused(%{"kind" => "moon"})
    assert %{"kind" => _} = refused(%{})
  end

  test "kinds put always first and name all ten" do
    assert [{"always", _} | _] = Condition.kinds()
    assert length(Condition.kinds()) == 10
  end

  describe "sentences" do
    test "say each kind in its own terms" do
      names = %{@game => "game"}

      assert Condition.sentence(parsed(%{"kind" => "always"}), names) == "always"

      assert Condition.sentence(parsed(%{"kind" => "days", "days" => ["6", "7"]}), names) ==
               "days Sat, Sun"

      assert Condition.sentence(
               parsed(%{"kind" => "hours", "from" => "22:00", "to" => "06:00"}),
               names
             ) ==
               "hours 22:00–06:00"

      assert Condition.sentence(
               parsed(%{
                 "kind" => "dates",
                 "date_from" => "2026-12-24",
                 "date_to" => "2027-01-02"
               }),
               names
             ) ==
               "dates 24 Dec – 2 Jan"

      assert Condition.sentence(
               parsed(%{
                 "kind" => "window_used",
                 "window" => "seven_day",
                 "op" => "above",
                 "percent" => "80"
               }),
               names
             ) ==
               "weekly used above 80%"

      assert Condition.sentence(
               parsed(%{"kind" => "used_today", "op" => "below", "tokens" => "4M"}),
               names
             ) ==
               "used today below 4M"

      assert Condition.sentence(
               parsed(%{
                 "kind" => "project",
                 "project_op" => "none_of",
                 "projects" => [@game, @site]
               }),
               names
             ) ==
               "project is none of game, a project you are no longer in"

      assert Condition.sentence(parsed(%{"kind" => "chat_or_job", "is" => "chat"}), names) ==
               "work is a chat"

      assert Condition.sentence(
               parsed(%{"kind" => "model", "model_op" => "one_of", "models" => "a, b"}),
               names
             ) == "model is one of a, b"
    end

    test "round-trip through to_params, so an editor opens on what was saved" do
      for params <- [
            %{"kind" => "always"},
            %{"kind" => "days", "days" => ["1", "7"]},
            %{"kind" => "hours", "from" => "09:00", "to" => "18:00"},
            %{"kind" => "dates", "date_from" => "2026-12-24", "date_to" => "2027-01-02"},
            %{"kind" => "resets_within", "window" => "seven_day", "within" => "2h"},
            %{
              "kind" => "window_used",
              "window" => "five_hour",
              "op" => "below",
              "percent" => "5"
            },
            %{"kind" => "used_today", "op" => "above", "tokens" => "800k"},
            %{"kind" => "project", "project_op" => "none_of", "projects" => [@game]},
            %{"kind" => "chat_or_job", "is" => "job"},
            %{"kind" => "model", "model_op" => "none_of", "models" => "a, b"}
          ] do
        condition = parsed(params)
        assert condition |> Condition.to_params() |> parsed() == condition
      end
    end
  end
end
