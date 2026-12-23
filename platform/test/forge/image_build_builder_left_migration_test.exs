defmodule Forge.ImageBuildBuilderLeftMigrationTest do
  @moduledoc """
  What `ImageBuildBuilderLeft` does to a node that is already running (ticket 93): every build that
  ended `abandoned` or `failed` is marked as having a builder not known to be gone, so that the
  builders such an end left are asked for once after the deploy, and a build that is running or was
  built is not. Checked against a database rolled back to before it and migrated forward, as
  `Forge.JobTimeoutsMigrationTest` does, and for the same reason outside the sandbox
  (`Forge.Migrations`).

  **Why end to end.** A real migration run against a database of its own, which the SQL sandbox
  cannot give it.
  """

  use ForgeTest.Case, tier: :e2e

  # Each test migrates a database of its own, one migration run at a time in the VM
  # (`Forge.Migrations`), so a gate on a busy machine queues them well past the default minute.
  @moduletag timeout: Forge.Migrations.timeout()

  alias Forge.{Migrations, Repo}

  @version 20_261_201_100_000

  setup do
    Migrations.own_database()
    Migrations.back_to(@version)
    :ok
  end

  defp dump(id), do: Ecto.UUID.dump!(id)

  defp credential do
    user = Ecto.UUID.generate()

    Repo.query!(
      "INSERT INTO users (id, email, approved_at, inserted_at, updated_at) " <>
        "VALUES ($1, $2, NOW(), NOW(), NOW())",
      [dump(user), "u#{System.unique_integer([:positive])}@example.com"]
    )

    id = Ecto.UUID.generate()

    Repo.query!(
      "INSERT INTO provider_credentials (id, user_id, name, provider, secret, inserted_at, " <>
        "updated_at) VALUES ($1, $2, 'c', 'hetzner', 'sealed', NOW(), NOW())",
      [dump(id), dump(user)]
    )

    id
  end

  defp build(credential, status, finished) do
    id = Ecto.UUID.generate()

    Repo.query!(
      "INSERT INTO worker_image_builds (id, provider_credential_id, build, status, started_at, " <>
        "finished_at, inserted_at, updated_at) VALUES ($1, $2, $3, $4, NOW(), $5, NOW(), NOW())",
      [dump(id), dump(credential), "b#{System.unique_integer([:positive])}", status, finished]
    )

    id
  end

  defp left(id) do
    %{rows: [[value]]} =
      Repo.query!("SELECT builder_left_at FROM worker_image_builds WHERE id = $1", [dump(id)])

    value
  end

  test "marks the builds that ended abandoned or failed and no other" do
    credential = credential()
    finished = ~N[2026-11-20 10:00:00.000000]

    abandoned = build(credential, "abandoned", finished)
    failed = build(credential, "failed", nil)
    built = build(credential, "built", finished)
    running = build(credential, "running", nil)

    Migrations.up_to(@version)

    # The time it ended where it has one, so the page's line is not read as newer than it is.
    assert left(abandoned) == finished
    assert left(failed) != nil
    assert left(built) == nil
    assert left(running) == nil
  end
end
