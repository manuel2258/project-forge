defmodule Forge.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Forge.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  # A template with a database is never a unit test (`docs/design/testing.md` § The three tiers):
  # `use Forge.DataCase, tier: :integration`, or `:e2e` where the test also needs the real world.
  # `ForgeTest.Tier` makes the module async and refuses `async:`.
  import ExUnit.Callbacks, only: [on_exit: 1]

  defmacro __using__(opts) do
    ForgeTest.Tier.using(
      opts,
      __CALLER__,
      [:integration, :e2e],
      quote do
        alias Forge.Repo

        import Ecto
        import Ecto.Changeset
        import Ecto.Query
        import Forge.DataCase
        import Forge.TestServers

        setup tags do
          Forge.TestDirs.own()
          Forge.DataCase.setup_sandbox(tags)
          :ok
        end
      end
    )
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Forge.Repo, shared: not tags[:async])
    Process.put(:forge_sandbox_owner, pid)
    on_exit(fn -> if Process.alive?(pid), do: Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  @doc """
  Takes the test's database connection away from every process that was using it: the next query
  of a LiveView or a task the test started raises `DBConnection.OwnershipError`, as a database that
  went away would. **Not `Sandbox.mode/2`**, which is the whole suite's.
  """
  def drop_connection do
    Ecto.Adapters.SQL.Sandbox.stop_owner(Process.get(:forge_sandbox_owner))
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
