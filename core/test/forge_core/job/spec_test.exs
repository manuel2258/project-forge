defmodule ForgeCore.Job.SpecTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Job.Spec

  import ForgeCore.Fixtures

  test "round-trips through JSON" do
    json = Spec.to_json(spec())
    assert {:ok, decoded} = Spec.from_json(json)
    assert decoded == spec()
  end

  test "builds from a map with string keys, as stored on the job row" do
    map = spec() |> Spec.to_json() |> Jason.decode!()
    assert Spec.from_map(map) == spec()
  end

  test "a changeset input keeps its base and no content through the wire, and others have no base" do
    changeset = %Spec.Input{name: "changeset", version: "head", base: "base", content: nil}
    spec = %{spec() | inputs: spec().inputs ++ [changeset]}

    assert {:ok, decoded} = spec |> Spec.to_json() |> Spec.from_json()
    assert Enum.find(decoded.inputs, &(&1.name == "changeset")) == changeset
    assert Enum.all?(decoded.inputs -- [changeset], &(&1.base == nil))

    # Stored as a map with string keys, read back the same.
    stored = spec |> Spec.to_json() |> Jason.decode!() |> Spec.from_map()
    assert Enum.find(stored.inputs, &(&1.name == "changeset")).base == "base"
  end

  test "the files attached round-trip with both lists, and a spec without them has none" do
    attached = %{
      "files" => [%{"file" => "shot.png", "version" => 1, "size" => 10}],
      "not_received" => [%{"original" => "big.mov"}]
    }

    assert {:ok, %Spec{attachments: ^attached}} =
             %{spec() | attachments: attached} |> Spec.to_json() |> Spec.from_json()

    assert Spec.from_map(%{"job_id" => "j", "branch" => "b", "attachments" => %{}}).attachments ==
             %{"files" => [], "not_received" => []}

    assert spec().attachments == nil
  end

  test "the work done outside forge round-trips, and a spec without it has none" do
    outside = [%{"by" => "ada", "note" => "fixed the build", "commits" => ["abc123"]}]

    assert {:ok, %Spec{outside: ^outside}} =
             %{spec() | outside: outside} |> Spec.to_json() |> Spec.from_json()

    assert Spec.from_map(%{"job_id" => "j", "branch" => "b"}).outside == []
    assert spec().outside == []
  end

  test "how a carried start began round-trips, and a spec without one has none" do
    start = %{
      "way" => "compact",
      "previous_attempt" => 2,
      "previous_ended" => "converged",
      "size" => 412_000,
      "instructions_changed" => true
    }

    assert {:ok, %Spec{start: ^start}} =
             %{spec() | start: start} |> Spec.to_json() |> Spec.from_json()

    # A boolean `false` is kept, not read as absent.
    unchanged = %{start | "instructions_changed" => false}

    assert {:ok, %Spec{start: ^unchanged}} =
             %{spec() | start: unchanged} |> Spec.to_json() |> Spec.from_json()

    assert Spec.from_map(%{"job_id" => "j", "branch" => "b"}).start == nil
    assert spec().start == nil
  end

  test "knows its groups of files, an agent's and a command's" do
    spec = %{spec() | produces: ["plan.md", "shots/*", "changeset", "pkg/*"]}
    assert Spec.group_outputs(spec) == ["shots", "pkg"]
    assert Spec.document_outputs(spec) == ["plan.md"]
    assert Spec.outcome_document(%{spec | produces: ["shots/*", "plan.md"]}) == "plan.md"

    command = %Spec{job_id: "c", branch: "b", kind: :command, command: %{"outputs" => ["pkg/*"]}}
    assert Spec.group_outputs(command) == ["pkg"]
    assert Spec.group_outputs(%{command | command: nil}) == []
  end

  # The predicate the worker commits on and the platform records a changeset on. A state that
  # produces documents and no `changeset` has a scratch tree (`docs/design/git-hosting.md`
  # § Non-fast-forward on a ticket branch), and a conversation, which declares nothing at all,
  # is on the same side of it — its commits come from somewhere else.
  test "knows whether it promises the diff of its branch" do
    assert Spec.changeset?(spec())
    refute Spec.changeset?(%{spec() | produces: ["report.md"]})
    refute Spec.changeset?(%{spec() | produces: []})
    assert Spec.changeset?(%{spec() | produces: ["changeset"]})
  end

  test "knows its outcome document and document outputs" do
    assert Spec.outcome_document(spec()) == "plan.md"
    assert Spec.document_outputs(spec()) == ["plan.md"]
    assert Spec.outcome_document(%{spec() | produces: ["changeset"]}) == nil
  end

  # The one place the `!` is taken off. The worker finds the file at `out/deck.md`, keys it under
  # that name, and reports it missing or invalid under it; the platform looks the same name up to
  # decide the kind. A spec that handed any of them `"deck.md!"` would collect nothing, report
  # the presentation missing, and end the job `error` with the file sitting right there.
  test "a presentation is a document output under the name on disk" do
    spec = %{spec() | produces: ["deck.md!", "changeset"]}

    assert Spec.document_outputs(spec) == ["deck.md"]
    assert Spec.outcome_document(spec) == "deck.md"
    assert Spec.presentation_outputs(spec) == ["deck.md"]
    assert Spec.group_outputs(spec) == []
  end

  test "knows which of its documents it may finish without writing" do
    assert Spec.optional_outputs(spec()) == []

    spec = %{spec() | produces: ["plan.md", "deck.md!"], optional: ["deck.md"]}
    assert Spec.optional_outputs(spec) == ["deck.md"]
    assert Spec.document_outputs(spec) == ["plan.md", "deck.md"]
  end

  test "an ordinary document is not a presentation" do
    spec = %{spec() | produces: ["plan.md", "shots/*", "deck.md!", "changeset"]}

    assert Spec.presentation_outputs(spec) == ["deck.md"]
    assert Spec.document_outputs(spec) == ["plan.md", "deck.md"]
    assert Spec.outcome_document(spec) == "plan.md"
    assert Spec.presentation_outputs(spec()) == []

    command = %Spec{job_id: "c", branch: "b", kind: :command, command: %{"outputs" => ["pkg/*"]}}
    assert Spec.presentation_outputs(command) == []
  end

  # A conversation's spec is the one the round-trip tests above never build: no ticket, no state,
  # no budget, and a `kind` that has to survive the wire. The fixture has all three, so every
  # nil-handling clause in `from_map/1` was unexercised.
  defp chat_spec do
    %Spec{
      job_id: "chat-1",
      kind: :chat,
      prompt: "Tell me about this repository.",
      branch: "chat/2026-09-15-abc",
      commit: String.duplicate("b", 40),
      preamble_hash: "sha256:y"
    }
  end

  describe "a conversation's spec on the wire" do
    test "round-trips, keeping its kind" do
      json = Spec.to_json(chat_spec())

      assert {:ok, decoded} = Spec.from_json(json)
      assert decoded == chat_spec()

      # Named separately because losing it is silent and total: `Prompt.compose/2` dispatches on
      # `kind`, so a chat restored as a workflow is handed the job preamble and the job manifest.
      assert decoded.kind == :chat
    end

    # The comment above `ticket_from_map/1` names this exact trap: "`%{number: nil, title: nil}`
    # is truthy, and every `if spec.ticket` downstream would take the wrong branch". A map of
    # nils is not the same as no ticket, and `==` on the struct would not tell them apart if the
    # fixture had a ticket — which is why this asserts the fields themselves.
    test "an absent ticket comes back absent, not as a map of nils" do
      {:ok, decoded} = chat_spec() |> Spec.to_json() |> Spec.from_json()

      assert decoded.ticket == nil
      refute is_map(decoded.ticket)
    end

    test "an absent budget comes back absent, not as a map of nils" do
      {:ok, decoded} = chat_spec() |> Spec.to_json() |> Spec.from_json()

      assert decoded.budget == nil
      refute is_map(decoded.budget)
    end

    # A job pending when the platform moved to weighted tokens carries a budget in dollars. It runs
    # on the conversion rather than failing to start (`docs/design/capacity.md`).
    test "a stored budget in dollars is converted at the rate" do
      stored =
        spec()
        |> Spec.to_json()
        |> Jason.decode!()
        |> Map.put("budget", %{
          "turns" => 20,
          "cost" => 4.0,
          "declared" => 30,
          "lowered_by" => "day",
          "ticket_left" => 96.0,
          "ticket_limit" => 140
        })

      assert Spec.from_map(stored).budget == %{
               turns: 20,
               tokens: 800_000,
               declared: 6_000_000,
               lowered_by: "day",
               ticket_left: 19_200_000,
               ticket_limit: 28_000_000
             }
    end

    test "a budget already in tokens is not converted again" do
      stored =
        spec()
        |> Spec.to_json()
        |> Jason.decode!()
        |> Map.put("budget", %{"turns" => 20, "tokens" => 800_000})

      assert Spec.from_map(stored).budget == %{turns: 20, tokens: 800_000}
    end

    test "builds from a map with string keys, as stored on the job row" do
      map = chat_spec() |> Spec.to_json() |> Jason.decode!()

      assert Spec.from_map(map) == chat_spec()
    end

    # What a reopened conversation had already said crosses the wire in the spec, and the worker
    # writes it for the new process to read. Dropped on the way back in, the new process is told
    # nothing and answers the next message as though the conversation had just begun.
    test "what a reopened conversation already said survives the round trip" do
      spec = %{chat_spec() | replay: "# The conversation so far\n\nhello\n", prompt: nil}

      assert {:ok, decoded} = spec |> Spec.to_json() |> Spec.from_json()
      assert decoded.replay == "# The conversation so far\n\nhello\n"
      assert decoded.prompt == nil
    end

    test "a row written before kind existed is a workflow job" do
      assert Spec.from_map(%{"job_id" => "job-1", "branch" => "ticket/7"}).kind == :workflow
    end

    test "a kind nobody knows is refused, not guessed" do
      for bad <- ["bogus", :bogus, 3] do
        assert_raise ArgumentError, ~r/unknown job kind/, fn ->
          Spec.from_map(%{"job_id" => "job-1", "branch" => "ticket/7", "kind" => bad})
        end
      end
    end

    # Every list field defaults to a list rather than to nil. A `nil` here is not merely untidy:
    # `permitted_children` is read by the slice builder and `answered_keys` by `Outcome`, and
    # both iterate it. The `|| []` that guarantees this survived a mutation sweep, which means
    # nothing had ever built a spec from a map that omitted them.
    test "a row that omits the list fields gives back lists, not nils" do
      spec = Spec.from_map(%{"job_id" => "job-1", "branch" => "ticket/7"})

      assert spec.inputs == []
      assert spec.produces == []
      assert spec.permitted_children == []
      assert spec.answered_keys == []
      assert spec.absent_inputs == []
      assert spec.may_invoke == %{}
      assert spec.command_results == []

      # And the one that is not a list: a ticket's first job came from nowhere.
      assert spec.entered == nil

      # The one that is not empty: a job with nothing declared may still end with `done`.
      assert spec.outcomes == ["done"]
    end
  end

  describe "a command's spec" do
    defp command_spec do
      %Spec{
        job_id: "cmd-1",
        kind: :command,
        ticket: %{number: 7, title: "Persist the high score table", ticket_type: nil},
        state: "checking",
        attempt: 3,
        branch: "ticket/7",
        commit: String.duplicate("a", 40),
        env: "build",
        command: %{
          "name" => "test",
          "args" => ["--all"],
          "run" => ".forge/commands/test.sh",
          "script" => "#!/bin/sh\nexec mix test \"$@\"\n",
          "at" => String.duplicate("b", 40),
          "timeout_ms" => 1_800_000,
          "produces" => "test.log",
          "batch" => "batch-1",
          "concurrent" => 4
        }
      }
    end

    test "round-trips, keeping its kind and its command" do
      assert {:ok, command_spec()} == command_spec() |> Spec.to_json() |> Spec.from_json()
    end

    test "needs a script and a commit to run it at" do
      assert Spec.validate(command_spec()) == :ok

      spec = %{command_spec() | command: Map.drop(command_spec().command, ["script", "at"])}
      assert Spec.validate(spec) == {:error, [:script, :at]}
      assert Spec.validate(%{command_spec() | command: nil}) == {:error, [:script, :at]}
      assert Spec.validate(%{command_spec() | branch: nil}) == {:error, [:branch]}
    end

    # An `.exe` is not text, and JSON cannot carry its bytes: the platform sends them as base64 in
    # `script_base64`, in place of `script` (`docs/design/worker-channel.md` § Protocol 20).
    test "a script of bytes that are not text comes as base64 and stands in for `script`" do
      exe = %{
        Map.delete(command_spec().command, "script")
        | "run" => ".forge/commands/parity.exe"
      }

      spec = %{
        command_spec()
        | command: Map.put(exe, "script_base64", Base.encode64(<<0, 255, 77, 90>>))
      }

      assert Spec.validate(spec) == :ok
      assert {:ok, ^spec} = spec |> Spec.to_json() |> Spec.from_json()
    end

    test "a `script_base64` that is not base64 is refused by name, and neither script is missing" do
      command = Map.delete(command_spec().command, "script")

      for bad <- ["not base64!", 7, ["a"]] do
        spec = %{command_spec() | command: Map.put(command, "script_base64", bad)}
        assert Spec.validate(spec) == {:error, [:script_base64]}, inspect(bad)
      end

      # Bad base64 next to a text script is still a refusal: the worker would read the wrong one.
      both = Map.put(command_spec().command, "script_base64", "%%%")
      assert Spec.validate(%{command_spec() | command: both}) == {:error, [:script_base64]}
    end

    # A spec built in memory has atom keys and one read back from the row has strings; the
    # manifest reads strings, and the two must render the same.
    test "an arrival reads the same whichever way its keys came" do
      entered = %{from: "reviewing", outcome: "changes_requested", by: "job", comment: nil}
      decoded = Spec.from_map(%{"job_id" => "c", "branch" => "b", "entered" => entered})

      assert decoded.entered == %{
               "from" => "reviewing",
               "outcome" => "changes_requested",
               "by" => "job",
               "comment" => nil
             }
    end

    # Only a jump says so: dropping the key would render a jump as a person's transition, and the
    # worker is what renders it (`docs/design/worker-channel.md` § Protocol 12).
    test "an arrival by a jump keeps saying so, and one by a transition does not" do
      jumped =
        Spec.from_map(%{
          "job_id" => "c",
          "branch" => "b",
          "entered" => %{"from" => "a", "by" => "person", "jump" => true}
        })

      assert jumped.entered["jump"] == true

      refute Map.has_key?(
               Spec.from_map(%{"job_id" => "c", "entered" => %{"from" => "a"}}).entered,
               "jump"
             )
    end

    test "a ticket chat's jumps survive the wire, and an older spec has none" do
      jumps = [%{"to" => "merged", "merges" => true, "missing" => ["changeset"]}]

      moved =
        Spec.from_map(%{"job_id" => "c", "moving" => %{"transitions" => [], "jumps" => jumps}})

      assert moved.moving["jumps"] == jumps

      assert Spec.from_map(%{"job_id" => "c", "moving" => %{"transitions" => []}}).moving["jumps"] ==
               []
    end
  end

  test "a workflow job's grant and a resume's results survive the wire" do
    spec = %{
      spec()
      | may_invoke: %{"build" => %{"max" => 40, "concurrent" => nil, "remaining" => 38}},
        command_results: [
          %{"command" => "build", "args" => [], "exit_status" => 0, "log" => "1-build.log"}
        ]
    }

    assert {:ok, ^spec} = spec |> Spec.to_json() |> Spec.from_json()
  end

  # An arrival from a command state names its batch, and the run is handed what that batch said
  # (`docs/design/job-prompt.md` § How the job arrived). Both have to reach the worker.
  test "an arrival's batch and what its commands said survive the wire" do
    entered = %{
      "from" => "packaging",
      "outcome" => "build_failed",
      "by" => "engine",
      "comment" => nil,
      "batch" => "b-1"
    }

    spec = %{
      spec()
      | entered: entered,
        entered_commands: [
          %{"command" => "build", "exit_status" => 1, "log" => "entered-1-build.log"}
        ]
    }

    assert {:ok, ^spec} = spec |> Spec.to_json() |> Spec.from_json()
  end

  # `validate/1` exists because the struct no longer can: a conversation has no state, outcomes
  # or budget, so `@enforce_keys` cannot demand them. Its own docstring states the cost of
  # letting an incomplete spec through — "a job that fails on the machine after a credential has
  # been minted and a slice made" — and nothing called it.
  describe "validate/1" do
    test "passes a complete workflow spec" do
      assert Spec.validate(spec()) == :ok
    end

    test "names every workflow key that is missing" do
      assert {:error, missing} = Spec.validate(%{spec() | state: nil, budget: nil, commit: nil})

      assert Enum.sort(missing) == [:budget, :commit, :state]
    end

    test "names a single missing key rather than failing vaguely" do
      assert Spec.validate(%{spec() | budget: nil}) == {:error, [:budget]}
    end

    # A chat is held to what a chat actually needs, and to nothing else. Holding it to the
    # workflow keys would refuse every conversation ever built.
    test "a conversation needs only somewhere to run and something to run on" do
      assert Spec.validate(chat_spec()) == :ok
    end

    # Both, not either: a chat with no branch has nowhere to commit, and one with no job_id
    # cannot be spoken to. An `or` here would let each of those through on the strength of the
    # other.
    test "a conversation missing either of them is refused" do
      assert {:error, _keys} = Spec.validate(%{chat_spec() | branch: nil})
      assert {:error, _keys} = Spec.validate(%{chat_spec() | job_id: nil})
    end
  end
end
