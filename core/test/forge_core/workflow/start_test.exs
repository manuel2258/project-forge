defmodule ForgeCore.Workflow.StartTest do
  @moduledoc """
  `on_return` on an agent state and under `defaults`, and `start` on a transition
  (`docs/design/workflow-grammar-v1.md` § How a return starts): what the parser reads, where the
  validator refuses it by name, the order `ForgeCore.Workflow.start_for/3` resolves it in, and how a
  type's libraries supply it.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.{Parser, Start, Transition}

  @base """
  version: 1
  initial: refining
  commands:
    build: { run: .forge/commands/build.sh, timeout: 10m }
  states:
    refining:
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md]
      outcomes: [done, again]
      budget: { turns: 5, tokens: 200k }
    chatting:
      chat: true
      prompt: agents/chat.md
      inputs: [ticket]
      produces: [notes.md]
    building:
      invoke: [build]
      exit: { "0": done, "*": failed }
    refresh:
      on_enter: update
    review_ready: {}
  transitions:
    - { from: refining, to: chatting }
    - { from: refining, to: refining, when: again }
    - { from: chatting, to: building }
    - { from: building, to: refresh }
    - { from: building, to: review_ready, when: failed }
    - { from: refresh, to: review_ready }
  limits: { ticket_tokens: 1M }
  """

  defp base_map do
    {:ok, map} = YamlElixir.read_from_string(@base)
    map
  end

  defp errors(map) do
    case Parser.from_map(map) do
      {:ok, _workflow} -> []
      {:error, errors} -> Enum.map(errors, &{&1.path, &1.message})
    end
  end

  defp refused(map, path),
    do: map |> errors() |> Enum.filter(fn {at, _} -> at == path end) |> Enum.map(&elem(&1, 1))

  defp parsed!(map) do
    assert {:ok, workflow} = Parser.from_map(map)
    workflow
  end

  defp on_return(map, value), do: put_in(map, ["states", "refining", "on_return"], value)

  describe "the values" do
    test "each word is read on a state, under defaults and on a transition" do
      for {word, atom} <- [auto: :auto, resume: :resume, fresh: :fresh, compact: :compact] do
        word = Atom.to_string(word)

        workflow = base_map() |> on_return(word) |> parsed!()
        assert Workflow.state(workflow, "refining").on_return == atom

        workflow = base_map() |> put_in(["defaults"], %{"on_return" => word}) |> parsed!()
        assert workflow.defaults.on_return == atom

        workflow =
          base_map() |> put_in(["transitions", Access.at(1), "start"], word) |> parsed!()

        assert Enum.at(workflow.transitions, 1).start == atom
      end
    end

    test "a state that names none declares nil" do
      workflow = parsed!(base_map())
      assert Workflow.state(workflow, "refining").on_return == nil
      assert Enum.at(workflow.transitions, 1).start == nil
    end

    test "the by-size form reads its tokens in the usual notation" do
      by_size = %{"resume_below" => "200k", "otherwise" => "compact"}
      workflow = base_map() |> on_return(by_size) |> parsed!()
      assert Workflow.state(workflow, "refining").on_return == {:resume_below, 200_000, :compact}

      by_size = %{"resume_below" => 90_000, "otherwise" => "fresh"}
      workflow = base_map() |> on_return(by_size) |> parsed!()
      assert Workflow.state(workflow, "refining").on_return == {:resume_below, 90_000, :fresh}
    end

    test "any other value is refused, naming the place and what is allowed" do
      for bad <- ["often", 3, ["fresh"], true] do
        assert [message] = refused(on_return(base_map(), bad), "states.refining.on_return")
        assert message =~ "auto, resume, fresh or compact"
      end

      map = put_in(base_map(), ["defaults"], %{"on_return" => "never"})
      assert [_] = refused(map, "defaults.on_return")

      map = put_in(base_map(), ["transitions", Access.at(1), "start"], "never")
      assert [_] = refused(map, "transitions[1].start")
    end

    test "a by-size start needs a positive count, fresh or compact, and no other key" do
      path = "states.refining.on_return"

      for {value, at, words} <- [
            {%{"otherwise" => "fresh"}, "#{path}.resume_below", "positive number of tokens"},
            {%{"resume_below" => 0, "otherwise" => "fresh"}, "#{path}.resume_below",
             "positive number of tokens"},
            {%{"resume_below" => "lots", "otherwise" => "fresh"}, "#{path}.resume_below",
             "positive number of tokens"},
            {%{"resume_below" => -5, "otherwise" => "fresh"}, "#{path}.resume_below",
             "positive number of tokens"},
            {%{"resume_below" => "200k"}, "#{path}.otherwise", "fresh or compact"},
            {%{"resume_below" => "200k", "otherwise" => "resume"}, "#{path}.otherwise",
             "fresh or compact"},
            {%{"resume_below" => "200k", "otherwise" => "auto"}, "#{path}.otherwise",
             "fresh or compact"},
            {%{"resume_below" => "200k", "otherwise" => "fresh", "extra" => 1}, "#{path}.extra",
             "unknown key"}
          ] do
        assert [message] = refused(on_return(base_map(), value), at)
        assert message =~ words, inspect(value)
      end
    end
  end

  describe "where it may be written" do
    test "on_return is refused on a command, a human, an update and a chat state, by name" do
      for state <- ["building", "review_ready", "refresh", "chatting"] do
        map = put_in(base_map(), ["states", state, "on_return"], "fresh")
        assert [message] = refused(map, "states.#{state}.on_return"), state
        assert message =~ "not allowed"
      end
    end

    test "start is refused on a transition into anything but an agent state" do
      for {index, target} <- [
            {0, "chatting"},
            {2, "building"},
            {3, "refresh"},
            {4, "review_ready"}
          ] do
        map = put_in(base_map(), ["transitions", Access.at(index), "start"], "fresh")
        assert [message] = refused(map, "transitions[#{index}].start"), target
        assert message =~ "does not run an agent"
      end
    end

    test "start is allowed on a transition into an agent state, a self loop included" do
      map = put_in(base_map(), ["transitions", Access.at(1), "start"], "fresh")
      assert errors(map) == []
    end
  end

  describe "start_for/3" do
    defp resolved(map, transition_index \\ nil) do
      workflow = parsed!(map)
      transition = transition_index && Enum.at(workflow.transitions, transition_index)
      Workflow.start_for(workflow, "refining", transition)
    end

    test "a workflow that names none resolves to auto, from nobody" do
      assert resolved(base_map()) == {:auto, :auto}
      assert resolved(base_map(), 1) == {:auto, :auto}
    end

    test "the transition wins over the state, the state over defaults, defaults over auto" do
      map =
        base_map()
        |> put_in(["defaults"], %{"on_return" => "compact"})
        |> on_return("resume")
        |> put_in(["transitions", Access.at(1), "start"], "fresh")

      assert resolved(map, 1) == {:fresh, :transition}
      # A jump, or another edge, has no `start` of its own.
      assert resolved(map) == {:resume, :state}
      assert resolved(map, 0) == {:resume, :state}

      map = put_in(map, ["states", "refining", "on_return"], nil)
      assert resolved(map) == {:compact, :defaults}
      assert resolved(Map.delete(map, "defaults")) == {:auto, :auto}
    end

    test "a transition that asks for auto beats its state's choice" do
      map =
        base_map()
        |> on_return("fresh")
        |> put_in(["transitions", Access.at(1), "start"], "auto")

      assert resolved(map, 1) == {:auto, :transition}
    end

    test "an unknown state resolves to auto" do
      assert Workflow.start_for(parsed!(base_map()), "nowhere", nil) == {:auto, :auto}
    end

    test "a transition struct built by hand is read like a parsed one" do
      workflow = parsed!(base_map())

      assert Workflow.start_for(workflow, "refining", %Transition{
               from: "a",
               to: "b",
               start: :fresh
             }) ==
               {:fresh, :transition}
    end
  end

  describe "Start.describe/1" do
    test "says each value as the Workflow view does" do
      assert Start.describe(:fresh) == "fresh on return"
      assert Start.describe(:compact) == "compacts on return"
      assert Start.describe(:resume) == "resumes on return"

      assert Start.describe({:resume_below, 200_000, :compact}) ==
               "by size: below 200k resumes, else compacts"

      assert Start.describe({:resume_below, 90_000, :fresh}) ==
               "by size: below 90k resumes, else starts fresh"
    end

    test "the four words a person may pick" do
      assert Start.words() == ~w(auto resume compact fresh)
    end
  end

  describe "libraries" do
    @common """
    defaults:
      on_return: fresh
    states:
      refining:
        prompt: agents/refine.md
        produces: [refinement.md]
        budget: { turns: 5, tokens: 200k }
        on_return: { resume_below: 200k, otherwise: compact }
    """

    @type_yaml """
    version: 1
    import: [common.yml]
    initial: refining
    states:
      refining:
        extends: refining
        inputs: [ticket]
      done_state: {}
    transitions:
      - { from: refining, to: done_state }
    limits: { ticket_tokens: 1M }
    """

    test "defaults and a state template supply on_return" do
      reader = fn path -> Map.fetch(%{"common.yml" => @common}, path) end
      assert {:ok, workflow, _flat} = Parser.load(@type_yaml, read_library: reader)
      assert workflow.defaults.on_return == :fresh

      assert Workflow.state(workflow, "refining").on_return ==
               {:resume_below, 200_000, :compact}
    end

    test "the workflow's own defaults.on_return wins over a library's" do
      reader = fn path -> Map.fetch(%{"common.yml" => @common}, path) end

      yaml =
        String.replace(
          @type_yaml,
          "initial: refining",
          "defaults: { on_return: resume }\ninitial: refining"
        )

      assert {:ok, workflow, _flat} = Parser.load(yaml, read_library: reader)
      assert workflow.defaults.on_return == :resume
    end
  end

  describe "word/1" do
    test "names each of the four, from a table and not from an atom that may not exist yet" do
      assert Start.word("auto") == {:ok, :auto}
      assert Start.word("resume") == {:ok, :resume}
      assert Start.word("compact") == {:ok, :compact}
      assert Start.word("fresh") == {:ok, :fresh}
    end

    test "refuses everything else, an atom included" do
      for other <- ["", "Fresh", "cold", :fresh, nil, 3, %{}],
          do: assert(Start.word(other) == :error)
    end
  end
end
