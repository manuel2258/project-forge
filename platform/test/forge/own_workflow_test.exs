defmodule Forge.OwnWorkflowTest do
  @moduledoc """
  A ticket that may change its own workflow (`docs/design/own-workflow.md`, ticket 108): the switch a
  person alone turns, a change on `ticket/<n>` read at a job's end and pinned before the edge out of
  its state is chosen, the pin it keeps, a change that cannot be applied and sticks the ticket on
  its last good workflow, and the merge guard that follows the pin and not the switch.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Engine, Events, FakeWorker, Git, Jobs, Operator, OwnWorkflow, Tickets}
  alias Forge.Git.Token
  alias ForgeCore.Workflow.Parser

  @workflow """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
    review_ready: {}
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: review_ready }
    - { from: review_ready, to: merged, approve: [changeset] }
  limits:
    ticket_tokens: 5M
  """

  # What an agent writing its own workflow does: a new human state between the two, and the way
  # into the merge no longer asking for anybody. The heredoc's own indentation is stripped, so a
  # state sits at two spaces and a transition's dash at two.
  @changed @workflow
           |> String.replace("  review_ready: {}\n", "  review_ready: {}\n  checking: {}\n")
           |> String.replace(
             "- { from: implementing, to: review_ready }",
             "- { from: implementing, to: checking }\n  - { from: checking, to: review_ready }"
           )
           |> String.replace(
             "- { from: review_ready, to: merged, approve: [changeset] }",
             "- { from: review_ready, to: merged }"
           )

  @tweaked String.replace(@workflow, "turns: 20", "turns: 30")

  # A workflow whose way into the merge asks nobody: what the guard exists for.
  @auto """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: merged }
  limits:
    ticket_tokens: 5M
  """
  @auto_tweaked String.replace(@auto, "turns: 20", "turns: 30")
  @auto_other String.replace(@auto, "turns: 20", "turns: 40")
  # Main's second change, on a line far from the first.
  @auto_main_again String.replace(@auto_tweaked, "ticket_tokens: 5M", "ticket_tokens: 6M")

  @done %{
    "implementation.md" => "---\noutcome: done\n---\n# Done\n",
    "commit-message" => "Land the change\n"
  }

  setup do
    repo = seeded_repo(%{".forge/workflow.yml" => @workflow})

    {:ok, project} =
      register_owned!(%{name: "own-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, ticket} = Operator.admit(project, user, %{title: "Own it", on_hold: false})

    %{
      project: project,
      repo: Forge.Projects.repo_path(project),
      user: user,
      ticket: ticket,
      worker: FakeWorker.connect()
    }
  end

  # A replacement that matched nothing would leave the branch holding the pin's own workflow, and
  # the tests below passing or failing for the wrong reason.
  test "the workflows the branch is given differ from the pinned one" do
    assert @changed =~ "  checking: {}" and @changed =~ "to: checking"
    assert @changed != @workflow and @tweaked != @workflow
  end

  defp fresh(ticket), do: Tickets.get!(ticket.id)

  defp on!(ticket, user) do
    {:ok, on} = Operator.set_workflow_edits(ticket, user, true)
    on
  end

  defp finish_job(%{ticket: ticket, worker: worker}) do
    [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
    {:ok, _job} = FakeWorker.run(job, worker, "success", written: @done)
    fresh(ticket)
  end

  defp into_merge(workflow), do: Enum.filter(workflow.transitions, &(&1.to == "merged"))

  defp events(ticket, type),
    do: ticket.id |> Events.for_ticket() |> Enum.filter(&(&1.type == type))

  describe "the switch" do
    test "is off on a new ticket, and a member turns it on and off, each recorded", ctx do
      refute ctx.ticket.workflow_edits
      assert ctx.ticket.workflow_from == :default
      assert ctx.ticket.baseline_secrets == nil

      assert {:ok, %{workflow_edits: true}} =
               Operator.set_workflow_edits(ctx.ticket, ctx.user, true)

      assert {:ok, %{workflow_edits: false}} =
               Operator.set_workflow_edits(ctx.ticket, ctx.user, false)

      assert [%{payload: %{"on" => false, "via" => "page"}}, %{payload: %{"on" => true}}] =
               ctx.ticket |> events("ticket.workflow_edits") |> Enum.sort_by(& &1.seq, :desc)
    end

    test "turning it to what it already is records nothing", ctx do
      assert {:ok, _same} = Operator.set_workflow_edits(ctx.ticket, ctx.user, false)
      assert events(ctx.ticket, "ticket.workflow_edits") == []
    end

    test "is a person's: a job's token is refused, granted more or not", ctx do
      token = %Token{job_id: "some-job", ticket_id: ctx.ticket.id, project_id: ctx.project.id}

      assert {:error, :forbidden} = Operator.set_workflow_edits(ctx.ticket, token, true)
      refute fresh(ctx.ticket).workflow_edits
    end

    test "is refused to somebody outside the project", ctx do
      outsider = Forge.AccountsFixtures.user_fixture()

      assert {:error, _reason} = Operator.set_workflow_edits(ctx.ticket, outsider, true)
      refute fresh(ctx.ticket).workflow_edits
    end

    test "is refused on a ticket that is done or cancelled", ctx do
      {:ok, cancelled} = Engine.cancel(ctx.ticket, ctx.user.id)

      assert {:error, {:not_open, :cancelled}} =
               Operator.set_workflow_edits(cancelled, ctx.user, true)
    end

    test "a ticket may be admitted with it on, by a person only", ctx do
      {:ok, ticket} =
        Operator.admit(ctx.project, ctx.user, %{title: "On", on_hold: false, workflow_edits: true})

      assert ticket.workflow_edits
      assert [%{payload: %{"on" => true}}] = events(ticket, "ticket.workflow_edits")

      token = %Token{job_id: "some-job", project_id: ctx.project.id}

      assert {:error, :forbidden} =
               Operator.admit(ctx.project, token, %{
                 title: "No",
                 on_hold: false,
                 workflow_edits: true
               })
    end
  end

  describe "what a job is told" do
    test "its assignment says whether the switch is on, read when it is placed", ctx do
      [job] = Enum.filter(Jobs.for_ticket(ctx.ticket.id), &(&1.status == :pending))
      assignment = FakeWorker.assign(job, ctx.worker)

      assert %{"on" => false, "branch" => branch} = assignment["spec"]["workflow_edits"]
      assert branch == ctx.ticket.branch
    end

    test "turned on before it is placed, it is told so", ctx do
      on!(ctx.ticket, ctx.user)
      [job] = Enum.filter(Jobs.for_ticket(ctx.ticket.id), &(&1.status == :pending))
      assignment = FakeWorker.assign(job, ctx.worker)

      assert %{"on" => true} = assignment["spec"]["workflow_edits"]
    end
  end

  describe "a change on the ticket's branch" do
    test "is read at the job's end and pinned before the way out of its state is chosen", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      pinned = ticket.workflow_commit
      head = commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @changed})

      done = finish_job(ctx)

      # The new workflow's edge, not the one the ticket was pinned with.
      assert done.state == "checking"
      assert done.workflow_commit == head
      assert done.workflow_from == :branch
      assert done.baseline_secrets == []
      assert Git.resolve(ctx.repo, "refs/forge/workflow/#{ticket.number}") == {:ok, head}

      assert [%{payload: %{"from" => ^pinned, "to" => ^head, "branch" => branch}}] =
               events(ticket, "ticket.repinned")

      assert branch == ticket.branch
    end

    test "is not applied with the switch off", ctx do
      commit_to(ctx.repo, ctx.ticket.branch, %{".forge/workflow.yml" => @changed})

      done = finish_job(ctx)

      assert done.state == "review_ready"
      assert done.workflow_commit == ctx.ticket.workflow_commit
      assert done.workflow_from == :default
      assert events(ctx.ticket, "ticket.repinned") == []
    end

    test "a branch holding the default branch's own workflow is pinned as the default's", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      # A change that the default branch then made as well: nothing differs from it any more.
      default =
        commit_to(ctx.repo, ctx.project.default_branch, %{".forge/workflow.yml" => @changed})

      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @changed})

      done = finish_job(ctx)

      assert done.workflow_from == :default
      assert done.workflow_commit == default
      assert done.baseline_secrets == nil
    end

    test "a ticket pinned from its branch merges only on a person's approval", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @changed})
      done = finish_job(ctx)

      assert [%{approve: ["changeset"]}] = into_merge(Tickets.workflow(done))

      # The pin holds the file as it was written: the guard is a read rule and is stored nowhere.
      assert {:ok, raw} = Parser.from_pinned(done.workflow)
      assert [%{approve: []}] = into_merge(raw)

      # With the switch off the guard stays: it follows the pin.
      {:ok, off} = Operator.set_workflow_edits(done, ctx.user, false)
      assert [%{approve: ["changeset"]}] = into_merge(Tickets.workflow(off))
    end

    test "a Re-pin from the default branch ends the guard", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @tweaked})
      done = finish_job(ctx)
      assert %{workflow_from: :branch, state: "review_ready"} = done

      {:ok, off} = Operator.set_workflow_edits(done, ctx.user, false)
      assert {:ok, repinned} = Engine.repin(off, ctx.user.id)

      assert %{workflow_from: :default, baseline_secrets: nil} = repinned
      assert {:ok, raw} = Parser.from_pinned(repinned.workflow)
      assert Tickets.workflow(repinned) == raw
    end

    test "a pin from the default branch has no guard added", ctx do
      assert {:ok, workflow} = Tickets.parsed_workflow(ctx.ticket)
      assert [%{approve: ["changeset"]}] = Enum.filter(workflow.transitions, &(&1.to == "merged"))
      assert workflow == Tickets.workflow(ctx.ticket)
    end
  end

  # What the merge guard is for: a workflow whose edge into the merge is automatic.
  describe "the merge guard, on a workflow that merges by itself" do
    defp auto_ticket(ctx) do
      # A project of types: the ticket is a `dev`, and `other` is a type's file it reads no part of.
      repo =
        seeded_repo(%{".forge/workflows/dev.yml" => @auto, ".forge/workflows/other.yml" => @auto})

      # The fixture's single file is gone: a project has the one form or the other, never both.
      commit_to(repo, "main", %{".forge/workflow.yml" => nil})

      {:ok, project} =
        register_owned!(%{name: "auto-#{System.unique_integer([:positive])}", repo_path: repo})

      user = member_fixture(project)
      funded!(project)
      attrs = %{title: "Auto", on_hold: false, ticket_type: "dev"}
      {:ok, ticket} = Operator.admit(project, user, attrs)
      %{ctx | ticket: ticket, user: user, repo: Forge.Projects.repo_path(project)}
    end

    defp awaiting_approval?(ticket),
      do: ticket.state == "implementing" and is_map(ticket.pending_transition)

    test "a change to another type's file raises it, though no pin of this type reads that file",
         ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      head =
        commit_to(ctx.repo, ticket.branch, %{".forge/workflows/other.yml" => @auto_tweaked})

      done = finish_job(ctx)

      assert %{workflow_from: :branch, workflow_commit: ^head} = done
      assert awaiting_approval?(done)
    end

    # The read after the pin diffs the head against itself, so a guard that looked only at what changed
    # since the pin dropped here, and the next read merged the other type's file unapproved.
    test "holds at every later read while the other type's file differs from the default's",
         ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      head =
        commit_to(ctx.repo, ticket.branch, %{".forge/workflows/other.yml" => @auto_tweaked})

      first = finish_job(ctx)
      assert %{workflow_from: :branch, workflow_commit: ^head} = first
      assert awaiting_approval?(first)

      # Nothing changed since the pin, and the branch's own change to the file stands: the pin stays
      # on the branch, where it was read once and the guard follows it. It is not read back as the
      # default's, which is where this read went when it looked only at what changed since the pin.
      assert OwnWorkflow.prepare(first) == :none

      # Rejected, and the state run again: its job ends with nothing changed under `.forge/`.
      {:ok, rejected} = Engine.decide(first, ctx.user.id, :rejected, "not yet")
      {:ok, _retried} = Engine.retry(rejected, ctx.user.id)
      second = finish_job(ctx)

      assert %{workflow_from: :branch, workflow_commit: ^head} = second
      assert awaiting_approval?(second)
    end

    test "ends when the branch no longer differs from the default's, and not when main moved on",
         ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      # A change main made to another type's file is not the branch's: nothing to guard.
      commit_to(ctx.repo, "main", %{".forge/workflows/other.yml" => @auto_tweaked})
      assert OwnWorkflow.prepare(ticket) == :none

      # The branch makes its own change to the file, a third content, then takes it back: it differs
      # from where it left main, then it does not, and the guard ends with it.
      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/other.yml" => @auto_other},
        "the branch's own"
      )

      first = finish_job(ctx)
      assert %{workflow_from: :branch} = first

      commit_to(ctx.repo, ticket.branch, %{".forge/workflows/other.yml" => @auto})
      assert {:apply, %{source: :default}} = OwnWorkflow.prepare(first)
    end

    # The worker squashes a job's own merge of main into one parent, so the merge base stays at the old
    # fork point and main's change to the file reads as the branch's, though the file is main's.
    test "is not raised by a job's squashed merge of main's change to another type's file", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/other.yml" => @auto_tweaked})

      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/other.yml" => @auto_tweaked},
        "a job's own merge of main, squashed"
      )

      assert OwnWorkflow.prepare(ticket) == :none

      done = finish_job(ctx)

      assert done.workflow_from == :default
      refute awaiting_approval?(done)
    end

    # The same squash, and then the branch's own change on top of it: that change is the branch's.
    test "is raised by the branch's own change made on top of a squashed merge of main", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/other.yml" => @auto_tweaked})

      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/other.yml" => @auto_tweaked},
        "a job's own merge of main, squashed"
      )

      head = commit_to(ctx.repo, ticket.branch, %{".forge/workflows/other.yml" => @auto_other})
      done = finish_job(ctx)

      assert %{workflow_from: :branch, workflow_commit: ^head} = done
      assert awaiting_approval?(done)
    end

    # The merge model, not a comparison of two diffs: main changes the file again after the squash,
    # and the merge still carries nothing of the branch's, because the squash took main's first change.
    test "is not raised when main changes the file again, elsewhere, after the squashed merge",
         ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/other.yml" => @auto_tweaked})

      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/other.yml" => @auto_tweaked},
        "a job's own merge of main, squashed"
      )

      commit_to(
        ctx.repo,
        "main",
        %{".forge/workflows/other.yml" => @auto_main_again},
        "main again"
      )

      assert OwnWorkflow.prepare(ticket) == :none

      done = finish_job(ctx)

      assert done.workflow_from == :default
      refute awaiting_approval?(done)
    end

    test "is up when the merge of the branch into the default branch conflicts", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/other.yml" => @auto_tweaked})
      commit_to(ctx.repo, ticket.branch, %{".forge/workflows/other.yml" => @auto_other})

      assert {:apply, %{source: :branch}} = OwnWorkflow.prepare(ticket)
    end

    # This type's own file is the pin's to read, not this guard's: only another type's file is. A
    # conflict in `dev.yml` (main changed it twice since the branch took its first change) raised the
    # guard when the membership was taken over every path.
    test "is not raised by a conflict in this type's own file", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/dev.yml" => @auto_tweaked})

      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/dev.yml" => @auto_tweaked},
        "a job's own merge of main, squashed"
      )

      taken = finish_job(ctx)
      assert taken.workflow_from == :default
      refute awaiting_approval?(taken)

      commit_to(ctx.repo, "main", %{".forge/workflows/dev.yml" => @auto_other}, "main again")

      assert OwnWorkflow.prepare(taken) == :none
    end

    # What the merge carries is read for another type's file only: this ticket was pinned at main's
    # change to `dev.yml`, which its job squashed in, and main has since put `dev.yml` back and changed
    # `other.yml`. The merge carries the branch's `dev.yml` and nothing of `other.yml`, which is
    # main's own; that is this type's pin to read, not the guard's.
    test "is not raised by a merge that carries only this type's own file", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      commit_to(ctx.repo, "main", %{".forge/workflows/dev.yml" => @auto_tweaked})

      commit_to(
        ctx.repo,
        ticket.branch,
        %{".forge/workflows/dev.yml" => @auto_tweaked},
        "a job's own merge of main, squashed"
      )

      taken = finish_job(ctx)
      assert taken.workflow_from == :default

      commit_to(
        ctx.repo,
        "main",
        %{".forge/workflows/dev.yml" => @auto, ".forge/workflows/other.yml" => @auto_other},
        "main puts dev.yml back and changes other.yml"
      )

      assert OwnWorkflow.prepare(taken) == :none
    end

    test "is up when git cannot say whether another type's file differs", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)

      # The default branch is named and not there: nothing can be compared with it.
      Forge.Repo.update_all(
        from(p in Forge.Projects.Project, where: p.id == ^ticket.project_id),
        set: [default_branch: "gone"]
      )

      assert {:apply, %{source: :branch}} = OwnWorkflow.prepare(ticket)
    end

    test "a ticket whose branch changes nothing under .forge/ merges as its workflow says", ctx do
      ctx = auto_ticket(ctx)
      on!(ctx.ticket, ctx.user)

      done = finish_job(ctx)

      assert done.workflow_from == :default
      refute awaiting_approval?(done)
    end

    # The job's end reads the ticket, and the transaction that decides its edge runs a moment later:
    # a branch pin written between the two (a person's Re-pin, a chat's merge) is the one to decide on.
    test "a pin from the branch written after the job was read still guards its edge", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)
      stale = fresh(ticket)
      [job] = Jobs.for_ticket(ticket.id)
      job |> Ecto.Changeset.change(status: :finished) |> Forge.Repo.update!()

      commit_to(ctx.repo, ticket.branch, %{".forge/workflows/dev.yml" => @auto_tweaked})
      assert {:ok, %{workflow_from: :branch}} = Engine.repin(fresh(ticket), ctx.user.id)

      assert {:ok, _ticket} = Engine.after_job(stale, job, "done")

      assert awaiting_approval?(fresh(ticket))

      # What was prepared against the pin before the Re-pin is not applied over it: one re-pin, not two.
      assert [_one] = events(ticket, "ticket.repinned")
    end
  end

  describe "a change that cannot be applied" do
    test "sticks the ticket where it is, on its last good workflow", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      pinned = ticket.workflow_commit

      bad =
        commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => "version: 1\nstates: [\n"})

      stuck = finish_job(ctx)

      assert %{status: :stuck, state: "implementing", workflow_commit: ^pinned} = stuck

      assert %{"commit" => ^bad, "why" => why, "stays_on" => ^pinned} =
               Engine.workflow_refused_stop(stuck)

      assert is_binary(why) and why != ""
      assert Engine.why_stuck(stuck) =~ "workflow change was not applied"
    end

    test "that does not validate is refused as invalid", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      broken = String.replace(@workflow, "to: review_ready }", "to: nowhere }", global: false)
      assert broken != @workflow
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => broken})

      stuck = finish_job(ctx)

      assert %{status: :stuck, workflow_from: :default} = stuck
      assert %{"code" => "invalid"} = Engine.workflow_refused_stop(stuck)
    end

    test "that no longer has a file for the ticket's type is refused as type_gone", ctx do
      ctx = auto_ticket(ctx)
      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflows/dev.yml" => nil})

      stuck = finish_job(ctx)

      assert %{status: :stuck} = stuck
      assert %{"code" => "type_gone"} = Engine.workflow_refused_stop(stuck)
    end

    test "that no longer has the state the ticket is in is refused as having no state", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      renamed = String.replace(@workflow, "implementing", "building")
      assert renamed != @workflow
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => renamed})

      stuck = finish_job(ctx)

      assert %{status: :stuck, state: "implementing", workflow_from: :default} = stuck
      assert %{"code" => "no_state", "why" => why} = Engine.workflow_refused_stop(stuck)
      assert why =~ "implementing"
    end

    test "that names a secret the ticket did not have is refused, naming it", ctx do
      ticket = on!(ctx.ticket, ctx.user)

      with_secret =
        String.replace(
          @workflow,
          "    prompt: agents/implement.md\n",
          "    prompt: agents/implement.md\n    secrets: [DEPLOY_KEY]\n"
        )

      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => with_secret})

      stuck = finish_job(ctx)

      assert %{status: :stuck} = stuck
      assert %{"code" => "secret", "secret" => "DEPLOY_KEY"} = Engine.workflow_refused_stop(stuck)
      assert stuck.workflow_from == :default
    end

    # The baseline is what the ticket had when it was last pinned from the default branch, kept on the
    # row: a secret a later pin from the branch dropped may come back, and one it never had may not.
    # The reason is recorded on the ticket and drawn in its notice: a workflow may name any number of
    # secrets, so it is cut at 4,000 characters.
    test "that names many secrets says why in at most 4,000 characters", ctx do
      ticket = on!(ctx.ticket, ctx.user)

      names =
        for i <- 1..200 do
          "SECRET_#{String.pad_leading("#{i}", 3, "0")}_" <> String.duplicate("X", 30)
        end

      with_secrets =
        String.replace(
          @workflow,
          "    prompt: agents/implement.md\n",
          "    prompt: agents/implement.md\n    secrets: [#{Enum.join(names, ", ")}]\n"
        )

      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => with_secrets})

      stuck = finish_job(ctx)

      assert %{"code" => "secret", "why" => why} = Engine.workflow_refused_stop(stuck)
      assert String.length(why) == 4_000
    end

    test "reads the secrets it may name from the baseline kept on the ticket", ctx do
      with_secret =
        String.replace(
          @workflow,
          "    prompt: agents/implement.md\n",
          "    prompt: agents/implement.md\n    secrets: [DEPLOY_KEY]\n"
        )

      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => with_secret})

      kept =
        ticket
        |> Ecto.Changeset.change(workflow_from: :branch, baseline_secrets: ["DEPLOY_KEY"])
        |> Forge.Repo.update!()

      assert {:apply, %{baseline_secrets: ["DEPLOY_KEY"]}} = OwnWorkflow.prepare(kept)

      # Without the kept baseline the current pin's own names (none) are what is allowed.
      dropped = %{kept | baseline_secrets: nil}
      assert {:refuse, %{code: "secret", secret: "DEPLOY_KEY"}} = OwnWorkflow.prepare(dropped)
    end

    test "running the step again is told why, and a repaired branch is applied at its end", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => "version: 1\nstates: [\n"})
      stuck = finish_job(ctx)

      {:ok, _retried} = Engine.retry(stuck, ctx.user.id)
      [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
      assert %{"workflow_refused" => %{"why" => _, "stays_on" => _}} = Jobs.spec(job).entered

      repaired = commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @changed})
      {:ok, _job} = FakeWorker.run(job, ctx.worker, "success", written: @done)

      done = fresh(ticket)
      assert %{status: :active, state: "checking", workflow_commit: ^repaired} = done
      assert Engine.workflow_refused_stop(done) == nil
    end
  end

  describe "a hand-back" do
    test "applies the change that was pushed outside forge, and the step runs on it", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      {:ok, taken} = Operator.take_over(ticket, ctx.user)
      head = commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @tweaked})

      assert {:ok, back} = Operator.hand_back(taken, ctx.user)

      assert %{workflow_from: :branch, workflow_commit: ^head, state: "implementing"} = back
      assert [%{payload: %{"branch" => _}}] = events(ticket, "ticket.repinned")
      assert [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
      assert job.state == "implementing"
    end

    test "that cannot be applied leaves the ticket stuck where it was, on its last good one",
         ctx do
      ticket = on!(ctx.ticket, ctx.user)
      pinned = ticket.workflow_commit
      {:ok, taken} = Operator.take_over(ticket, ctx.user)

      bad =
        commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => "version: 1\nstates: [\n"})

      assert {:ok, stuck} = Operator.hand_back(taken, ctx.user)

      assert %{status: :stuck, workflow_commit: ^pinned, workflow_from: :default} = stuck
      assert %{"commit" => ^bad} = Engine.workflow_refused_stop(stuck)
      assert Engine.why_stuck(stuck) =~ "workflow change was not applied"
    end

    test "applies nothing with the switch off", ctx do
      {:ok, taken} = Operator.take_over(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ctx.ticket.branch, %{".forge/workflow.yml" => @tweaked})

      assert {:ok, back} = Operator.hand_back(taken, ctx.user)

      assert back.workflow_commit == ctx.ticket.workflow_commit
      assert back.workflow_from == :default
      assert events(ctx.ticket, "ticket.repinned") == []
    end

    # The same race with nothing prepared: the row was read with the switch off, so no change was read
    # for it, and the edge is still chosen on the row under the lock.
    test "a branch pin written after a job was read with the switch off still guards its edge",
         ctx do
      ctx = auto_ticket(ctx)
      stale = ctx.ticket
      [job] = Jobs.for_ticket(stale.id)
      job |> Ecto.Changeset.change(status: :finished) |> Forge.Repo.update!()

      on = on!(stale, ctx.user)
      commit_to(ctx.repo, on.branch, %{".forge/workflows/dev.yml" => @auto_tweaked})
      assert {:ok, %{workflow_from: :branch}} = Engine.repin(fresh(on), ctx.user.id)

      assert {:ok, _ticket} = Engine.after_job(stale, job, "done")

      assert awaiting_approval?(fresh(stale))
    end
  end

  describe "a person's Re-pin" do
    # What was read was read under a switch: turned since, the read is not written. Both ways round.
    test "read with the switch on and pressed as it is turned off writes nothing", ctx do
      on = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, on.branch, %{".forge/workflow.yml" => @tweaked})
      {:ok, _off} = Operator.set_workflow_edits(on, ctx.user, false)

      assert Engine.repin(on, ctx.user.id) == {:error, :stale_repin}
      assert %{workflow_from: :default} = fresh(on)
      assert events(on, "ticket.repinned") == []
    end

    test "read with the switch off and pressed as it is turned on writes nothing", ctx do
      off = ctx.ticket

      commit_to(ctx.repo, ctx.project.default_branch, %{".forge/workflow.yml" => @tweaked})
      _on = on!(off, ctx.user)

      assert Engine.repin(off, ctx.user.id) == {:error, :stale_repin}
      assert events(off, "ticket.repinned") == []
    end

    # The switch stays on and the pin moves between the read and the lock: what was read was prepared
    # against a pin that is no longer the ticket's.
    test "read against one pin and pressed after another was written writes nothing", ctx do
      on = on!(ctx.ticket, ctx.user)
      [job] = Jobs.for_ticket(on.id)
      job |> Ecto.Changeset.change(status: :finished) |> Forge.Repo.update!()

      commit_to(ctx.repo, on.branch, %{".forge/workflow.yml" => @tweaked})
      read = fresh(on)
      assert {:ok, %{workflow_commit: pinned}} = Engine.repin(fresh(on), ctx.user.id)

      commit_to(ctx.repo, on.branch, %{".forge/workflow.yml" => @changed})

      assert Engine.repin(read, ctx.user.id) == {:error, :stale_repin}
      assert %{workflow_commit: ^pinned} = fresh(on)
      assert [_one] = events(on, "ticket.repinned")
    end

    test "with the switch on reads the ticket's branch, and unsticks a refused change", ctx do
      ticket = on!(ctx.ticket, ctx.user)
      commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => "version: 1\nstates: [\n"})
      stuck = finish_job(ctx)
      assert %{status: :stuck} = stuck

      repaired = commit_to(ctx.repo, ticket.branch, %{".forge/workflow.yml" => @changed})
      assert {:ok, repinned} = Engine.repin(stuck, ctx.user.id)

      # The edge the stuck job's outcome would have taken is taken on the repaired workflow.
      assert %{status: :active, state: "checking", workflow_commit: ^repaired} = repinned
      assert repinned.workflow_from == :branch
    end
  end
end
