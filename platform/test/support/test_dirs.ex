defmodule Forge.TestDirs do
  @moduledoc """
  Points the store and the jobs' directories at a test's own temporary directory, for a test that
  is not on the legacy list (`docs/design/testing.md` § No global state).

  The suite's configuration names one directory for the store and one for the jobs' data and
  repositories, which every test in a BEAM shares. A test that is held to its tier may touch only
  its own directory (`ForgeTest.Guard`), and a test that runs beside others must not share one, so
  each such test gets its own through the overlay (`ForgeTest.Config`): the processes it starts
  find them, and no other test does. A module on the legacy list keeps the shared directories, as
  it always had; so does a test that sets its own.
  """

  alias ForgeTest.{Config, Owner}

  @doc "Called from the case templates' `setup`."
  def own do
    case Owner.info(self()) do
      %{legacy: false, tier: tier} ->
        dir = ForgeTest.Case.tmp_dir()
        point_at(dir)

        if tier == :e2e,
          do: Config.put(:forge, :git_env, Forge.TestOwnerPlug.git_env()),
          else: git_in_memory(dir)

        :ok

      _legacy_or_unowned ->
        :ok
    end
  end

  # A repository a test of the unit or integration tier makes is in memory (`Forge.Git.Memory`,
  # `docs/design/testing.md` § Seams): such a test may start no process, and git is one. An
  # end-to-end test keeps the real thing. What it makes is dropped when the test ends, by the path:
  # every path is under the test's own directory.
  defp git_in_memory(dir) do
    Config.put(:forge, :git_backend, Forge.Git.Memory)
    ExUnit.Callbacks.on_exit(fn -> Forge.Git.Memory.Store.drop_under(dir) end)
  end

  defp point_at(dir) do
    storage = Keyword.put(base(Forge.Storage), :dir, Path.join(dir, "store"))
    Config.put(:forge, Forge.Storage, storage)

    jobs = base(Forge.Jobs)
    jobs = Keyword.put(jobs, :data_dir, Path.join(dir, "data"))
    jobs = Keyword.put(jobs, :repos_dir, Path.join(dir, "repos"))
    Config.put(:forge, Forge.Jobs, jobs)
    Config.put(:forge, :tmp_root, Path.join(dir, "tmp"))

    :ok
  end

  defp base(scope), do: Config.get_env(:forge, scope, [])
end
