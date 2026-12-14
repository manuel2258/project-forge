defmodule Forge.RepositoryBytesTest do
  @moduledoc """
  Bytes read out of a repository that are not text — a Latin-1 file in a ticket's diff, a NUL, a
  state's prompt in Latin-1 — reach a job's spec as text and do not roll back the move into its
  state (`ForgeCore.Document.printable/1`; ticket 112). The spec is JSON in a jsonb column: JSON
  refuses a byte that is not UTF-8 and Postgres refuses a NUL, and each refusal used to leave the
  ticket where it was. The diff is no longer stored (ticket 114) but taken when the job is handed
  out, and that is where it is made text and read here.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.MergeFixtures, only: [latest_payload: 2]
  import Forge.GitFixtures

  alias Forge.{Engine, FakeWorker, Jobs, Operator, Tickets}
  alias ForgeCore.Document

  @workflow """
  version: 1
  initial: refining
  states:
    refining:
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md, changeset]
      budget: { turns: 20, tokens: 100k }
    checking:
      prompt: agents/check.md
      inputs: [changeset]
      produces: [report.md]
      budget: { turns: 20, tokens: 100k }
    review_ready: {}
  transitions:
    - { from: refining, to: checking }
    - { from: checking, to: review_ready }
    - { from: review_ready, to: checking }
  limits:
    ticket_tokens: 5M
  """

  defp setup_project(files) do
    files =
      files
      |> Map.put(".forge/workflow.yml", @workflow)
      |> Map.put_new(".forge/agents/check.md", "Check it.\n")

    repo = seeded_repo(files)

    {:ok, project} =
      register_owned!(%{name: "bytes-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Legacy"}, {:user, user.id})
    %{project: project, user: user, ticket: ticket, worker: FakeWorker.connect()}
  end

  defp pending(ticket), do: Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))

  defp refine(ticket, worker) do
    [job] = pending(ticket)
    {:ok, _job} = FakeWorker.run(job, worker, "success", doc: "refinement.md")
  end

  defp checking_job(ticket) do
    assert %{state: "checking"} = Tickets.get!(ticket.id)
    assert [job] = Enum.filter(pending(ticket), &(&1.state == "checking"))
    job
  end

  # The diff is not stored (ticket 114): it is taken, and made text, when the job is handed out.
  defp changeset(job) do
    ticket = Tickets.get!(job.ticket_id)
    project = Forge.Projects.get!(job.project_id)
    inputs = Jobs.assignment(job, ticket, project, "token")["spec"]["inputs"]
    Enum.find(inputs, &(&1["name"] == "changeset"))["content"]
  end

  describe "a Latin-1 file in the ticket's diff" do
    setup do: setup_project(%{})

    test "does not stop the automatic move into a state that reads the changeset", ctx do
      %{ticket: ticket, project: project, worker: worker} = ctx
      commit_file_on_branch(project, ticket.branch, "legacy.vb", "' Pr\xFCfung")

      refine(ticket, worker)

      diff = changeset(checking_job(ticket))
      assert String.valid?(diff)
      assert diff =~ "+' Pr�fung"
      assert Document.text?(diff)
    end

    test "does not stop a person's move either", ctx do
      %{ticket: ticket, project: project, user: user, worker: worker} = ctx
      refine(ticket, worker)
      [job] = pending(ticket)
      {:ok, _job} = FakeWorker.run(job, worker, "success", doc: "report.md")
      assert %{state: "review_ready"} = ticket = Tickets.get!(ticket.id)

      commit_file_on_branch(project, ticket.branch, "legacy.vb", "' Pr\xFCfung")
      assert {:ok, %{state: "checking"}} = Engine.choose(ticket, user.id, "checking")

      assert changeset(checking_job(ticket)) =~ "+' Pr�fung"
    end

    test "text that is already UTF-8 is the diff exactly as git wrote it", ctx do
      %{ticket: ticket, project: project, worker: worker} = ctx
      commit_file_on_branch(project, ticket.branch, "ok.txt", "Prüfung")
      refine(ticket, worker)

      repo = Forge.Projects.repo_path(project)
      {:ok, head} = Forge.Git.resolve(repo, ticket.branch)
      {:ok, raw} = Forge.Git.diff(repo, Tickets.get!(ticket.id).base_commit, head)

      assert changeset(checking_job(ticket)) == raw
      assert raw =~ "+Prüfung"
    end
  end

  describe "a NUL in the diff" do
    setup do: setup_project(%{"long.txt" => String.duplicate("a", 8100) <> "\nnul\0here\n"})

    test "is shown as U+FFFD, which jsonb would have refused", ctx do
      %{ticket: ticket, project: project, worker: worker} = ctx

      # A NUL past git's first 8000 bytes does not make the diff binary, and sits in a context line.
      long = String.duplicate("a", 8100) <> "\nnul\0here\nmore"
      commit_file_on_branch(project, ticket.branch, "long.txt", long)
      refine(ticket, worker)

      diff = changeset(checking_job(ticket))
      assert Document.text?(diff)
      assert diff =~ "nul�here"
    end
  end

  describe "a state's prompt that is not text" do
    setup do: setup_project(%{".forge/agents/check.md" => "Pr\xFCfe es.\n"})

    test "is spoken with U+FFFD in place of the bad byte", ctx do
      %{ticket: ticket, worker: worker} = ctx
      refine(ticket, worker)
      assert Jobs.spec(checking_job(ticket)).prompt == "Pr�fe es.\n"
    end
  end

  describe "a state's prompt with a NUL in it" do
    setup do: setup_project(%{".forge/agents/check.md" => "Check\0 it.\n"})

    test "is spoken with U+FFFD in place of the NUL", ctx do
      %{ticket: ticket, worker: worker} = ctx
      refine(ticket, worker)
      assert Jobs.spec(checking_job(ticket)).prompt == "Check� it.\n"
    end
  end

  describe "a commit whose subject and author are not UTF-8" do
    setup do: setup_project(%{})

    test "is handed back with its subject as text", ctx do
      %{ticket: ticket, user: user, project: project} = ctx
      {:ok, taken} = Operator.take_over(ticket, user)
      repo = Forge.Projects.repo_path(project)
      sha = raw_commit_to(repo, ticket.branch, "Pr\xFCfung roh", "M\xFCller")

      assert {:ok, _back} = Operator.hand_back(taken, user, note: "by hand")

      assert %{"commits" => %{"list" => [%{"sha" => ^sha, "subject" => "Pr\uFFFDfung roh"}]}} =
               latest_payload(ticket, "ticket.handed_back")

      assert [%{"commits" => [%{"sha" => ^sha, "subject" => "Pr\uFFFDfung roh"}]}] =
               Jobs.outside_of(ticket.id)
    end

    test "is told to a branch-moved stick as text", ctx do
      %{ticket: ticket, project: project, worker: worker} = ctx
      repo = Forge.Projects.repo_path(project)
      [job] = pending(ticket)
      assignment = FakeWorker.assign(job, worker)
      {:ok, lease} = Forge.Git.resolve(repo, "refs/heads/" <> ticket.branch)
      arrived = raw_commit_to(repo, ticket.branch, "Pr\xFCfung roh", "M\xFCller")

      FakeWorker.put_transcript(assignment)
      result = FakeWorker.result(assignment, "success", doc: "refinement.md")
      moved = %{"lease" => lease, "kept" => lease, "remote" => arrived, "outcome" => "done"}
      {:ok, _job} = Jobs.complete(job.id, %{result | branch_moved: moved})

      stop = Engine.branch_moved_stop(Tickets.get!(ticket.id))
      assert [%{"sha" => ^arrived, "subject" => "Pr\uFFFDfung roh"}] = stop["arrived"]
    end
  end
end
