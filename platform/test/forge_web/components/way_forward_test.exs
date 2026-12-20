defmodule ForgeWeb.WayForwardTest do
  @moduledoc """
  Which way is forward, and what each way is called and does (`docs/design/ui.md` § The way
  forward, ticket 107): the one model `build/2`, which the ticket, the conversation, the job page
  and the queue all draw their bar and sheet from, and `action/3`, which turns a press into the
  event a page already handled. Pure: no page, no database.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.WayForward

  @ticket %{
    id: "t1",
    number: 7,
    state: "implementing",
    status: :stuck,
    pending_transition: nil,
    takeover_id: nil,
    held_at: nil
  }

  defp approval(attrs \\ %{}) do
    Map.merge(
      %{
        kind: :approval,
        shown: [{"refinement.md", 1}],
        ticket: %{number: 7},
        project: %{default_branch: "main"},
        from: "review",
        to: "merged",
        merges: false,
        commit_message: nil,
        legacy: false
      },
      attrs
    )
  end

  defp step(outcomes, questions \\ []) do
    %{
      kind: :step,
      questions: questions,
      step: %{
        state: "refining",
        outcomes: outcomes,
        in_flight: false,
        ready: true,
        chat: %{id: "c1"},
        documents: []
      }
    }
  end

  defp outcome(name, to), do: %{outcome: name, to: to, approve: [], blocked: nil}

  defp build(decision, attrs \\ %{}, place \\ :ticket) do
    WayForward.build(
      Map.merge(%{ticket: @ticket, workflow: %{}, decision: decision, project: nil}, attrs),
      place
    )
  end

  describe "an approval" do
    test "is the forward way, named for where it goes, with Send back after it" do
      way = build(approval())

      assert way.forward.label == "Approve, go to merged"
      assert Enum.map(way.ways, & &1.value) == ["approve", "reject"]
      assert way.waits
      assert way.forward.direct
    end

    test "that merges says so, and cannot be approved before its message is written" do
      way = build(approval(%{merges: true}))

      assert way.forward.label == "Approve and merge"
      assert way.forward.disabled =~ "message"

      written = approval(%{merges: true, commit_message: %{content: "Persist the scores\n"}})
      assert build(written).forward.disabled == nil
      assert build(written).forward.detail =~ "Persist the scores"
    end

    test "Send back needs a note and is not one press" do
      reject = Enum.find(build(approval()).ways, &(&1.value == "reject"))

      assert reject.note == :required
      refute reject.direct
    end
  end

  describe "a chat step" do
    test "with one way out has Accept forward, naming where it goes" do
      way = build(step([outcome("done", "planning")]))

      assert way.forward.label == "Accept, go to planning"
      assert way.forward.value == "accept:done"
    end

    # The outcome decides where the ticket goes: a default would be a decision taken for the person.
    test "with several ways out has none forward, and none preselected" do
      way =
        build(step([outcome("done", "planning"), outcome("needs_more", "review_ready")]))

      assert way.forward == nil
      assert length(way.ways) == 2
      assert way.waits
    end

    test "with questions open takes Accept only through the sheet, which carries the warning" do
      question = %{text: "Which backend?"}
      way = build(step([outcome("done", "planning")], [question]))

      refute way.forward.direct
      assert way.warning.title =~ "1 open question"
      assert way.warning.questions == ["Which backend?"]
    end
  end

  describe "a stuck ticket" do
    @offer %{tokens: 1, turns: 1}

    test "that ran out of budget has Extend forward, above Run again" do
      way = build(nil, %{retry: true, extend: @offer})

      assert way.forward.label == "Extend implementing"
      assert Enum.map(way.ways, & &1.value) == ["extend", "again"]
      refute way.forward.direct
    end

    test "that cannot be extended has no way forward and is told to pick one" do
      way = build(nil, %{retry: true, extend: nil})

      assert way.forward == nil
      assert way.waits
      assert Enum.map(way.ways, & &1.value) == ["again"]
    end

    test "is offered nothing while an approval, a question or the merge line holds it" do
      held = %{retry: true, extend: @offer}

      assert build(nil, Map.put(held, :ticket, %{@ticket | pending_transition: %{}})).ways == []
      assert build(nil, Map.put(held, :questions, {[:q], []})).ways == []
      assert build(nil, Map.put(held, :queue, 2)).ways == []
    end
  end

  describe "a ticket resting in a human state" do
    @resting %{@ticket | status: :active}
    # A workflow that declares none of the states: each way is "rests there for a person".
    @bare %ForgeCore.Workflow{initial: "a", states: %{}, transitions: [], limits: %{}}

    # D1 rule 5: only one transition offered is *the* way on. Several (a refinement's approve or
    # revise) leave the choice to the person, so nothing is drawn forward, preselected or amber.
    test "with one transition offered has Move forward, in one press" do
      way =
        build(nil, %{
          ticket: @resting,
          workflow: @bare,
          human_state: true,
          transitions: ["review"]
        })

      assert way.forward.value == "to:review"
      assert way.forward.direct
      assert way.waits
    end

    test "with several offered has none forward, and says it waits for a pick" do
      way =
        build(nil, %{
          ticket: @resting,
          workflow: @bare,
          human_state: true,
          transitions: ["review", "planning"]
        })

      assert way.forward == nil
      assert Enum.map(way.ways, & &1.value) == ["to:review", "to:planning"]
      assert way.waits
    end

    # Extend is the way of a ticket that is **stuck** (`Extensions.offer/1` says so too, but the
    # model does not lean on it): an active ticket offered an extension has none forward.
    test "is not extended forward when it is not stuck" do
      way = build(nil, %{ticket: @resting, retry: true, extend: @offer})

      assert way.forward == nil
    end

    test "has no Extend where there is no Run again beside it" do
      way = build(nil, %{retry: false, extend: @offer})

      assert Enum.map(way.ways, & &1.value) == []
      assert way.forward == nil
    end
  end

  describe "a taken-over ticket" do
    test "has Hand back forward, continuing where it rests" do
      here = %{kind: :here, name: "implementing", missing: []}
      edge = %{kind: :edge, name: "reviewing", missing: []}

      way = build(nil, %{takeover: %{}, hand_steps: [edge, here]})

      assert way.forward.label == "Hand back, continue implementing"
      assert way.forward.direct

      assert Enum.map(way.ways, & &1.label) == [
               "Hand back, continue implementing",
               "Hand back, move to reviewing"
             ]
    end

    test "names the document a step is missing and disables it" do
      way =
        build(nil, %{
          takeover: %{},
          hand_steps: [%{kind: :jump, name: "merging", missing: ["plan.md"]}]
        })

      assert [%{label: "Hand back, jump to merging", disabled: "needs plan.md"}] = way.ways
    end
  end

  describe "a ticket with no readable workflow" do
    test "has no ways, and an approval is not offered" do
      assert build(approval(), %{workflow: nil}).ways == []
    end

    # A chat step's Accept needs no workflow: the conversation's page reads none.
    test "still has a step's Accept" do
      assert [%{kind: :accept}] =
               build(step([outcome("done", "planning")]), %{workflow: nil}).ways
    end
  end

  describe "key/1" do
    test "changes with what waits, so the sheet folds and forgets its note" do
      one = %{decision: approval()}
      newer = %{decision: approval(%{shown: [{"refinement.md", 2}]})}

      assert WayForward.key(one) == WayForward.key(%{decision: approval()})
      refute WayForward.key(one) == WayForward.key(newer)
    end

    test "is the conversation's for a step, and the ticket's state and status at rest" do
      assert WayForward.key(%{decision: step([])}) == {:step, "c1"}

      resting = %{ticket: %{id: "t1", state: "a", status: :stuck, takeover_id: nil, held_at: nil}}
      moved = put_in(resting, [:ticket, :state], "b")

      refute WayForward.key(resting) == WayForward.key(moved)
    end
  end

  describe "action/3" do
    @ticket_ref %{id: "t1"}

    test "turns approving and rejecting into the one decision, with what the page drew" do
      assert {:decision, "decision:decide", %{"decision" => "approved", "shown" => "x"}} =
               WayForward.action("approve", %{"shown" => "x"}, @ticket_ref)

      assert {:decision, "decision:decide", %{"decision" => "rejected", "note" => "no"}} =
               WayForward.action("reject", %{"note" => "no"}, @ticket_ref)
    end

    test "turns Accept into the step's accept with its outcome" do
      assert {:decision, "decision:accept", %{"outcome" => "done"}} =
               WayForward.action("accept:done", %{}, @ticket_ref)
    end

    test "says whether a move was drawn as an arrow or as a jump" do
      assert {:action, "transition", %{"to" => "planning", "jump" => "false", "ticket" => "t1"}} =
               WayForward.action("to:planning", %{"note" => "n"}, @ticket_ref)

      assert {:action, "transition", %{"to" => "planning", "jump" => "true"}} =
               WayForward.action("jump:planning", %{}, @ticket_ref)
    end

    # The press names its ticket by the page's own, never by what the form carried.
    test "takes the ticket from the page and only the fields a way knows" do
      assert {:action, "extend", params} =
               WayForward.action(
                 "extend",
                 %{"tokens" => "1M", "ticket" => "other", "evil" => "x"},
                 @ticket_ref
               )

      assert params == %{"ticket" => "t1", "tokens" => "1M"}

      assert {:action, "retry", %{"ticket" => "t1"}} =
               WayForward.action("again", %{"ticket" => "other"}, @ticket_ref)
    end

    # The word the switch was left on is no choice (`start_opened` is what it was drawn on), so the
    # workflow's own rule decides; any other word is the person's.
    test "carries how it starts only when it was chosen" do
      press = fn way, start, opened ->
        WayForward.action(way, %{"start" => start, "start_opened" => opened}, @ticket_ref)
      end

      assert {:action, "retry", %{"start" => "resume"}} = press.("again", "resume", "fresh")
      assert {:action, "retry", params} = press.("again", "fresh", "fresh")
      refute Map.has_key?(params, "start")

      assert {:action, "transition", %{"start" => "compact"}} = press.("to:x", "compact", "auto")
      assert {:action, "transition", %{"start" => nil}} = press.("jump:x", "auto", "auto")
      assert {:action, "hand-back", %{"start" => "fresh"}} = press.("hand:x", "fresh", "auto")
      assert {:action, "extend", %{"start" => "compact"}} = press.("extend", "compact", "resume")
    end

    test "is nothing for a way that is nothing" do
      assert WayForward.action("nonsense", %{}, @ticket_ref) == nil
      assert WayForward.action(nil, %{}, @ticket_ref) == nil
    end
  end

  describe "a jump into a state that merges" do
    @merging [%{to: "merging", merges: true, missing: []}]

    test "is drawn as the approval it records, with the size of the change" do
      inputs = %{
        retry: true,
        extend: nil,
        jumps: @merging,
        changeset: %{version: 3},
        diff: %{added: 12, removed: 4, files: [:a, :b, :c]}
      }

      assert [%{detail: detail}] = build(nil, inputs).others

      assert detail ==
               "merges, approving the changeset v3 in your name · +12 −4 in 3 files · no transition leads here"
    end

    test "says one file in the singular, and nothing of a size the page has not read" do
      one = %{
        retry: true,
        extend: nil,
        jumps: @merging,
        diff: %{added: 1, removed: 0, files: [:a]}
      }

      assert [%{detail: detail}] = build(nil, one).others
      assert detail =~ "· +1 −0 in 1 file ·"

      assert [%{detail: unread}] = build(nil, %{retry: true, extend: nil, jumps: @merging}).others
      assert unread == "merges, approving the changeset in your name · no transition leads here"
    end
  end

  describe "in the queue" do
    test "offers a stuck ticket no jumps, and no Other states" do
      jumps = [%{to: "merging", merges: true, missing: []}]

      assert build(nil, %{retry: true, extend: nil, jumps: jumps}, :queue).others == []
      assert [%{kind: :jump}] = build(nil, %{retry: true, extend: nil, jumps: jumps}).others
    end
  end
end
