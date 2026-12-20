defmodule Forge.Jobs.StartTest do
  @moduledoc """
  The rule for how a return to an agent state starts (`docs/design/workflow-grammar-v1.md` § How a
  return starts): `decide/2` over every ending, session, instructions and size, who chose and why,
  what a person's choice comes to against the workflow's, and what a client may type. Pure.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Jobs.Start

  defp previous(overrides \\ []) do
    Map.merge(
      %{id: "j1", attempt: 1, ended: :converged, session?: true, same?: true, size: 100_000},
      Map.new(overrides)
    )
  end

  defp facts(previous, attempt \\ 2), do: %{attempt: attempt, previous: previous}

  defp decide(choice, previous, source \\ :state),
    do: Start.decide(Start.request(choice, source), facts(previous))

  describe "decide/2: the first attempt and nothing to carry" do
    test "the first attempt begins fresh, by itself" do
      assert %{way: :fresh, by: :first, from: nil} =
               Start.decide(Start.request(:resume, :state), facts(nil, 1))
    end

    test "no previous attempt on a later one is nothing to carry, whatever was asked" do
      assert %{way: :fresh, by: :engine, reason: :nothing_to_carry} =
               Start.decide(Start.request(:resume, :person), facts(nil, 2))
    end

    test "a previous attempt that kept no session is nothing to carry, for every carrying word" do
      for choice <- [:auto, :resume, :compact, {:resume_below, 150_000, :fresh}] do
        assert %{way: :fresh, by: :engine, reason: :nothing_to_carry, previous: 1, from: nil} =
                 decide(choice, previous(session?: false))
      end
    end

    test "Fresh is the source's own choice and carries nothing" do
      assert %{way: :fresh, by: :person, reason: nil, from: nil, previous: 1} =
               decide(:fresh, previous(), :person)

      assert %{way: :fresh, by: :state} = decide(:fresh, previous())
    end
  end

  describe "decide/2: auto" do
    test "carries a converged or budget-exhausted attempt, by the size of its context" do
      for ended <- [:converged, :budget_exhausted] do
        assert %{way: :resume, reason: :below, size: 149_999, from: "j1"} =
                 decide(:auto, previous(ended: ended, size: 149_999))

        assert %{way: :compact, reason: :at_or_above, size: 150_000, from: "j1"} =
                 decide(:auto, previous(ended: ended, size: 150_000))

        assert %{way: :compact, reason: :no_size, size: nil} =
                 decide(:auto, previous(ended: ended, size: nil))
      end
    end

    test "starts fresh after any ending that says something about the work" do
      for ended <- [:error, :did_not_converge, :cancelled, nil] do
        assert %{way: :fresh, reason: :ended, previous_ended: ^ended, from: nil} =
                 decide(:auto, previous(ended: ended))
      end
    end

    test "starts fresh, by the engine, when the instructions changed" do
      assert %{way: :fresh, by: :engine, reason: :instructions_changed, changed: true} =
               decide(:auto, previous(same?: false))
    end
  end

  describe "decide/2: the limit a size was set against" do
    test "is Auto's 150k, or the workflow's own, and none where no size decided" do
      assert %{limit: 150_000} = decide(:auto, previous(size: 10))
      assert %{limit: 150_000, reason: :no_size} = decide(:auto, previous(size: nil))

      assert %{limit: 200_000, reason: :below} =
               decide({:resume_below, 200_000, :fresh}, previous(size: 170_000))

      assert %{limit: 100_000, reason: :at_or_above} =
               decide({:resume_below, 100_000, :compact}, previous(size: 170_000))

      assert %{limit: nil} = decide(:resume, previous())
      assert %{limit: nil} = decide(:fresh, previous())
      assert %{limit: nil} = decide(:auto, previous(ended: :error))
    end

    test "is written with the rest of the start, and on an extension's" do
      decision = decide(:auto, previous(size: 10))
      assert %{start_limit: 150_000, start_size: 10} = Start.columns(decision)
      assert %{start_limit: 150_000} = Start.extension_columns(decision)
    end
  end

  describe "decide/2: carrying words" do
    test "resume and compact carry after any ending, when a session was kept" do
      for ended <- [:converged, :error, :did_not_converge, :cancelled, nil] do
        old = previous(ended: ended)
        assert %{way: :resume, from: "j1", reason: nil} = decide(:resume, old)
        assert %{way: :compact, from: "j1", reason: nil} = decide(:compact, old)
      end
    end

    test "by size: below the limit resumes, at or above takes the other way" do
      assert %{way: :resume, reason: :below} =
               decide({:resume_below, 50_000, :compact}, previous(size: 49_999))

      assert %{way: :compact, reason: :at_or_above} =
               decide({:resume_below, 50_000, :compact}, previous(size: 50_000))

      assert %{way: :fresh, reason: :at_or_above, from: nil, size: 80_000} =
               decide({:resume_below, 50_000, :fresh}, previous(size: 80_000))

      assert %{way: :compact, reason: :no_size} =
               decide({:resume_below, 50_000, :compact}, previous(size: nil))

      assert %{way: :fresh, reason: :no_size} =
               decide({:resume_below, 50_000, :fresh}, previous(size: nil))
    end

    test "changed instructions stop the engine's carry and never a person's" do
      for choice <- [:resume, :compact, :auto] do
        assert %{way: :fresh, by: :engine, reason: :instructions_changed} =
                 decide(choice, previous(same?: false), :transition)
      end

      assert %{way: :resume, by: :person, changed: true, from: "j1"} =
               decide(:resume, previous(same?: false), :person)

      assert %{way: :compact, by: :person, changed: true} =
               decide(:compact, previous(same?: false), :person)
    end

    test "records the attempt, its ending and its size on the decision" do
      assert %{previous: 3, previous_ended: :budget_exhausted, size: 20_000} =
               decide(:resume, previous(attempt: 3, ended: :budget_exhausted, size: 20_000))
    end
  end

  describe "person_request/3" do
    @workflow Start.request(:compact, :transition)

    defp given(word), do: Start.person_request(word, @workflow, :system)

    test "nothing leaves the workflow's own request" do
      for word <- [nil, ""] do
        assert %{choice: :compact, source: :transition} = given(word)
      end

      assert %{choice: :fresh, source: :defaults} =
               Start.person_request("fresh", Start.request(:fresh, :defaults), :system)
    end

    test "a carrying word that is named is the person's even when it is the workflow's own" do
      for word <- ["compact", :compact] do
        assert %{choice: :compact, source: :person} = given(word)
      end

      # What lets them carry across changed instructions, which the engine's own request may not.
      changed = %{
        attempt: 2,
        previous: %{
          id: "p",
          attempt: 1,
          ended: :converged,
          session?: true,
          same?: false,
          size: 10
        }
      }

      assert %{way: :compact, by: :person, changed: true} =
               Start.decide(given("compact"), changed)

      assert %{way: :fresh, by: :engine, reason: :instructions_changed} =
               Start.decide(@workflow, changed)
    end

    test "another word is the person's, except Auto, which names the rule" do
      assert %{choice: :fresh, source: :person} = given("fresh")
      assert %{choice: :resume, source: :person} = given(:resume)
      assert %{choice: :auto, source: :auto} = given("auto")
    end
  end

  describe "words and parse/2" do
    test "an extension may not start fresh" do
      assert Start.words(:extend) == ~w(auto resume compact)
      assert Start.words(:again) == ~w(auto resume compact fresh)
      assert Start.words(:move) == ~w(auto resume compact fresh)
    end

    test "reads a word, nothing, or the words that were allowed" do
      assert Start.parse(nil, :move) == {:ok, nil}
      assert Start.parse("", :again) == {:ok, nil}
      assert Start.parse("compact", :move) == {:ok, :compact}
      assert Start.parse(:fresh, :again) == {:ok, :fresh}

      assert Start.parse("fresh", :extend) ==
               {:error, {:start, {:invalid, "fresh"}, ~w(auto resume compact)}}

      assert Start.parse("sideways", :move) ==
               {:error, {:start, {:invalid, "sideways"}, ~w(auto resume compact fresh)}}

      assert {:error, {:start, {:invalid, 7}, _allowed}} = Start.parse(7, :move)
    end

    test "explains a refusal in words that name what is allowed" do
      assert Start.explain({:invalid, "x"}, ~w(auto fresh)) == "start must be one of auto, fresh"

      assert Start.explain(:nothing_to_carry, ~w(auto fresh)) =~
               "kept none; start must be auto or fresh"

      assert Start.explain(:held, []) =~ "stays on hold"
    end
  end

  describe "a request in a held entry" do
    test "survives the round trip through JSON, by-size values and an author included" do
      for choice <- [:auto, :resume, :compact, :fresh, {:resume_below, 150_000, :compact}] do
        request = Start.request(choice, :person, {:user, Ecto.UUID.generate()})

        wire = request |> Start.to_json() |> Jason.encode!() |> Jason.decode!()
        assert Start.from_json(wire) == request
      end
    end

    test "a job that was made and never taken asks again as the way it began, by whoever chose" do
      user_id = Ecto.UUID.generate()

      assert %{choice: :compact, source: :state} =
               Start.request_of(%Forge.Jobs.Job{start: :compact, start_by: :state})

      assert %{choice: :resume, source: :person, author: %{user_id: ^user_id}} =
               Start.request_of(%Forge.Jobs.Job{
                 start: :resume,
                 start_by: :person,
                 start_user_id: user_id
               })
    end

    test "an override of the engine's is asked again as auto, and a first job as auto too" do
      assert %{choice: :auto, source: :auto} =
               Start.request_of(%Forge.Jobs.Job{start: :fresh, start_by: :engine})

      assert %{choice: :auto, source: :auto} =
               Start.request_of(%Forge.Jobs.Job{start: nil, start_by: :first})
    end

    test "an entry that kept none is none" do
      assert Start.from_json(nil) == nil
      assert Start.from_json(%{}) == nil
    end
  end

  describe "required?/1" do
    alias Forge.Jobs.Job

    test "is true for the first run of a job that carries a session on from an attempt" do
      assert Start.required?(%Job{start: :resume, resume_from_id: "j1"})
      assert Start.required?(%Job{start: :compact, resume_from_id: "j1"})
    end

    test "is false for a fresh start, one with nothing to carry from, and the job's second run" do
      refute Start.required?(%Job{start: :fresh, resume_from_id: nil})
      refute Start.required?(%Job{start: :resume, resume_from_id: nil})
      refute Start.required?(%Job{start: nil, resume_from_id: nil})

      # After its first run the job holds a session of its own, and a resume is an ordinary one.
      own = %Job{
        start: :compact,
        resume_from_id: "j1",
        harness_session_id: "sess-own",
        session_blob: %{"key" => "job/1/session-1.jsonl"}
      }

      refute Start.required?(own)
    end
  end

  describe "failed/1" do
    test "takes a known step and a text reason, and cuts the reason to a line's worth" do
      assert Start.failed(%{"start_failed" => %{"step" => "session", "reason" => "gone"}}) ==
               %{"step" => "session", "reason" => "gone"}

      long = String.duplicate("é", 600)

      assert %{"reason" => cut} =
               Start.failed(%{"start_failed" => %{"step" => "compaction", "reason" => long}})

      assert String.length(cut) == 500
    end

    test "takes nothing else: an unknown step, a reason that is not text, or no report" do
      assert Start.failed(%{"start_failed" => %{"step" => "teleport", "reason" => "x"}}) == nil
      assert Start.failed(%{"start_failed" => %{"step" => "session", "reason" => 3}}) == nil
      assert Start.failed(%{"start_failed" => %{"step" => "session"}}) == nil
      assert Start.failed(%{}) == nil
      assert Start.failed(nil) == nil
    end
  end

  test "the auto threshold is 150k tokens" do
    assert Start.auto_threshold() == 150_000
  end
end
