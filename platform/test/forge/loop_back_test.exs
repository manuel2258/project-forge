defmodule Forge.LoopBackTest do
  @moduledoc """
  A flow whose later states send work back with their reasons, and a person who writes one of
  them: `docs/design/workflow-grammar-v1.md` § Inputs and § Semantics, and
  `docs/design/job-prompt.md` § How the job arrived.

  The workflow is the operator's own shape — refine, plan, implement, review, then a person
  tries it — and every input that names a reason is one its reader also runs without, the first
  time round. That used to undo the transition into `implementing` and stick the ticket.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Engine, FakeWorker, Jobs, Operator, Tickets}
  alias Forge.Jobs.Job
  alias ForgeCore.Job.Spec

  @workflow """
  version: 1
  initial: refining
  states:
    refining:
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md]
      budget: { turns: 20, tokens: 100k }
    planning:
      prompt: agents/plan.md
      inputs: [ticket, refinement.md, implementation.md]
      produces: [plan.md]
      budget: { turns: 40, tokens: 400k }
    implementing:
      prompt: agents/implement.md
      inputs: [plan.md, review.md, test-report.md]
      produces: [implementation.md, changeset]
      outcomes: [done, plan_invalid]
      budget: { turns: 200, tokens: 2M }
    reviewing:
      prompt: agents/review.md
      inputs: [plan.md, implementation.md, changeset]
      produces: [review.md, commit-message]
      outcomes: [done, changes_requested]
      budget: { turns: 60, tokens: 600k }
    human_testing:
      produces: [test-report.md]
    merged:
      on_enter: merge
  transitions:
    - { from: refining,      to: planning,     approve: [refinement.md] }
    - { from: planning,      to: implementing }
    - { from: implementing,  to: reviewing }
    - { from: implementing,  to: planning,     when: plan_invalid, max: 2 }
    - { from: reviewing,     to: human_testing }
    - { from: reviewing,     to: implementing, when: changes_requested, max: 3 }
    - { from: human_testing, to: merged,       approve: [changeset] }
    - { from: human_testing, to: implementing }
  limits:
    ticket_tokens: 5M
  """

  setup do
    repo =
      seeded_repo(%{
        ".forge/workflow.yml" => @workflow,
        ".forge/agents/review.md" => "Review the change.\n"
      })

    {:ok, project} =
      register_owned!(%{name: "loop-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Save scores", body: "."}, {:user, user.id})

    %{ticket: ticket, user: user, project: project, worker: FakeWorker.connect()}
  end

  defp pending(ticket) do
    assert [%Job{} = job] =
             ticket.id |> Jobs.for_ticket() |> Enum.filter(&(&1.status == :pending))

    job
  end

  defp run(ticket, worker, name, outcome \\ "done") do
    job = pending(ticket)
    written = %{name => "---\noutcome: #{outcome}\n---\n# #{name}\n\nFrom #{job.state}.\n"}

    # `reviewing` is where this workflow satisfies the rule that a workflow with a merging state
    # has a state producing `commit-message`; a job of it that wrote none would be `error`.
    written =
      if job.state == "reviewing",
        do: Map.put(written, "commit-message", FakeWorker.commit_message()),
        else: written

    {:ok, _job} = FakeWorker.run(job, worker, "success", written: written)
    Tickets.get!(ticket.id)
  end

  defp input_names(job), do: job |> Jobs.spec() |> Map.fetch!(:inputs) |> Enum.map(& &1.name)

  # Up to the first `implementing` job: refined, approved by a person, planned by the engine.
  defp to_implementing(%{ticket: ticket, user: user, worker: worker}) do
    ticket = run(ticket, worker, "refinement.md")
    {:ok, ticket} = Engine.decide(ticket, user.id, :approved, "Keep the table local.")
    run(ticket, worker, "plan.md")
  end

  test "the first implementing job starts without the reasons nobody has written yet", context do
    ticket = to_implementing(context)
    assert ticket.state == "implementing"

    spec = ticket |> pending() |> Jobs.spec()
    assert Enum.map(spec.inputs, & &1.name) == ["plan.md"]
    assert spec.absent_inputs == ["review.md", "test-report.md"]

    assert spec.entered == %{
             "from" => "planning",
             "outcome" => "done",
             "by" => "engine",
             "comment" => nil
           }
  end

  test "a person's approval reaches the next job with what they wrote", context do
    ticket = run(context.ticket, context.worker, "refinement.md")
    {:ok, _ticket} = Engine.decide(ticket, context.user.id, :approved, "Keep the table local.")

    assert %{"from" => "refining", "by" => "person", "comment" => "Keep the table local."} =
             ticket |> pending() |> Jobs.spec() |> Map.fetch!(:entered)
  end

  test "a review that sends the work back is an input the second time round", context do
    ticket = to_implementing(context)
    ticket = run(ticket, context.worker, "implementation.md")
    ticket = run(ticket, context.worker, "review.md", "changes_requested")

    assert ticket.state == "implementing"
    job = pending(ticket)
    spec = Jobs.spec(job)

    assert job.attempt == 2
    assert input_names(job) == ["plan.md", "review.md"]

    assert [%{name: "review.md", version: 1}] =
             Enum.filter(spec.inputs, &(&1.name == "review.md"))

    assert spec.absent_inputs == ["test-report.md"]

    assert spec.entered == %{
             "from" => "reviewing",
             "outcome" => "changes_requested",
             "by" => "engine",
             "comment" => nil
           }
  end

  # A second review opens with what changed since the first; it had the whole diff and nothing to
  # say where the first one's view of it ended.
  test "a second review is told which commit the first one read", context do
    ticket = to_implementing(context)
    commit_file_on_branch(context.project, ticket.branch, "score.txt", "first")
    ticket = run(ticket, context.worker, "implementation.md")

    first = pending(ticket)
    [%{version: seen}] = Enum.filter(Jobs.spec(first).inputs, &(&1.name == "changeset"))
    ticket = run(ticket, context.worker, "review.md", "changes_requested")

    commit_file_on_branch(context.project, ticket.branch, "score.txt", "second")
    ticket = run(ticket, context.worker, "implementation.md")

    second = pending(ticket)
    assert second.state == "reviewing" and second.attempt == 2

    spec = second |> FakeWorker.assign(context.worker) |> Map.fetch!("spec") |> Spec.from_map()
    assert spec.previous_changeset == seen
    refute Enum.find(spec.inputs, &(&1.name == "changeset")).version == seen
  end

  # Only for a job that reads a changeset now. One whose previous attempt read one under an older
  # pin would otherwise be told what changed since, in a diff it is not given.
  test "a job that reads no changeset is not told which one the last attempt read", context do
    ticket = to_implementing(context)
    first = pending(ticket)
    refute Enum.any?(Jobs.spec(first).inputs, &(&1.name == "changeset"))

    read_one = %{"name" => "changeset", "version" => String.duplicate("a", 40), "content" => ""}
    spec = Map.update!(first.spec, "inputs", &[read_one | &1])
    first |> Ecto.Changeset.change(spec: spec) |> Forge.Repo.update!()

    ticket = run(ticket, context.worker, "implementation.md")
    ticket = run(ticket, context.worker, "review.md", "changes_requested")

    second = pending(ticket)
    assert second.state == "implementing" and second.attempt == 2

    spec = second |> FakeWorker.assign(context.worker) |> Map.fetch!("spec") |> Spec.from_map()
    assert spec.previous_changeset == nil
  end

  test "a tester's note and their reason for sending it back reach the next job", context do
    ticket = to_implementing(context)
    ticket = run(ticket, context.worker, "implementation.md")
    ticket = run(ticket, context.worker, "review.md")
    assert ticket.state == "human_testing"

    {:ok, _ticket} =
      Operator.edit(ticket, context.user, "test-report.md", "The save button does nothing.\n")

    {:ok, ticket} =
      Engine.choose(Tickets.get!(ticket.id), context.user.id, "implementing",
        comment: "  Broken on a phone.  "
      )

    job = pending(ticket)
    spec = Jobs.spec(job)

    assert input_names(job) == ["plan.md", "review.md", "test-report.md"]
    assert Enum.find(spec.inputs, &(&1.name == "test-report.md")).content =~ "does nothing"
    assert spec.absent_inputs == []

    # No job ended in `human_testing`, so there is no outcome to name — only who and why.
    assert spec.entered == %{
             "from" => "human_testing",
             "outcome" => nil,
             "by" => "person",
             "comment" => "Broken on a phone."
           }
  end

  # The guarantee a required input carries: its absence is a failure to hear about, never a job
  # that runs without its plan.
  test "a required input that is missing refuses the transition into its reader", context do
    ticket = run(context.ticket, context.worker, "refinement.md")
    {:ok, ticket} = Engine.decide(ticket, context.user.id, :approved, nil)

    # Planning wrote nothing and ended in error, so there is no plan.md for implementing.
    {:ok, _job} = FakeWorker.run(pending(ticket), context.worker, "nothing")
    ticket = Tickets.get!(ticket.id)
    assert ticket.status == :stuck

    assert {:error, {:missing_input, [{"plan.md", ["implementing" | _]} | _]}} =
             Engine.choose(ticket, context.user.id, "implementing")

    assert Tickets.get!(ticket.id).state == "planning"
  end

  # **A loop that ran out names itself**, with the count `max` was decided on: two loops can lead
  # to one state, so naming only its target said nothing about which had run dry. A person's move
  # along the edge is a round too, so the loop is then spent past its limit and reads so.
  test "a spent loop sticks the ticket with a reason that names the loop", context do
    ticket = to_implementing(context)

    ticket =
      Enum.reduce(1..3, ticket, fn _round, ticket ->
        ticket = run(ticket, context.worker, "implementation.md")
        ticket = run(ticket, context.worker, "review.md", "changes_requested")
        assert ticket.state == "implementing"
        ticket
      end)

    ticket = run(ticket, context.worker, "implementation.md")
    ticket = run(ticket, context.worker, "review.md", "changes_requested")

    assert ticket.status == :stuck
    assert ticket.state == "reviewing"

    assert Engine.why_stuck(ticket) ==
             "the reviewing → implementing loop on changes_requested ran out (3 of 3)"

    {:ok, ticket} = Engine.choose(ticket, context.user.id, "implementing")
    ticket = run(ticket, context.worker, "implementation.md")
    ticket = run(ticket, context.worker, "review.md", "changes_requested")

    assert Engine.why_stuck(ticket) ==
             "the reviewing → implementing loop on changes_requested ran out (4 of 3)"

    assert Engine.rounds(ticket.id)[{"reviewing", "implementing", "changes_requested"}] == 4
  end

  describe "a way that decides" do
    alias ForgeCore.Workflow.Transition

    setup %{ticket: ticket} do
      {:ok, workflow} = Tickets.parsed_workflow(ticket)
      %{workflow: workflow}
    end

    # Both halves, on edges built to be one without the other: approving a document that no state
    # enters a merge for, and entering a merging state that approves nothing.
    test "is an edge that approves or enters a merging state", %{workflow: workflow} do
      approves = %Transition{from: "refining", to: "planning", approve: ["refinement.md"]}
      merges = %Transition{from: "human_testing", to: "merged", approve: []}
      neither = %Transition{from: "planning", to: "implementing"}

      assert Engine.decision_edge?(workflow, approves)
      assert Engine.decision_edge?(workflow, merges)
      refute Engine.decision_edge?(workflow, neither)
    end

    test "is refused with approving: false, and nothing is written", context do
      ticket = to_implementing(context)
      ticket = run(ticket, context.worker, "implementation.md")
      ticket = run(ticket, context.worker, "review.md")
      assert ticket.state == "human_testing"
      events = length(Forge.Events.for_ticket(ticket.id))

      assert {:error, {:decides_on_ticket, "merged"}} =
               Engine.choose(ticket, context.user.id, "merged", approving: false)

      assert Tickets.get!(ticket.id) == ticket
      assert length(Forge.Events.for_ticket(ticket.id)) == events

      # A way that decides nothing is taken either way.
      assert {:ok, %{state: "implementing"}} =
               Engine.choose(ticket, context.user.id, "implementing", approving: false)
    end

    test "approving a document is refused the same way", %{ticket: ticket} = context do
      {:ok, _job} = FakeWorker.run(pending(ticket), context.worker, "nothing")
      stuck = Tickets.get!(ticket.id)
      assert stuck.status == :stuck

      # No version, so the edge is not offered and a move there is a jump: the queue (`jump: false`)
      # is refused it as one, and a caller that asks for it meets the rule job creation uses.
      assert {:error, {:is_jump, "planning"}} =
               Engine.choose(stuck, context.user.id, "planning", approving: false, jump: false)

      assert {:error, {:missing_input, [{"refinement.md", ["planning" | _]} | _]}} =
               Engine.choose(stuck, context.user.id, "planning")
    end
  end
end
