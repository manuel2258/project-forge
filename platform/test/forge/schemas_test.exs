defmodule Forge.SchemasTest do
  use Forge.DataCase, tier: :integration

  @document_path Path.expand("../../../core/test/fixtures/document_example.md", __DIR__)
  @external_resource @document_path
  @document_example File.read!(@document_path)

  import Forge.ForgeFixtures

  alias Forge.Artifacts.{Answer, Approval, Question, Version}
  alias Forge.Jobs.Job
  alias Forge.Tickets.Ticket

  describe "tickets" do
    test "are unique per project and number" do
      ticket = ticket_fixture()

      assert {:error, changeset} =
               Repo.insert(
                 Ticket.admit_changeset(%Ticket{}, %{
                   project_id: ticket.project_id,
                   number: ticket.number,
                   title: "dup",
                   base_commit: "b",
                   branch: "ticket/x",
                   workflow: %{},
                   workflow_commit: "b",
                   state: "refining"
                 })
               )

      assert %{project_id: ["has already been taken"]} = errors_on(changeset)
    end

    test "default to active with zero usage" do
      ticket = ticket_fixture()
      assert ticket.status == :active
      assert ticket.usage == 0
    end
  end

  describe "jobs" do
    test "are unique per ticket, state and attempt" do
      job = job_fixture()

      changeset =
        Job.create_changeset(%Job{}, %{
          ticket_id: job.ticket_id,
          project_id: job.project_id,
          state: job.state,
          attempt: 1,
          spec: %{},
          memory_max: Forge.Jobs.default_resources().memory,
          cores: Forge.Jobs.default_resources().cores
        })

      assert {:error, changeset} = Repo.insert(changeset)
      assert %{ticket_id: ["has already been taken"]} = errors_on(changeset)
    end

    # The last refusal on the platform's side, under every caller — the grammar and the forms are
    # only the first. Both sides of the minimum, for every kind a row can be.
    test "carry no memory ceiling below the minimum" do
      job = job_fixture()

      attrs = fn memory ->
        %{
          ticket_id: job.ticket_id,
          project_id: job.project_id,
          state: "another",
          attempt: 1,
          spec: %{},
          memory_max: memory,
          cores: 1
        }
      end

      for memory <- [2, 536_870_911] do
        assert %{memory_max: ["must be at least 512MiB, the least a job can run in"]} =
                 errors_on(Job.create_changeset(%Job{}, attrs.(memory)))
      end

      assert {:ok, %Job{memory_max: 536_870_912}} =
               Repo.insert(Job.create_changeset(%Job{}, attrs.(536_870_912)))
    end

    test "carry an outcome exactly when finished" do
      job = job_fixture()

      assert %{outcome: ["is required once finished"]} =
               errors_on(Job.progress_changeset(job, %{status: :finished}))

      assert %{outcome: ["only a finished job has an outcome"]} =
               errors_on(Job.progress_changeset(job, %{status: :running, outcome: :converged}))

      assert {:ok, %Job{outcome: :converged}} =
               Repo.update(Job.progress_changeset(job, %{status: :finished, outcome: :converged}))
    end

    # A ceiling is what `budget_exhausted` ran out of, so no other outcome may carry one: a
    # converged job saying it ran out of turns would be a row that lies
    # (`docs/design/capacity.md` § Four exhaustions, three treatments). The other direction is
    # deliberately allowed — a worker too old to send one reports none, and refusing its result
    # would lose the whole run over a word.
    test "only a budget_exhausted job names the ceiling it ran out of" do
      job = job_fixture()

      assert %{exhausted: ["only a budget_exhausted job ran out of a ceiling"]} =
               errors_on(
                 Job.progress_changeset(job, %{
                   status: :finished,
                   outcome: :converged,
                   exhausted: :turns
                 })
               )

      assert {:ok, %Job{exhausted: :tokens}} =
               Repo.update(
                 Job.progress_changeset(job, %{
                   status: :finished,
                   outcome: :budget_exhausted,
                   exhausted: :tokens
                 })
               )

      assert {:ok, %Job{exhausted: nil}} =
               Repo.update(
                 Job.progress_changeset(job_fixture(), %{
                   status: :finished,
                   outcome: :budget_exhausted
                 })
               )
    end

    test "the spec is not castable after creation" do
      job = job_fixture()
      changeset = Job.progress_changeset(job, %{status: :running, spec: %{"prompt" => "other"}})
      refute Map.has_key?(changeset.changes, :spec)
    end
  end

  describe "artifact versions" do
    test "require an author of a known kind and content or a blob, not both" do
      base = %{artifact_id: Ecto.UUID.generate(), version: 1, content_hash: "h"}

      assert %{author: [_]} =
               errors_on(
                 Version.changeset(%Version{}, Map.put(base, :author, %{"kind" => "elf"}))
               )

      author = %{"kind" => "user", "id" => Ecto.UUID.generate()}

      assert %{content: ["either content or blob_uri is required"]} =
               errors_on(Version.changeset(%Version{}, Map.put(base, :author, author)))

      both =
        base |> Map.put(:author, author) |> Map.put(:content, "x") |> Map.put(:blob_uri, "s3://x")

      assert %{content: ["content and blob_uri are exclusive"]} =
               errors_on(Version.changeset(%Version{}, both))
    end

    test "are unique per artifact and version" do
      version = version_fixture()
      artifact = Repo.get!(Forge.Artifacts.Artifact, version.artifact_id)

      assert_raise Ecto.InvalidChangesetError, fn ->
        version_fixture(%{artifact: artifact, version: 1})
      end

      assert %Version{version: 2} = version_fixture(%{artifact: artifact, version: 2})
    end

    test "can never be updated or deleted" do
      version = version_fixture()

      assert_raise Postgrex.Error, ~r/artifact_versions is append-only/, fn ->
        Repo.update!(Ecto.Changeset.change(version, content: "tampered"))
      end

      assert_raise Postgrex.Error, ~r/artifact_versions is append-only/, fn ->
        Repo.delete!(version)
      end
    end
  end

  describe "questions, answers and approvals" do
    test "a question maps from the core struct and is unique per version and key" do
      version = version_fixture()

      {:ok, document} =
        ForgeCore.Document.parse(@document_example)

      [core_question | _] = document.questions

      attrs = Question.attrs_from_core(core_question, version.id)

      assert {:ok, %Question{id: id, key: "storage-backend", line: 9}} =
               Repo.insert(Question.changeset(%Question{}, attrs))

      # Read back rather than taken from the insert, so what is asserted is what was stored.
      assert [
               %{label: "Local file", detail: "Simple, but another thing to back up."} = file,
               %{label: "SQLite database", detail: "The scores already live there."} = sqlite
             ] = Repo.get!(Question, id).options

      refute file.recommended
      assert sqlite.recommended

      assert {:error, changeset} = Repo.insert(Question.changeset(%Question{}, attrs))
      assert %{artifact_version_id: ["has already been taken"]} = errors_on(changeset)
    end

    test "an answer needs a choice or text" do
      assert %{choice: ["either a choice or free text is required"]} =
               errors_on(
                 Answer.changeset(%Answer{}, %{
                   question_id: "q",
                   user_id: "u",
                   artifact_version_id: "v"
                 })
               )
    end

    test "an approval names its transition" do
      assert %{transition: [_]} =
               errors_on(
                 Approval.changeset(%Approval{}, %{
                   artifact_version_id: "v",
                   user_id: "u",
                   decision: :approved,
                   transition: %{"from" => "a"}
                 })
               )
    end
  end
end
