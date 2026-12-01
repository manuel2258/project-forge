defmodule Forge.Repo.Migrations.ImageBuildBuilderLeft do
  use Ecto.Migration

  # Whether a build's builder is not known to be gone (`docs/design/provisioning.md` § Putting the
  # release's image into an account, ticket 93). `status` says the build is over; this says
  # something may still be billing, and the platform asks for the deletion again until it takes.
  #
  # **Every build that ended `abandoned` or `failed` before this is marked**, so that the builders
  # such an end left are looked for once after the deploy: a server that is gone answers 404, which
  # clears the mark. (A `failed` build only ended once its deletion took, bar the lookup by name that
  # found nothing, so for most of those rows this costs one request.) A `built` build deleted its builder before it
  # said so and is left alone.
  def up do
    alter table(:worker_image_builds) do
      add :builder_left_at, :utc_datetime_usec
    end

    execute """
    UPDATE worker_image_builds
       SET builder_left_at = COALESCE(finished_at, now())
     WHERE status IN ('abandoned', 'failed')
    """

    create index(:worker_image_builds, [:builder_left_at], where: "builder_left_at IS NOT NULL")
  end

  def down do
    drop index(:worker_image_builds, [:builder_left_at])

    alter table(:worker_image_builds) do
      remove :builder_left_at
    end
  end
end
