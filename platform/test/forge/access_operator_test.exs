defmodule Forge.AccessOperatorTest do
  @moduledoc """
  The doors for a job's access (`Forge.Operator.request_access/2`, `grant_access/4`,
  `refuse_access/4`, `withdraw_access/2`; `docs/design/tokens.md` § A job's access): who may press
  each, and what follows — a request parks the job when its run ends, a decision resumes it told what
  was decided, and the end of the ticket closes what was open.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Engine, Events, FakeWorker, Grants, Jobs, Operator, Tickets}
  alias Forge.Git.Tokens
  alias Forge.Grants.{Grant, Request}
  alias Forge.Tokens.Areas
  alias ForgeCore.Job.Result

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "op-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    funded!(project)
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)

    ForgeTest.Config.put(
      :forge,
      Forge.Jobs,
      Keyword.put(original, :data_dir, tmp_dir("data"))
    )

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    member = member_fixture(project, :member)
    admin = member_fixture(project, :admin)
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, admin.id})
    [job] = Jobs.for_ticket(ticket.id)
    FakeWorker.assign(job, FakeWorker.connect())
    job = Jobs.get!(job.id)
    {:ok, _secret, row} = Tokens.issue_for_job(job, ticket, project)
    token = Grants.load(Forge.Repo.get!(Forge.Git.Token, row.id))

    %{project: project, ticket: ticket, job: job, token: token, member: member, admin: admin}
  end

  defp params(attrs \\ %{}) do
    Map.merge(
      %{reach: :project, projects: [], areas: Areas.build(%{}), git: :none, git_ticket_id: nil},
      attrs
    )
  end

  defp ended_run(job_id),
    do:
      Jobs.complete(job_id, %Result{
        status: :finished,
        outcome: :converged,
        harness: %{"usage" => 1_000, "cost_usd" => 0.01}
      })

  describe "request_access/2" do
    test "records the request and tells the machine to stop", ctx do
      assert {:ok, %Request{status: :open}} =
               Operator.request_access(ctx.token, %{"reason" => "I need more"})

      job_id = ctx.job.id
      assert_received {:cancel, ^job_id, :access_requested}
      assert Grants.open_request(ctx.job)
    end

    test "only a job's own token asks, and only a job that is running", ctx do
      {:ok, _secret, person} = Tokens.issue(ctx.project, name: "p", git: :reader, api: :write)
      assert {:error, {:forbidden, :job}} = Operator.request_access(person, %{"reason" => "x"})

      waiting = job_fixture(%{ticket: ctx.ticket, attempt: 2})
      {:ok, _secret, row} = Tokens.issue_for_job(waiting, ctx.ticket, ctx.project)
      pending = Grants.load(Forge.Repo.get!(Forge.Git.Token, row.id))

      assert {:error, :not_running} = Operator.request_access(pending, %{"reason" => "x"})
      assert Grants.open_request(waiting.id) == nil
    end
  end

  describe "parking" do
    # **The platform's rule, not the race**: the run's report arrives after the request was made.
    test "a run that ends with a request open leaves the job waiting for access, not done", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})

      assert {:ok, %{status: :waiting}} = ended_run(ctx.job.id)

      job = Jobs.get!(ctx.job.id)
      assert Jobs.waiting_on(job) == [:access]
      assert Grants.open_request(job).id == request.id
      assert "job.waiting_for_access" in Enum.map(Events.for_ticket(ctx.ticket.id), & &1.type)
      assert Tickets.get!(ctx.ticket.id).state == ctx.ticket.state
    end

    # **The path `request_access` really takes**: the platform cancels the run, and a cancelled run
    # reports itself hibernated, with the figures it had. It is parked as a result is — the session
    # to resume on, the turns and the spend recorded and the machine let go.
    test "a run stopped for its request keeps its session and its spend, and frees the machine",
         ctx do
      worker_id = Jobs.get!(ctx.job.id).worker_id
      assert Forge.Workers.get!(worker_id).status == :busy
      {:ok, _request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})

      harness = %{"usage" => 50_000, "turns" => 7, "session_id" => "sess-1", "cost_usd" => 0.2}
      report = %{"harness" => harness}

      assert {:ok, %{status: :waiting}} = Jobs.hibernate(ctx.job.id, nil, "cancelled", report)

      job = Jobs.get!(ctx.job.id)
      assert job.status == :waiting and Jobs.waiting_on(job) == [:access]
      assert job.harness_session_id == "sess-1" and job.turns == 7 and job.usage == 50_000
      assert Tickets.get!(ctx.ticket.id).usage == 50_000
      assert Forge.Jobs.Runs.total(job.id) == 50_000
      assert Forge.Workers.get!(worker_id).status == :idle
      assert "job.waiting_for_access" in Enum.map(Events.for_ticket(ctx.ticket.id), & &1.type)
    end

    # The park records the session the run uploaded, so the older snapshots go with it
    # (`docs/design/storage.md` § Retention and archiving).
    test "a run stopped for its request deletes the session snapshots older than the one it kept",
         ctx do
      older = Forge.Storage.Key.job(ctx.job.id, "session-older/1.jsonl")
      newest = Forge.Storage.Key.job(ctx.job.id, "session-newest/1.jsonl")
      {:ok, _info} = Forge.Storage.put(older, "older")
      {:ok, _info} = Forge.Storage.put(newest, "newest")
      {:ok, _request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})

      harness = %{"session_id" => "sess-1", "session_blob" => newest, "version" => "2.1.284"}

      assert {:ok, %{status: :waiting}} =
               Jobs.hibernate(ctx.job.id, nil, "cancelled", %{"harness" => harness})

      assert {:error, :not_found} = Forge.Storage.get(older)
      assert {:ok, "newest"} = Forge.Storage.get(newest)
    end

    # The run's branch moved under it (someone pushed), and then it asked: the kept work is the stop
    # (`docs/design/outside-work.md` § A job's push), not a park that names it nowhere.
    test "a request does not swallow the kept work of a branch that moved", ctx do
      {:ok, _request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      kept = String.duplicate("a", 40)

      assert {:ok, %{status: :finished}} =
               Jobs.hibernate(ctx.job.id, nil, "cancelled", %{"harness" => %{}}, kept)

      job = Jobs.get!(ctx.job.id)
      assert job.status == :finished and Jobs.waiting_on(job) == []
      assert Grants.open_request(job) == nil
    end

    test "a grant resumes it, told which request was decided", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)

      assert {:ok, %Grant{how: :changed}} =
               Operator.grant_access(Jobs.get!(ctx.job.id), ctx.member, params(%{git: :reader}))

      assert %{status: :pending} = Jobs.get!(ctx.job.id)

      resumed = Enum.find(Events.for_ticket(ctx.ticket.id), &(&1.type == "job.resumed"))
      assert resumed.payload["access"] == request.id
    end

    test "a refusal resumes it too, and the job holds what it did", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)

      assert {:ok, %Request{status: :refused, comment: "no"}} =
               Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "no")

      assert %{status: :pending} = Jobs.get!(ctx.job.id)
      assert Grants.in_force(ctx.job) == nil
    end

    # **Told to the first run that gets going, and to no other**: the decision is marked on the
    # request when its run is assigned (`Grants.mark_told/1`), whatever order the decision and the
    # earlier run's own report came in.
    test "the run that resumes is told how its request was decided, and only that run", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)

      assert {:ok, %Request{}} =
               Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "no, sorry")

      worker = FakeWorker.connect()
      resumed = FakeWorker.assign(Jobs.get!(ctx.job.id), worker)

      assert %{"decision" => "refused", "comment" => "no, sorry"} =
               resumed["spec"]["access_decision"]

      assert Forge.Repo.get!(Request, request.id).told_run_id
      assert Grants.decision_for_spec(Jobs.get!(ctx.job.id)) == nil
    end

    # **A run lost before it got going told nothing**: a machine that drops after the assignment
    # leaves a closed run between the decision and the one that finally runs, and a comparison of
    # times dropped the decision, comment and all. A mutation that marks without letting go
    # (`Grants.untell/2`) tells the second assignment nothing.
    test "a decision is told again to the run after one that was lost", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)

      assert {:ok, %Request{}} =
               Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "not now")

      lost = FakeWorker.assign(Jobs.get!(ctx.job.id), FakeWorker.connect())
      assert %{"decision" => "refused"} = lost["spec"]["access_decision"]
      assert Forge.Repo.get!(Request, request.id).told_run_id

      {:ok, _job} = Jobs.requeue(ctx.job.id, :worker_lost)
      assert Forge.Repo.get!(Request, request.id).told_run_id == nil

      again = FakeWorker.assign(Jobs.get!(ctx.job.id), FakeWorker.connect())

      assert %{"decision" => "refused", "comment" => "not now"} =
               again["spec"]["access_decision"]
    end

    # A run a usage limit stopped may never have read the decision it was handed: the next is told.
    test "a decision is told again to the run after one a usage limit stopped", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)
      {:ok, _} = Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "not now")

      assignment = FakeWorker.assign(Jobs.get!(ctx.job.id), FakeWorker.connect())
      assert Forge.Repo.get!(Request, request.id).told_run_id

      {:ok, _} = FakeWorker.finish(assignment, "rate_limited")
      assert Forge.Repo.get!(Request, request.id).told_run_id == nil
    end

    # **A decision that landed before the worker's `hibernated` report**: the job was still
    # running, so nothing resumed it, and the report that follows is the run's stop for its request
    # all the same. It keeps the session and the spend, goes back to the queue and is told.
    test "a request decided before the stop is reported still parks the run with its session",
         ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})

      assert {:ok, %Request{status: :refused}} =
               Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "no")

      assert %{status: :running} = Jobs.get!(ctx.job.id)
      worker_id = Jobs.get!(ctx.job.id).worker_id

      report = %{"harness" => %{"usage" => 50_000, "turns" => 7, "session_id" => "sess-1"}}
      assert {:ok, %{status: :pending}} = Jobs.hibernate(ctx.job.id, nil, "cancelled", report)

      job = Jobs.get!(ctx.job.id)
      assert job.harness_session_id == "sess-1" and job.turns == 7 and job.usage == 50_000
      assert Tickets.get!(ctx.ticket.id).usage == 50_000
      assert Forge.Workers.get!(worker_id).status == :idle

      resumed = FakeWorker.assign(job, FakeWorker.connect())
      assert %{"decision" => "refused", "comment" => "no"} = resumed["spec"]["access_decision"]
    end

    # The run that is running asked in *its* run: a request of an earlier run, decided and told,
    # does not make a later pause a stop for access.
    test "a pause of a run that did not ask is not a park for access", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _job} = ended_run(ctx.job.id)
      {:ok, _} = Operator.refuse_access(Jobs.get!(ctx.job.id), ctx.member, request.id, "no")
      FakeWorker.assign(Jobs.get!(ctx.job.id), FakeWorker.connect())

      report = %{"harness" => %{"usage" => 10, "session_id" => "sess-2"}}
      assert {:ok, %{status: :pending}} = Jobs.hibernate(ctx.job.id, nil, "cancelled", report)

      events = Enum.map(Events.for_ticket(ctx.ticket.id), & &1.type)
      assert "job.hibernated" in events
    end

    test "a decision nobody asked for does not resume a job that waits on nothing", ctx do
      assert {:ok, _grant} = Operator.grant_access(ctx.job, ctx.member, params())
      assert %{status: :running} = Jobs.get!(ctx.job.id)
    end

    test "cancelling the ticket closes the request, so nothing is left to decide", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "I need more"})
      {:ok, _cancelled} = Engine.cancel(Tickets.get!(ctx.ticket.id), ctx.admin.id)

      assert Forge.Repo.get!(Request, request.id).status == :replaced
    end
  end

  describe "who may decide" do
    test "a member grants, refuses and withdraws; someone outside the project does none", ctx do
      {:ok, request} = Operator.request_access(ctx.token, %{"reason" => "x"})
      outsider = Forge.AccountsFixtures.user_fixture()

      assert {:error, _} = Operator.grant_access(ctx.job, outsider, params())
      assert {:error, _} = Operator.refuse_access(ctx.job, outsider, request.id, nil)
      assert Grants.open_request(ctx.job).id == request.id
      assert Forge.Repo.aggregate(Grant, :count) == 0

      assert {:ok, _} = Operator.grant_access(ctx.job, ctx.member, params())
      assert {:error, _} = Operator.withdraw_access(ctx.job, outsider)
      assert Grants.in_force(ctx.job)
    end

    # The granter or a project admin: a third member is neither.
    test "a grant is withdrawn by its granter or an admin, and by no other member", ctx do
      third = member_fixture(ctx.project, :member)

      {:ok, _} = Operator.grant_access(ctx.job, ctx.member, params())
      assert {:error, _} = Operator.withdraw_access(ctx.job, third)
      assert Grants.in_force(ctx.job)

      assert {:ok, %Grant{}} = Operator.withdraw_access(ctx.job, ctx.admin)
      assert Grants.in_force(ctx.job) == nil

      {:ok, _} = Operator.grant_access(ctx.job, ctx.member, params())
      assert {:ok, %Grant{}} = Operator.withdraw_access(ctx.job, ctx.member)
    end

    # The grant outlives the granter's seat in the project, in the projects it still reaches, so the
    # person who lent it can take it back; a stranger to the project still cannot.
    test "a granter who has left the job's project can still withdraw what they lent", ctx do
      {:ok, _} = Operator.grant_access(ctx.job, ctx.member, params())

      Forge.Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^ctx.project.id and m.user_id == ^ctx.member.id
      )

      outsider = Forge.AccountsFixtures.user_fixture()
      assert {:error, _} = Operator.withdraw_access(ctx.job, outsider)
      assert Grants.in_force(ctx.job)

      assert {:ok, %Grant{}} = Operator.withdraw_access(ctx.job, ctx.member)
      assert Grants.in_force(ctx.job) == nil
    end

    test "withdrawing when nothing is in force is not_found", ctx do
      assert {:error, :not_found} = Operator.withdraw_access(ctx.job, ctx.admin)
    end

    test "a grant is recorded as the granter's, and the grant event is the person's", ctx do
      {:ok, _} = Operator.grant_access(ctx.job, ctx.member, params())

      event = Enum.find(Events.for_ticket(ctx.ticket.id), &(&1.type == "access.granted"))
      assert event.actor == %{"kind" => "user", "id" => ctx.member.id}
    end
  end
end
