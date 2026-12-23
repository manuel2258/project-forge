defmodule Forge.StripChangesetDiffsMigrationTest do
  @moduledoc """
  What `StripChangesetDiffs` does to a node that is already running (`docs/design/job-prompt.md`
  § The ticket's base): every stored `changeset` input loses its diff and gains the base its job was
  made from — read from the events, since an update step has moved the ticket's own — and nothing
  else in a spec moves. Checked against a database rolled back to before it, filled the way an old
  node's would be, and migrated forward (the pattern `Forge.JobTimeoutsMigrationTest` set).

  **Why end to end.** A real migration run against a database of its own, which the SQL sandbox
  cannot give it.
  """

  use ForgeTest.Case, tier: :e2e

  @moduletag timeout: Forge.Migrations.timeout()

  alias Forge.{Migrations, Repo}

  @version 20_261_213_100_000

  setup do
    Migrations.own_database()
    Migrations.back_to(@version)
    :ok
  end

  defp dump(id), do: Ecto.UUID.dump!(id)

  defp insert!(sql, params), do: Repo.query!(sql, params)

  defp project do
    id = Ecto.UUID.generate()

    insert!(
      "INSERT INTO projects (id, name, repo_path, inserted_at, updated_at) " <>
        "VALUES ($1, $2, '/nowhere.git', NOW(), NOW())",
      [dump(id), "p#{System.unique_integer([:positive])}"]
    )

    id
  end

  # `base` is the ticket's base *now*, after whatever moves a test records.
  defp ticket(project, base) do
    id = Ecto.UUID.generate()

    insert!(
      "INSERT INTO tickets (id, project_id, number, title, base_commit, branch, workflow, " <>
        "workflow_commit, state, status, inserted_at, updated_at) " <>
        "VALUES ($1, $2, $3, 't', $4, 'ticket/1', '{}', 'abc', 'implementing', 'stuck', " <>
        "NOW(), NOW())",
      [dump(id), dump(project), System.unique_integer([:positive]), base]
    )

    id
  end

  defp event(ticket, job, type, payload) do
    insert!(
      "INSERT INTO events (ticket_id, job_id, actor, type, payload, inserted_at) " <>
        "VALUES ($1, $2, '{\"kind\":\"system\"}', $3, $4, NOW())",
      [dump(ticket), job && dump(job), type, payload]
    )
  end

  defp job(project, ticket, spec) do
    id = Ecto.UUID.generate()
    attempt = System.unique_integer([:positive])

    insert!(
      "INSERT INTO jobs (id, project_id, ticket_id, kind, state, attempt, spec, status, " <>
        "inserted_at, updated_at) VALUES ($1, $2, $3, 'workflow', 'reviewing', $5, $4, " <>
        "'finished', NOW(), NOW())",
      [dump(id), dump(project), dump(ticket), spec, attempt]
    )

    event(ticket, id, "job.created", %{})
    id
  end

  defp spec do
    %{
      "state" => "reviewing",
      "prompt" => "Review.",
      "inputs" => [
        %{"name" => "ticket", "version" => 1, "content" => "Scores vanish."},
        %{"name" => "changeset", "version" => "headsha", "content" => "diff --git a/x b/x\n"},
        %{"name" => "plan.md", "version" => 3, "content" => "Plan."}
      ]
    }
  end

  defp stored(job) do
    %{rows: [[spec]]} = Repo.query!("SELECT spec FROM jobs WHERE id = $1", [dump(job)])
    spec
  end

  defp changeset(spec), do: Enum.find(spec["inputs"], &(&1["name"] == "changeset"))

  defp moved(ticket, from, to),
    do: event(ticket, nil, "ticket.base_moved", %{"from" => from, "to" => to})

  test "a job made before a move keeps the base the move left, and the diff goes" do
    project = project()
    ticket = ticket(project, "third")

    # Three moves are recorded: first -> second before the job, second -> third after it.
    moved(ticket, "first", "second")
    job = job(project, ticket, spec())
    moved(ticket, "second", "third")

    Migrations.up_to(@version)

    spec = stored(job)
    assert %{"base" => "second", "version" => "headsha"} = changeset = changeset(spec)
    refute Map.has_key?(changeset, "content")

    # Nothing else in the spec moved, in the same order.
    assert Enum.map(spec["inputs"], & &1["name"]) == ["ticket", "changeset", "plan.md"]
    assert Enum.at(spec["inputs"], 0)["content"] == "Scores vanish."
    assert Enum.at(spec["inputs"], 2)["content"] == "Plan."
    assert spec["prompt"] == "Review."
  end

  test "a job made before every move was made on the first move's from" do
    project = project()
    ticket = ticket(project, "second")
    job = job(project, ticket, spec())
    moved(ticket, "first", "second")

    Migrations.up_to(@version)

    assert changeset(stored(job))["base"] == "first"
  end

  test "a ticket whose base never moved gives the base it has" do
    project = project()
    ticket = ticket(project, "only")
    job = job(project, ticket, spec())

    Migrations.up_to(@version)

    assert changeset(stored(job))["base"] == "only"
  end

  test "a spec with no changeset input is left as it was" do
    project = project()
    ticket = ticket(project, "only")

    plain = %{
      "state" => "x",
      "inputs" => [%{"name" => "ticket", "version" => 1, "content" => "T"}]
    }

    job = job(project, ticket, plain)
    empty = job(project, ticket, %{"state" => "x", "inputs" => []})

    Migrations.up_to(@version)

    assert stored(job) == plain
    assert stored(empty) == %{"state" => "x", "inputs" => []}
  end
end
