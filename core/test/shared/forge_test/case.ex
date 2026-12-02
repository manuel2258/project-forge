defmodule ForgeTest.Case do
  @moduledoc """
  The test case every module in `core` and `worker` uses, and the one the platform's database
  templates build on.

      use ForgeTest.Case, tier: :unit

  It declares the module's tier (`ForgeTest.Tier`), runs it `async: true`, and around each test
  registers the test with `ForgeTest.Owner` so that `ForgeTest.Guard` can attribute what the test
  does, and asks the guard at the end whether the tier allowed it. A violation fails the test with
  the call's stack.

  `ForgeTest.Case.tmp_dir/0` is the directory a test may use. A `@tag :tmp_dir` directory is allowed too.
  """

  alias ForgeTest.{Guard, Owner}

  defmacro __using__(opts) do
    ForgeTest.Tier.using(opts, __CALLER__, allowed_tiers(project_app()))
  end

  # The project being compiled, when there is one: a suite a test starts in a VM of its own has no Mix.
  # That `nil` allows every tier is tested: `ForgeTest.ChildSuiteTest` compiles a `tier: :integration`
  # module with no Mix, which fails to compile if this answers `:forge_core` (the campaign entry
  # `project-app-nil-takes-core-tiers`, `test/mutations/kit.exs`, makes exactly that change).
  defp project_app do
    if Process.whereis(Mix.ProjectStack), do: Mix.Project.config()[:app]
  end

  @doc """
  The tiers a project's tests may be. **Core has no integration tier**: `bin/check` runs core as
  `unit` and `e2e` only (there is no database to add), so a core file declaring `:integration` would
  be compiled and run by no step and still be counted. It is refused when it compiles.
  """
  @spec allowed_tiers(atom()) :: [:unit | :integration | :e2e]
  def allowed_tiers(:forge_core), do: [:unit, :e2e]
  def allowed_tiers(_app), do: ForgeTest.Tier.tiers()

  @doc false
  # The `setup` every tiered template installs: register the test, and judge it when it is over.
  def begin(context, module_tier) do
    probe = Guard.probe?()

    # A test may say it is end to end inside a lower module (`@tag tier: :e2e`, with a comment
    # starting `# Why end to end:`): the tag is what `--include tier:` selects by, so the guard
    # judges it as the tag says.
    tier = if context[:tier] == :e2e, do: :e2e, else: module_tier

    info =
      Owner.register(self(),
        tier: if(probe, do: :unit, else: tier),
        declared: tier,
        module: context.module,
        test: context.test,
        probe: probe
      )

    if dir = context[:tmp_dir], do: Owner.add_dir(self(), dir)
    Guard.watch(self(), info)

    ExUnit.Callbacks.on_exit(fn -> finish(info) end)
    :ok
  end

  @doc false
  def finish(info) do
    found = Guard.finish(info.pid)
    ForgeTest.Config.finish(info)
    File.rm_rf(Owner.tmp_dir(info))
    Owner.unregister(info.pid)

    cond do
      found == [] ->
        :ok

      info.probe ->
        Guard.probed(info, found)

      true ->
        raise ExUnit.AssertionError,
          message:
            "#{inspect(info.module)} is #{info.tier}, and its test did what that tier does not allow " <>
              "(docs/design/testing.md § The guard):\n\n" <>
              Enum.map_join(found, "\n", fn {_kind, detail} -> "  * " <> detail end)
    end
  end

  @doc """
  The directory this test may make files in, created. It is removed when the test ends.

  The guard allows it and what is under it; any other path outside the code is refused in unit and
  integration tests.
  """
  @spec tmp_dir() :: String.t()
  def tmp_dir do
    case Owner.info(self()) do
      nil -> raise "tmp_dir/0 is called from a process no test owns"
      info -> info |> Owner.tmp_dir() |> tap(&File.mkdir_p!/1)
    end
  end
end
