defmodule Forge.FineGrainedTokensMigrationTest do
  @moduledoc """
  What `FineGrainedTokens` does to a node that is already running (`docs/design/tokens.md`
  § Existing tokens, converted): a project token's API access becomes areas, every user token
  becomes a person's token reaching every project and writing every area, with the same secret, and
  `down` goes back. Checked against a database rolled back to before it, filled the way an old
  node's would be, and migrated forward — the pattern `Forge.JobTimeoutsMigrationTest` set, with the
  same reason for running outside the sandbox (`Forge.Migrations`).

  **Why end to end.** A real migration run against a database of its own, which the SQL sandbox
  cannot give it.
  """

  use ForgeTest.Case, tier: :e2e

  # Each test migrates a database of its own, one migration run at a time in the VM
  # (`Forge.Migrations`), so a gate on a busy machine queues them well past the default minute.
  @moduletag timeout: Forge.Migrations.timeout()

  import Ecto.Query, only: [from: 2]

  alias Forge.Git.{Token, Tokens}
  alias Forge.{Migrations, Repo}

  @version 20_261_202_100_000

  @read %{
    "tickets" => "read",
    "documents" => "read",
    "pages" => "read",
    "builds" => "read",
    "milestones" => "read",
    "schedules" => "read"
  }

  @write Map.new(
           ~w(tickets decisions documents pages builds milestones schedules),
           &{&1, "write"}
         )

  setup do
    Migrations.own_database()
    Migrations.back_to(@version)
    :ok
  end

  defp dump(id), do: Ecto.UUID.dump!(id)

  defp q(sql, params \\ []), do: Repo.query!(sql, params)

  defp id!(sql, params) do
    id = Ecto.UUID.generate()
    q(sql, [dump(id) | params])
    id
  end

  defp user do
    id!(
      "INSERT INTO users (id, email, approved_at, inserted_at, updated_at) " <>
        "VALUES ($1, $2, NOW(), NOW(), NOW())",
      ["u#{System.unique_integer([:positive])}@example.com"]
    )
  end

  defp project do
    id!(
      "INSERT INTO projects (id, name, repo_path, inserted_at, updated_at) " <>
        "VALUES ($1, $2, '/nowhere.git', NOW(), NOW())",
      ["p#{System.unique_integer([:positive])}"]
    )
  end

  defp ticket(project) do
    id!(
      "INSERT INTO tickets (id, project_id, number, title, base_commit, branch, workflow, " <>
        "workflow_commit, state, status, inserted_at, updated_at) " <>
        "VALUES ($1, $2, $3, 't', 'abc', 'ticket/1', '{}', 'abc', 'implementing', 'active', " <>
        "NOW(), NOW())",
      [dump(project), System.unique_integer([:positive])]
    )
  end

  defp job(project, ticket) do
    id!(
      "INSERT INTO jobs (id, project_id, ticket_id, kind, state, attempt, spec, status, " <>
        "outcome, exhausted, inserted_at, updated_at) VALUES ($1, $2, $3, 'workflow', " <>
        "'implementing', 1, '{}', 'finished', 'budget_exhausted', 'turns', NOW(), NOW())",
      [dump(project), dump(ticket)]
    )
  end

  defp hash(secret), do: :crypto.hash(:sha256, secret)

  # A project token as the old schema held it.
  defp project_token(project, secret, name, git, api, issuer \\ nil) do
    id!(
      "INSERT INTO git_tokens (id, token_hash, project_id, name, git_access, api_access, " <>
        "issued_by_id, expires_at, inserted_at) " <>
        "VALUES ($1, $2, $3, $4, $5, $6, $7, NOW() + interval '30 days', NOW())",
      [hash(secret), dump(project), name, git, api, issuer && dump(issuer)]
    )
  end

  defp job_token(project, ticket, job, secret) do
    id!(
      "INSERT INTO git_tokens (id, token_hash, project_id, ticket_id, job_id, git_access, " <>
        "api_access, expires_at, inserted_at) " <>
        "VALUES ($1, $2, $3, $4, $5, 'reader', 'none', NOW() + interval '1 hour', NOW())",
      [hash(secret), dump(project), dump(ticket), dump(job)]
    )
  end

  defp user_token(user, secret, context, name) do
    id!(
      "INSERT INTO users_tokens (id, user_id, token, context, sent_to, inserted_at) " <>
        "VALUES ($1, $2, $3, $4, $5, NOW())",
      [dump(user), hash(secret), context, name]
    )
  end

  defp row(secret) do
    %{rows: [row], columns: columns} =
      q(
        "SELECT owner_id, project_id, reach, areas, register_projects, name, git_access, " <>
          "expires_at, issued_by_id, job_id FROM git_tokens WHERE token_hash = $1",
        [hash(secret)]
      )

    columns |> Enum.zip(row) |> Map.new()
  end

  defp count(sql, params \\ []) do
    %{rows: [[n]]} = q(sql, params)
    n
  end

  defp migrate!(ctx) do
    Migrations.up_to(@version)
    ctx
  end

  setup do
    user = user()
    admin = user()
    project = project()
    ticket = ticket(project)
    job = job(project, ticket)

    project_token(project, "read-secret", "reader", "reader", "read", admin)
    project_token(project, "write-secret", "writer", "developer", "write")
    project_token(project, "none-secret", "git-only", "admin", "none")
    job_token(project, ticket, job, "job-secret")
    user_token(user, "user-secret", "api", "laptop")
    user_token(user, "session-secret", "session", nil)

    %{user: user, admin: admin, project: project}
  end

  test "a project token's API access becomes areas, and its git, name, issuer and expiry stay",
       ctx do
    migrate!(ctx)

    read = row("read-secret")
    assert read["areas"] == @read
    assert read["reach"] == "project"
    assert read["owner_id"] == nil

    assert {read["project_id"], read["git_access"], read["name"]} ==
             {dump(ctx.project), "reader", "reader"}

    assert read["issued_by_id"] == dump(ctx.admin)
    assert read["expires_at"]
    refute read["register_projects"]

    write = row("write-secret")
    assert write["areas"] == @write
    assert write["git_access"] == "developer"
    assert write["name"] == "writer"

    none = row("none-secret")
    assert none["areas"] == %{}
    assert none["git_access"] == "admin"
  end

  test "a job's token is untouched: no owner, no area, an expiry", ctx do
    migrate!(ctx)

    job = row("job-secret")
    assert job["areas"] == %{}
    assert job["owner_id"] == nil
    assert job["job_id"]
    assert job["expires_at"]
    assert job["reach"] == "project"
  end

  test "a user token becomes the person's, reaching every project and writing every area, with " <>
         "the same secret and no expiry",
       ctx do
    migrate!(ctx)

    converted = row("user-secret")
    assert converted["owner_id"] == dump(ctx.user)
    assert converted["project_id"] == nil
    assert converted["reach"] == "every_project"
    assert converted["areas"] == @write
    assert converted["register_projects"]
    assert converted["git_access"] == "none"
    assert converted["name"] == "laptop"
    assert converted["expires_at"] == nil
    assert converted["issued_by_id"] == nil

    # The api rows are gone and the session is not touched.
    assert count("SELECT count(*) FROM users_tokens WHERE context = 'api'") == 0
    assert count("SELECT count(*) FROM users_tokens WHERE context = 'session'") == 1
  end

  test "the converted token is found by the secret it always had, live and with its areas", ctx do
    migrate!(ctx)

    token = Repo.one(from t in Token, where: t.token_hash == ^hash("user-secret"))
    assert token.owner_id == ctx.user
    assert token.areas.decisions == :write
    assert token.areas.tickets == :write
    assert token.reach == :every_project
    assert token.register_projects
    assert Tokens.live?(token, DateTime.add(DateTime.utc_now(), 5 * 365 * 86_400))

    old = Repo.one(from t in Token, where: t.token_hash == ^hash("read-secret"))
    assert old.areas.tickets == :read
    assert old.areas.decisions == :none
    assert Tokens.live?(old, DateTime.utc_now())
  end

  test "the column api_access is gone and a token that is both a person's and a project's is " <>
         "refused by the database",
       ctx do
    migrate!(ctx)

    assert count(
             "SELECT count(*) FROM information_schema.columns " <>
               "WHERE table_name = 'git_tokens' AND column_name = 'api_access'"
           ) == 0

    assert_raise Postgrex.Error, ~r/git_tokens_one_owner/, fn ->
      q(
        "INSERT INTO git_tokens (id, token_hash, project_id, owner_id, git_access, expires_at, " <>
          "inserted_at) VALUES ($1, $2, $3, $4, 'reader', NOW(), NOW())",
        [dump(Ecto.UUID.generate()), hash("two"), dump(ctx.project), dump(ctx.user)]
      )
    end
  end

  test "down goes back: a project token's areas become the nearest API access and a user " <>
         "token its row again",
       ctx do
    migrate!(ctx)
    Migrations.back_to(@version)

    access = fn secret ->
      %{rows: [[value]]} =
        q("SELECT api_access FROM git_tokens WHERE token_hash = $1", [hash(secret)])

      value
    end

    assert access.("read-secret") == "read"
    assert access.("write-secret") == "write"
    assert access.("none-secret") == "none"
    assert access.("job-secret") == "none"

    assert %{rows: [[name, context]]} =
             q("SELECT sent_to, context FROM users_tokens WHERE token = $1", [hash("user-secret")])

    assert {name, context} == {"laptop", "api"}

    assert count("SELECT count(*) FROM git_tokens WHERE token_hash = $1", [hash("user-secret")]) ==
             0

    assert count("SELECT count(*) FROM users_tokens WHERE context = 'session'") == 1
  end

  # What a user token could not say is not copied back as one: a copy would write everything its
  # owner can, and for ever.
  test "down never turns a narrower, expiring or revoked token into a full user token", ctx do
    migrate!(ctx)

    write = %{
      "tickets" => "write",
      "decisions" => "write",
      "documents" => "write",
      "pages" => "write",
      "builds" => "write",
      "milestones" => "write",
      "schedules" => "write"
    }

    owner_token = fn secret, areas, expires, revoked ->
      q(
        "INSERT INTO git_tokens (id, token_hash, owner_id, reach, areas, name, git_access, " <>
          "expires_at, revoked_at, inserted_at) VALUES ($1, $2, $3, 'every_project', $4, $5, " <>
          "'reader', #{expires}, #{revoked}, NOW())",
        [dump(Ecto.UUID.generate()), hash(secret), dump(ctx.user), areas, secret]
      )
    end

    owner_token.("full-forever", write, "NULL", "NULL")
    owner_token.("read-only", Map.new(write, fn {k, _} -> {k, "read"} end), "NULL", "NULL")
    owner_token.("seven-days", write, "NOW() + interval '7 days'", "NULL")
    owner_token.("expired", write, "NOW() - interval '1 day'", "NULL")
    owner_token.("revoked", write, "NULL", "NOW()")
    owner_token.("git-only", %{}, "NULL", "NULL")

    Migrations.back_to(@version)

    back = fn secret ->
      count("SELECT count(*) FROM users_tokens WHERE token = $1", [hash(secret)])
    end

    assert back.("full-forever") == 1

    for secret <- ~w(read-only seven-days expired revoked git-only) do
      assert back.(secret) == 0, secret
    end
  end
end
