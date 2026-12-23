defmodule Forge.ReleaseMigrateTest do
  @moduledoc """
  `Forge.Release.migrate/0` against a database that is actually behind.

  `Forge.ReleaseTest` can only call it against an already-migrated one, where `all: true` and
  `step: 0` are indistinguishable: both return `:ok`, both change nothing. The container image's
  entrypoint calls this on every start, so what has to be true is not that it returns `:ok` but
  that the schema is current afterwards — and that can only be seen from behind.

  It lives in its own file because it cannot run inside the SQL sandbox. `Ecto.Migrator` runs each
  migration from a `Task` with its own connection, and a sandboxed test has exactly one; the
  migration waits on a connection the test is holding and times out. So it runs in a database of
  its own (`Forge.Migrations.own_database/0`), which the other tests never see.

  **Why end to end.** A real migration run against a database of its own, which the SQL sandbox
  cannot give it.
  """

  use ForgeTest.Case, tier: :e2e

  # Each test migrates a database of its own, one migration run at a time in the VM (`Forge.Migrations`),
  # so a gate on a busy machine queues them well past the default minute.
  @moduletag timeout: Forge.Migrations.timeout()

  alias Forge.{Migrations, Release, Repo}

  setup do
    %{dynamic: Migrations.own_database()}
  end

  test "migrate brings a database that is behind back up to date", %{dynamic: dynamic} do
    assert {:up, version, name} = List.last(Ecto.Migrator.migrations(Repo))

    # In the lock every migration test takes (`Migrations.locked/1`): the file is compiled here.
    Migrations.locked(fn ->
      Ecto.Migrator.run(Repo, :down, step: 1, dynamic_repo: dynamic)
      assert {:down, ^version, _} = List.last(Ecto.Migrator.migrations(Repo))

      # The migrator compiles the file again on the way up, and a module compiled twice in one VM
      # warns. Forget the one the rollback loaded so the run under test is the only definition.
      forget(name)

      assert :ok = Release.migrate()
    end)

    assert {:up, ^version, _} = List.last(Ecto.Migrator.migrations(Repo))
  end

  defp forget(name) do
    module = Module.concat(Forge.Repo.Migrations, Macro.camelize(name))
    :code.purge(module)
    :code.delete(module)
  end
end
