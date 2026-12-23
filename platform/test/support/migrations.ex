defmodule Forge.Migrations do
  @moduledoc """
  For tests that roll the schema back to before a migration and bring it forward again — the
  upgrade path of a backfill, checked against a database filled the way an old node's would be.

  Such a test cannot run in the SQL sandbox (`Ecto.Migrator` runs each migration from its own
  connection, `Forge.ReleaseMigrateTest` says why), and it must not touch the database the other
  tests are using: rolling its schema back under them, or deadlocking with a migration of their own
  tables, is what made these modules the last ones that could not run beside the rest. So each test
  **makes a database of its own** (`own_database/0`), migrates it to the current schema, and the
  test's process uses it (`Forge.Repo.put_dynamic_repo/1`); it is dropped when the test ends.
  """

  alias Forge.Repo

  @timeout 900_000

  @doc """
  The ExUnit timeout, in milliseconds, of a test that makes a database of its own (`@moduletag
  timeout: Forge.Migrations.timeout()`). A test's wait for the one migration at a time in the VM
  (`locked/1`) is inside its timeout, so it must hold every test queued ahead of it, each migrating a
  fresh database from the first migration: 22 of them took 324 s of test time in one partition on a
  gate machine, and a machine half as fast overran the former 300 s for whichever test was last in
  line (`ReleaseMigrateTest`, `QuestionOptionsBackfillTest`, `HoldsMilestonesBackfillTest`, in four
  gate runs of ticket 120, each passing alone).
  """
  @spec timeout() :: pos_integer()
  def timeout, do: @timeout

  @doc """
  Creates a database for this test, starts a repository on it for the test's own process, and
  migrates it to the current schema. Returns the repository's pid, which is also the process's
  dynamic repo. Only the calling process uses it: a process the test starts talks to the suite's
  database, which is not the one being migrated.
  """
  @spec own_database() :: pid()
  def own_database do
    name = "forge_mig_#{System.pid()}_#{System.unique_integer([:positive])}"
    config = Keyword.put(Repo.config(), :database, name)

    :ok = Ecto.Adapters.Postgres.storage_up(config)

    # Stopped by the test's supervisor before its `on_exit` callbacks run, so the connections are
    # closed by the time the database is dropped.
    pid =
      ExUnit.Callbacks.start_supervised!(%{
        id: :own_database,
        start:
          {Repo, :start_link,
           [[name: nil, database: name, pool: DBConnection.ConnectionPool, pool_size: 4]]}
      })

    ExUnit.Callbacks.on_exit(fn -> Ecto.Adapters.Postgres.storage_down(config) end)

    Repo.put_dynamic_repo(pid)
    run(Repo, :up, all: true)
    pid
  end

  @doc "Rolls the schema back to before `version`, which rolls back every migration after it too."
  def back_to(version) do
    locked(fn ->
      forget(version)
      run(Repo, :down, to: version)
    end)
  end

  @doc "Runs the migrations up to and including `version`."
  def up_to(version) do
    locked(fn ->
      forget(version)
      run(Repo, :up, to: version)
    end)
  end

  @doc """
  Forgets the modules of every migration from `version` on. The migrator compiles each file again
  on the way up, and forgetting the modules the rollback loaded keeps a warning about redefining
  them out of the run.
  """
  def forget(version) do
    for {from, file} <- migrations(), from >= version do
      module =
        file
        |> File.read!()
        |> then(&Regex.run(~r/defmodule ([\w.]+) do/, &1, capture: :all_but_first))
        |> hd()
        |> then(&Module.concat([&1]))

      :code.purge(module)
      :code.delete(module)
    end
  end

  @doc """
  Runs `fun` as the only test in the VM that compiles, forgets or runs a migration: the migrator
  compiles each migration's file, and two tests compiling one module at once purge each other's
  (a run found `TicketTakeovers.__migration__/0` undefined for that reason). A test that calls
  `Forge.Release.migrate/0` or `Ecto.Migrator` itself does it inside this.
  """
  @spec locked((-> result)) :: result when result: term()
  def locked(fun), do: :global.trans({{__MODULE__, :migrator}, self()}, fun)

  # Every run names the process's own repository: the migrator runs a migration from a task, which
  # has not the test's process dictionary.
  defp run(repo, direction, opts) do
    locked(fn ->
      Ecto.Migrator.run(
        repo,
        direction,
        [log: false, dynamic_repo: Repo.get_dynamic_repo()] ++ opts
      )
    end)
  end

  defp migrations do
    for file <-
          Path.wildcard(Path.join(Application.app_dir(:forge, "priv/repo/migrations"), "*.exs")) do
      [version | _rest] = file |> Path.basename() |> String.split("_", parts: 2)
      {String.to_integer(version), file}
    end
  end
end
