defmodule Forge.ReturnStartTest do
  @moduledoc """
  How a return to an agent state starts, from the platform's side
  (`docs/design/workflow-grammar-v1.md` § How a return starts): the rule's answer written on the
  job and in its assignment, what the workflow's words and a person's choice come to, and what a
  person's act is refused for.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Engine, Events, FakeWorker, Jobs, Storage, Tickets}
  alias Forge.Jobs.Job

  @loop """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      inputs: [ticket, review.md]
      produces: [implementation.md, changeset]
      budget: { turns: 200, tokens: 2M }
    reviewing:
      prompt: agents/review.md
      inputs: [implementation.md, changeset]
      produces: [review.md]
      outcomes: [done, changes_requested]
      budget: { turns: 60, tokens: 600k }
    review_ready: {}
  transitions:
    - { from: implementing,  to: reviewing }
    - { from: reviewing,     to: review_ready }
    - { from: reviewing,     to: implementing, when: changes_requested, max: 3 }
  limits:
    ticket_tokens: 5M
  """

  # The ticket rests in `implementing` with an approval pending, so a person may run it again.
  @again String.replace(
           @loop,
           "- { from: implementing,  to: reviewing }",
           "- { from: implementing,  to: reviewing, approve: [implementation.md] }"
         )

  defp ticket_of(workflow) do
    repo =
      seeded_repo(%{".forge/workflow.yml" => workflow, ".forge/agents/review.md" => "Review.\n"})

    {:ok, project} =
      register_owned!(%{name: "start-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Save scores", body: "."}, {:user, user.id})
    %{ticket: ticket, user: user, worker: FakeWorker.connect()}
  end

  defp pending(ticket) do
    [job] = ticket.id |> Jobs.for_ticket() |> Enum.filter(&(&1.status == :pending))
    job
  end

  # One run of `ticket`'s pending job, writing `name` with `outcome`, uploading its session (unless
  # `session: false`) and reporting the size of its context (`context:`).
  defp run(ticket, worker, name, outcome, opts \\ []) do
    assignment = ticket |> pending() |> FakeWorker.assign(worker)
    key = assignment["store"]["session_prefix"] <> "1.jsonl"

    harness =
      if Keyword.get(opts, :session, true),
        do: %{"session_id" => "sess-#{name}", "session_blob" => key, "version" => "2.1.284"},
        else: %{}

    harness =
      case opts[:context] do
        nil -> harness
        tokens -> Map.put(harness, "context_tokens", tokens)
      end

    {:ok, job} =
      FakeWorker.finish(assignment, "success",
        written: %{name => "---\noutcome: #{outcome}\n---\n# #{name}\n"},
        harness: harness
      )

    {Tickets.get!(ticket.id), job}
  end

  # The implementing attempt's lap: it ran, review sent it back, and attempt 2 waits.
  defp lap(%{ticket: ticket, worker: worker}, opts \\ []) do
    {ticket, first} = run(ticket, worker, "implementation.md", "done", opts)
    {ticket, _review} = run(ticket, worker, "review.md", "changes_requested")
    {ticket, first, pending(ticket)}
  end

  describe "what the workflow says" do
    test "auto resumes a converged attempt whose context is under 150k" do
      context = ticket_of(@loop)
      {_ticket, first, second} = lap(context, context: 149_999)

      assert %Job{start: :resume, start_by: :auto, start_reason: :below, start_size: 149_999} =
               second

      assert second.resume_from_id == first.id
      assert Jobs.protocol_needs(second)[:start] == 22

      assignment = FakeWorker.assign(second, context.worker)
      assert assignment["resume_session"] == "sess-implementation.md"
      assert assignment["session_required"] == true
      assert assignment["fork_session"] == true
      assert %{"way" => "resume", "size" => 149_999} = assignment["spec"]["start"]
    end

    test "auto compacts at 150k, and where no size was reported" do
      context = ticket_of(@loop)
      {_ticket, _first, second} = lap(context, context: 150_000)

      assert %Job{start: :compact, start_by: :auto, start_reason: :at_or_above} = second
      assert Jobs.protocol_needs(second)[:start] == 22
      assignment = FakeWorker.assign(second, context.worker)
      assert assignment["spec"]["start"]["way"] == "compact"
      assert assignment["session_required"] == true

      unsized = ticket_of(@loop)
      {_ticket, _first, second} = lap(unsized)
      assert %Job{start: :compact, start_reason: :no_size, start_size: nil} = second
    end

    test "auto starts fresh after an attempt that ended in error, and after one that kept no session" do
      context = ticket_of(@loop)
      {ticket, first} = run(context.ticket, context.worker, "implementation.md", "done")
      first |> Ecto.Changeset.change(outcome: :error) |> Repo.update!()
      {ticket, _review} = run(ticket, context.worker, "review.md", "changes_requested")

      assert %Job{start: :fresh, start_by: :auto, start_reason: :ended, resume_from_id: nil} =
               pending(ticket)

      bare = ticket_of(@loop)
      {_ticket, _first, second} = lap(bare, session: false)

      assert %Job{start: :fresh, start_by: :engine, start_reason: :nothing_to_carry} = second
      assert Jobs.protocol_needs(second)[:start] == 0
      assert FakeWorker.assign(second, bare.worker)["resume_session"] == nil
    end

    test "auto starts fresh, by the engine, when the instructions changed" do
      context = ticket_of(@loop)
      {ticket, first} = run(context.ticket, context.worker, "implementation.md", "done")
      spec = Map.put(first.spec, "prompt", "Something else entirely.\n")
      first |> Ecto.Changeset.change(spec: spec) |> Repo.update!()
      {ticket, _review} = run(ticket, context.worker, "review.md", "changes_requested")

      assert %Job{start: :fresh, start_by: :engine, start_reason: :instructions_changed} =
               pending(ticket)
    end

    test "a transition's start beats the state's, which beats the defaults'" do
      limits = "limits:\n  ticket_tokens: 5M\n"
      with_defaults = String.replace(@loop, limits, "defaults: { on_return: fresh }\n" <> limits)
      state = "prompt: agents/implement.md\n"

      with_state =
        String.replace(with_defaults, state, state <> "    on_return: resume\n", global: false)

      context = ticket_of(with_defaults)
      {_ticket, _first, second} = lap(context)
      assert %Job{start: :fresh, start_by: :defaults, resume_from_id: nil} = second

      context = ticket_of(with_state)
      {_ticket, first, second} = lap(context)
      assert %Job{start: :resume, start_by: :state, resume_from_id: from} = second
      assert from == first.id

      edge = String.replace(with_state, "max: 3 }", "max: 3, start: compact }")
      context = ticket_of(edge)
      {_ticket, _first, second} = lap(context)
      assert %Job{start: :compact, start_by: :transition} = second
    end
  end

  describe "the transition that chose a start" do
    test "is the edge the ticket came back by, and a jump into the state is no transition" do
      context = ticket_of(@loop)
      {_ticket, _first, second} = lap(context)

      assert %{from: "reviewing", to: "implementing", outcome: "changes_requested"} =
               Jobs.entering_transition(second)

      # A jump into the same state, taken after the edge and before the job it is asked about.
      {:ok, _jump} =
        Events.append("transition.taken", {:user, context.user.id}, %{
          ticket_id: context.ticket.id,
          payload: %{"from" => "review_ready", "to" => "implementing", "jump" => true}
        })

      later = %{second | inserted_at: DateTime.add(second.inserted_at, 60, :second)}

      assert %{from: "reviewing", to: "implementing", outcome: "changes_requested"} =
               Jobs.entering_transition(later)

      # A job older than every edge has none to name.
      earlier = %{second | inserted_at: DateTime.add(second.inserted_at, -3600, :second)}
      assert Jobs.entering_transition(earlier) == nil
    end
  end

  describe "a person running a state again" do
    setup do
      context = ticket_of(@again)
      {ticket, first} = run(context.ticket, context.worker, "implementation.md", "done")
      assert is_map(ticket.pending_transition)
      Map.merge(context, %{ticket: ticket, first: first})
    end

    test "starts fresh unless they chose, and the job says they did", ctx do
      {:ok, _ticket} = Engine.retry(ctx.ticket, ctx.user.id)

      assert %Job{start: :fresh, start_by: :person, resume_from_id: nil} = pending(ctx.ticket)
    end

    test "may carry the session on, and that is theirs on the job and on the event", ctx do
      {:ok, _ticket} = Engine.retry(ctx.ticket, ctx.user.id, start: "resume")

      assert %Job{start: :resume, start_by: :person, start_user_id: user_id, resume_from_id: from} =
               job = pending(ctx.ticket)

      assert user_id == ctx.user.id
      assert from == ctx.first.id
      assert Jobs.protocol_needs(job)[:start] == 22

      assert [%{payload: %{"start" => "resume"}}] =
               ctx.ticket.id
               |> Events.for_ticket()
               |> Enum.filter(&(&1.type == "ticket.retried" and &1.payload["start"]))
    end

    test "may carry it on across changed instructions, which the engine would not", ctx do
      spec = Map.put(ctx.first.spec, "prompt", "Changed.\n")
      ctx.first |> Ecto.Changeset.change(spec: spec) |> Repo.update!()

      {:ok, _ticket} = Engine.retry(ctx.ticket, ctx.user.id, start: "compact")
      assert %Job{start: :compact, start_by: :person} = pending(ctx.ticket)
    end

    test "is refused a word that is not one, naming the words", ctx do
      assert {:error, {:start, {:invalid, "sideways"}, allowed}} =
               Engine.retry(ctx.ticket, ctx.user.id, start: "sideways")

      assert allowed == ~w(auto resume compact fresh)
      refute Enum.any?(Jobs.for_ticket(ctx.ticket.id), &(&1.status == :pending))
    end

    test "is refused a carry when the attempt before kept no session" do
      context = ticket_of(@again)

      {ticket, _first} =
        run(context.ticket, context.worker, "implementation.md", "done", session: false)

      assert {:error, {:start, :nothing_to_carry, allowed}} =
               Engine.retry(ticket, context.user.id, start: "resume")

      assert allowed == ~w(auto fresh)
      assert {:ok, _ticket} = Engine.retry(ticket, context.user.id, start: "auto")

      assert %Job{start: :fresh, start_by: :engine, start_reason: :nothing_to_carry} =
               pending(ticket)
    end
  end

  # A ticket at rest in a human state with a way back into each agent state, and one into a state
  # that runs no agent: what a person's move by hand is asked.
  @waiting String.replace(
             @loop,
             "limits:",
             "  - { from: review_ready,  to: implementing }\n" <>
               "  - { from: review_ready,  to: parked }\nlimits:"
           )
           |> String.replace("  review_ready: {}\n", "  review_ready: {}\n  parked: {}\n")

  describe "a person moving a ticket by hand into an agent state" do
    setup do
      context = ticket_of(@waiting)

      {ticket, _first} =
        run(context.ticket, context.worker, "implementation.md", "done", session: false)

      {ticket, _review} = run(ticket, context.worker, "review.md", "done", session: false)
      assert ticket.state == "review_ready"
      Map.put(context, :ticket, ticket)
    end

    test "is refused a carry by a transition when the attempt there kept no session", ctx do
      assert {:error, {:start, :nothing_to_carry, allowed}} =
               Engine.choose(ctx.ticket, ctx.user.id, "implementing", start: "resume")

      assert allowed == ~w(auto fresh)
      assert Tickets.get!(ctx.ticket.id).state == "review_ready"
    end

    test "is refused a carry by a jump when the attempt there kept no session", ctx do
      for word <- ~w(resume compact) do
        assert {:error, {:start, :nothing_to_carry, _allowed}} =
                 Engine.choose(ctx.ticket, ctx.user.id, "reviewing", start: word, jump: true)
      end

      assert Tickets.get!(ctx.ticket.id).state == "review_ready"
    end

    test "is refused a start into a state that runs no agent", ctx do
      assert {:error, {:start, :not_an_agent_state, []}} =
               Engine.choose(ctx.ticket, ctx.user.id, "parked", start: "fresh")

      assert Tickets.get!(ctx.ticket.id).state == "review_ready"
    end
  end

  # The edge back into `implementing` says `compact`, the first attempt's instructions have since
  # changed and it kept a session: what the form is drawn on is what pressing it as it opened does.
  @compacting String.replace(
                @waiting,
                "  - { from: review_ready,  to: implementing }",
                "  - { from: review_ready,  to: implementing, start: compact }"
              )

  describe "a move whose edge says compact over changed instructions" do
    setup do
      context = ticket_of(@compacting)
      {ticket, first} = run(context.ticket, context.worker, "implementation.md", "done")
      spec = Map.put(first.spec, "prompt", "Something else entirely.\n")
      first |> Ecto.Changeset.change(spec: spec) |> Repo.update!()
      {ticket, _review} = run(ticket, context.worker, "review.md", "done")
      assert ticket.state == "review_ready"
      workflow = Tickets.workflow(ticket)

      edge =
        workflow
        |> ForgeCore.Workflow.transitions_from("review_ready")
        |> Enum.find(&(&1.to == "implementing"))

      offer = Forge.Jobs.Start.offer(ticket, workflow, "implementing", :move, transition: edge)
      Map.merge(context, %{ticket: ticket, offer: offer})
    end

    test "is drawn opening on fresh, which is what pressing it as it opened does", ctx do
      assert %{opens_on: "fresh", ways: ways} = ctx.offer
      assert %{way: :fresh, by: :engine, reason: :instructions_changed} = ways["fresh"]
      # The carrying word is a choice, and a person's.
      assert %{way: :compact, by: :person, changed: true} = ways["compact"]

      {:ok, _ticket} = Engine.choose(ctx.ticket, ctx.user.id, "implementing")

      assert %Job{start: :fresh, start_by: :engine, start_reason: :instructions_changed} =
               pending(ctx.ticket)
    end

    test "carries when the person picks the word, which is then theirs", ctx do
      {:ok, _ticket} = Engine.choose(ctx.ticket, ctx.user.id, "implementing", start: "compact")

      assert %Job{start: :compact, start_by: :person} = pending(ctx.ticket)
    end
  end

  describe "a carried start whose session has gone" do
    test "fails the job before a machine is spoken to, and does not start cold" do
      context = ticket_of(@loop)
      {_ticket, first, second} = lap(context, context: 20_000)
      :ok = Storage.delete(Jobs.get!(first.id).session_blob["key"])

      assert {:error, {:start_failed, "session", _why}} = Jobs.assign(second, context.worker)

      assert %Job{status: :finished, outcome: :error} = Jobs.get!(second.id)

      assert %{"step" => "session"} =
               Events.latest_for_job(second.id, "job.finished").payload["start_failed"]
    end
  end

  describe "what a run reports of its context" do
    test "is recorded on the run when it is a size, and left out when it is not" do
      context = ticket_of(@loop)

      {_ticket, first} =
        run(context.ticket, context.worker, "implementation.md", "done", context: 88_000)

      assert [%{context_tokens: 88_000}] = Jobs.Runs.for_job(first.id)

      other = ticket_of(@loop)
      {_ticket, first} = run(other.ticket, other.worker, "implementation.md", "done", context: -5)
      assert [%{context_tokens: nil}] = Jobs.Runs.for_job(first.id)
    end

    test "a compaction's sizes are recorded with it" do
      context = ticket_of(@loop)
      assignment = context.ticket |> pending() |> FakeWorker.assign(context.worker)

      {:ok, job} =
        FakeWorker.finish(assignment, "success",
          harness: %{"compaction" => %{"before" => 412_000, "after" => 31_000}}
        )

      assert [%{compacted_before: 412_000, compacted_after: 31_000}] = Jobs.Runs.for_job(job.id)
    end
  end
end
