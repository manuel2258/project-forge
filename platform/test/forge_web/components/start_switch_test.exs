defmodule ForgeWeb.Components.StartSwitchTest do
  @moduledoc """
  The switch for how an attempt begins and the words for how one did
  (`docs/design/ui.md` § How a return starts): what the line under the switch says for each word,
  which word it opens on, what the form holds of a draft, and the words of a job's start. Pure.
  """

  use ForgeTest.Case, tier: :unit

  import Phoenix.LiveViewTest

  alias ForgeWeb.Components.StartSwitch

  defp decision(way, overrides \\ []) do
    Map.merge(
      %{way: way, by: :auto, reason: nil, size: nil, changed: false},
      Map.new(overrides)
    )
  end

  defp offer(ways, overrides \\ []) do
    Map.merge(
      %{
        state: "implementing",
        attempt: 2,
        previous: %{attempt: 1, ended: :converged, size: 412_000, same?: true, session?: true},
        carry?: true,
        allowed: ~w(auto resume compact fresh),
        opens_on: "auto",
        ways: ways
      },
      Map.new(overrides)
    )
  end

  defp compacting do
    offer(%{
      "auto" => decision(:compact, reason: :at_or_above, size: 412_000),
      "resume" => decision(:resume, by: :person, size: 412_000),
      "compact" => decision(:compact, by: :person, size: 412_000),
      "fresh" => decision(:fresh, by: :person)
    })
  end

  describe "view/2" do
    test "opens on the offer's word, and says what it does now" do
      assert %{switch?: true, selected: "auto", opened: "auto"} =
               view = StartSwitch.view(compacting(), nil)

      assert view.says ==
               "Compacts attempt #1's session first: its context is 412k, at or above 150k."

      assert view.title == "412,000 tokens"

      assert view.options ==
               [
                 {"Auto", "auto"},
                 {"Carry on", "resume"},
                 {"Compact", "compact"},
                 {"Fresh", "fresh"}
               ]
    end

    test "a typed word that is allowed is the one selected, and any other is ignored" do
      assert %{selected: "resume", says: says} = StartSwitch.view(compacting(), "resume")
      assert says == "Carries on from attempt #1's session (its context is 412k)."

      assert %{selected: "auto"} = StartSwitch.view(compacting(), "sideways")

      assert %{selected: "auto"} =
               StartSwitch.view(offer(compacting().ways, allowed: ~w(auto)), "fresh")
    end

    test "says what Fresh and a compaction do" do
      assert %{says: "Starts fresh, with nothing carried from the last attempt."} =
               StartSwitch.view(compacting(), "fresh")

      assert %{
               says: "Compacts attempt #1's session first, then carries on (its context is 412k)."
             } =
               StartSwitch.view(compacting(), "compact")
    end

    test "says why Auto does not carry, by the ending or by the instructions" do
      ended =
        offer(%{"auto" => decision(:fresh, reason: :ended)},
          previous: %{attempt: 3, ended: :error}
        )

      assert %{says: "Starts fresh: attempt #3 failed, which Auto does not carry on."} =
               StartSwitch.view(ended, nil)

      changed =
        offer(%{"auto" => decision(:fresh, by: :engine, reason: :instructions_changed)})

      assert %{says: says} = StartSwitch.view(changed, nil)
      assert says =~ "the instructions changed since attempt #1"
    end

    test "a person may carry across changed instructions, and is told they did" do
      # The form opens on *fresh* (the engine does not carry across changed instructions); the
      # person's pick of a carrying word is the choice that is sent.
      carried =
        offer(
          %{
            "fresh" => decision(:fresh, by: :engine, reason: :instructions_changed),
            "resume" => decision(:resume, by: :person, changed: true)
          },
          opens_on: "fresh"
        )

      assert %{says: says, selected: "resume", opened: "fresh"} =
               StartSwitch.view(carried, "resume")

      assert says =~ "Carries on from attempt #1's session"
      assert says =~ "The instructions changed since attempt #1; you chose to carry on anyway."
    end

    test "a size under the limit and a size that was not recorded" do
      below = offer(%{"auto" => decision(:resume, reason: :below, size: 120_000)})

      assert %{says: "Carries on from attempt #1's session: its context is 120k, below 150k."} =
               StartSwitch.view(below, nil)

      unknown = offer(%{"auto" => decision(:compact, reason: :no_size)})
      assert %{says: says} = StartSwitch.view(unknown, nil)
      assert says =~ "the size of its context was not recorded"
    end

    test "nothing to carry draws no switch, only the line" do
      none =
        offer(%{},
          carry?: false,
          allowed: ~w(auto fresh),
          previous: %{attempt: 1, session?: false}
        )

      assert %{switch?: false, options: [], says: says} = StartSwitch.view(none, "resume")
      assert says == "Starts fresh: attempt #1 kept no session to carry on."
    end

    test "no offer draws nothing" do
      assert StartSwitch.view(nil, "resume") == nil
    end
  end

  describe "switch/1" do
    defp draw(offer, drafts \\ %{}, way \\ "again") do
      render_component(&StartSwitch.switch/1, offer: offer, way: way, drafts: drafts)
    end

    test "draws four radios named start, the opening one checked, and what it was opened on" do
      html = draw(compacting())

      assert html =~ ~s(id="way-start-switch")
      assert html =~ ~s(name="start_opened" value="auto")
      assert html =~ ~s(name="start_for" value="again")
      assert length(Regex.scan(~r/name="start" value="/, html)) == 4
      assert html =~ ~r/name="start" value="auto"[^>]*checked/
      refute html =~ ~r/name="start" value="fresh"[^>]*checked/
    end

    test "holds the typed word for the way it was typed for, and for no other" do
      drafts = %{"ways-forward" => %{"start" => "fresh", "start_for" => "again"}}
      assert draw(compacting(), drafts, "again") =~ ~r/name="start" value="fresh"[^>]*checked/

      html = draw(compacting(), drafts, "to:planning")
      assert html =~ ~r/name="start" value="auto"[^>]*checked/
      refute html =~ ~r/name="start" value="fresh"[^>]*checked/
    end

    test "draws no radios where there is nothing to carry, and nothing for no offer" do
      none = offer(%{}, carry?: false, previous: %{attempt: 1, session?: false})
      html = draw(none)
      refute html =~ ~s(name="start")
      assert html =~ "kept no session to carry on"

      assert draw(nil) == ""
    end
  end

  describe "how a job began" do
    test "says the way and why, by who chose" do
      assert StartSwitch.began(%{way: :fresh, chosen_by: :first}) ==
               "Started fresh — the first attempt of the state"

      assert StartSwitch.began(%{way: :resume, chosen_by: :auto, reason: :below, size: 120_000}) ==
               "Carried on from the previous attempt's session — Auto: its context was 120k, below 150k"

      assert StartSwitch.began(%{
               way: :compact,
               chosen_by: :auto,
               reason: :at_or_above,
               size: 1_200_000
             }) =~
               "its context was 1.2M, at or above 150k"

      assert StartSwitch.began(%{way: :fresh, chosen_by: :engine, reason: :nothing_to_carry}) =~
               "kept no session"

      assert StartSwitch.began(%{way: :fresh, chosen_by: :engine, reason: :instructions_changed}) =~
               "the instructions changed"

      assert StartSwitch.began(%{way: :fresh, chosen_by: :auto, reason: :ended}) =~
               "does not carry on an attempt that ended that way"

      assert StartSwitch.began(%{way: :compact, chosen_by: :transition, reason: nil, size: nil}) ==
               "Compacted the previous attempt's session, then carried on — the workflow's transition says so"

      assert StartSwitch.began(%{way: :resume, chosen_by: :state, reason: :no_size, size: nil}) =~
               "the size of its context was not recorded"

      assert StartSwitch.began(nil) == nil
    end

    test "names who chose" do
      assert StartSwitch.chosen_by(%{chosen_by: :person}, "ana@example.test") ==
               "ana@example.test"

      assert StartSwitch.chosen_by(%{chosen_by: :person}, nil) == "a person"
      assert StartSwitch.chosen_by(%{chosen_by: :transition}, nil) =~ "on the transition"
      assert StartSwitch.chosen_by(%{chosen_by: :state}, nil) =~ "on the state"
      assert StartSwitch.chosen_by(%{chosen_by: :defaults}, nil) =~ "in its defaults"
      assert StartSwitch.chosen_by(%{chosen_by: :auto}, nil) =~ "Auto"
      assert StartSwitch.chosen_by(%{chosen_by: :first}, nil) == "forge"
    end

    test "names the transition, Auto's figure and a compaction's sizes" do
      edge = %{from: "reviewing", to: "implementing", outcome: "issues_found"}

      assert StartSwitch.chosen_by(%{chosen_by: :transition, transition: edge}, nil) ==
               "the workflow, on the transition (reviewing → implementing on issues_found)"

      assert StartSwitch.chosen_by(
               %{chosen_by: :transition, transition: %{edge | outcome: nil}},
               nil
             ) =~
               "(reviewing → implementing)"

      assert StartSwitch.chosen_by(%{chosen_by: :auto, reason: :at_or_above, size: 412_000}, nil) ==
               "Auto, 412k ≥ 150k"

      assert StartSwitch.chosen_by(%{chosen_by: :auto, reason: :below, size: 98_000}, nil) ==
               "Auto, 98k below 150k"

      assert StartSwitch.chosen_by(%{chosen_by: :auto, reason: :no_size, size: nil}, nil) ==
               "Auto, size not recorded"

      assert StartSwitch.how(%{way: :compact, compacted: %{before: 412_000, after: 31_000}}) ==
               "Compacted the previous attempt's session, then carried on · 412k → 31k"
    end

    test "says what a failed start was and that Run again starts fresh" do
      assert StartSwitch.failure(%{"step" => "compaction", "reason" => "compaction refused"}) ==
               "The compaction failed: compaction refused. Run again starts fresh."

      assert StartSwitch.failure(%{"step" => "session", "reason" => "its file is no longer kept"}) ==
               "The session could not be reopened: its file is no longer kept. Run again starts fresh."

      assert StartSwitch.failure(nil) == nil
    end

    test "the Steps row says it only where it is worth saying" do
      assert StartSwitch.step_word(%{way: :resume, chosen_by: :auto}) == "carried on"
      assert StartSwitch.step_word(%{way: :compact, chosen_by: :person}) == "compacted"
      assert StartSwitch.step_word(%{way: :fresh, chosen_by: :first}) == nil
      assert StartSwitch.step_word(%{way: :fresh, chosen_by: :person}) == "fresh"
      assert StartSwitch.step_word(nil) == nil
    end

    test "a row says what the way would do as drawn" do
      assert StartSwitch.short(compacting()) == " · compacts its session first (412k)"

      assert StartSwitch.short(offer(%{"auto" => decision(:resume)})) ==
               " · carries on its session"

      assert StartSwitch.short(offer(%{"auto" => decision(:fresh)})) == " · starts fresh"
      assert StartSwitch.short(offer(%{}, carry?: false)) =~ "no session to carry on"
      assert StartSwitch.short(nil) == ""
    end

    test "says what the engine found when it had nothing to carry, though the form draws no switch then" do
      line =
        StartSwitch.says(
          offer(%{}),
          "auto",
          decision(:fresh, by: :engine, reason: :nothing_to_carry)
        )

      assert line == "Starts fresh: attempt #1 kept no session to carry on."
    end

    test "says the limit the decision was set against, Auto's only where none was recorded" do
      by_size = %{way: :resume, chosen_by: :state, reason: :below, size: 170_000, limit: 200_000}
      assert StartSwitch.why(by_size) =~ "its context was 170k, below 200k"

      assert StartSwitch.why(%{by_size | reason: :at_or_above, limit: 100_000}) =~
               "170k, at or above 100k"

      assert StartSwitch.why(Map.delete(by_size, :limit)) =~ "below 150k"

      line =
        StartSwitch.says(
          offer(%{}),
          "auto",
          decision(:resume, reason: :below, size: 170_000, limit: 200_000)
        )

      assert line =~ "170k, below 200k"
    end

    test "rounds a figure for reading" do
      assert StartSwitch.rounded(nil) == "unknown"
      assert StartSwitch.rounded(999) == "999"
      assert StartSwitch.rounded(412_345) == "412k"
      assert StartSwitch.rounded(1_000_000) == "1M"
      assert StartSwitch.rounded(1_240_000) == "1.2M"
      assert StartSwitch.rounded(999_499) == "999k"
      assert StartSwitch.rounded(999_999) == "1M"
    end
  end
end
