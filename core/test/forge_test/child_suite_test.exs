defmodule ForgeTest.ChildSuiteTest do
  @moduledoc """
  **Why end to end.** The guard is a tracer that watches a real BEAM's calls and ports, and the
  formatter fails a real run's exit status; neither can be seen from inside the run being judged. So
  this starts a child `elixir` with the kit loaded and a small suite that does what each tier
  forbids, and asserts that the child's exit status is not 0 and that its output names every
  offender — and that the same suite without the offenders exits 0, so the failure is the kit's.
  """

  use ForgeTest.Case, tier: :e2e

  @ebin Application.app_dir(:forge_core, "ebin")

  @clean """
  ForgeTest.start()

  defmodule CleanUnit do
    use ForgeTest.Case, tier: :unit
    test "touches only its own directory" do
      dir = ForgeTest.Case.tmp_dir()
      File.write!(Path.join(dir, "a"), "1")
      assert File.read!(Path.join(dir, "a")) == "1"
    end
  end

  defmodule CleanE2E do
    use ForgeTest.Case, tier: :e2e
    test "may run a program" do
      assert {_, 0} = System.cmd("true", [])
    end
  end
  """

  @offending """
  defmodule SpawnsInUnit do
    use ForgeTest.Case, tier: :unit
    test "starts a program", do: System.cmd("true", [])
  end

  defmodule ReadsOutsideInUnit do
    use ForgeTest.Case, tier: :unit
    test "reads the hostname", do: File.read("/etc/hostname")
  end

  defmodule WritesEnvInUnit do
    use ForgeTest.Case, tier: :unit
    test "writes the system environment", do: System.put_env("FORGE_CHILD_SUITE", "1")
  end

  defmodule SleepsInIntegration do
    use ForgeTest.Case, tier: :integration
    test "sleeps", do: Process.sleep(1)
  end

  # Each of the repository's applications, and the other reads: a unit test reads none of their
  # environments. (The guard once watched only the last app of its list.)
  defmodule ReadsForgeEnvInUnit do
    use ForgeTest.Case, tier: :unit
    test "reads :forge", do: Application.get_env(:forge, :zz_probe_key)
  end

  defmodule ReadsWorkerEnvInUnit do
    use ForgeTest.Case, tier: :unit
    test "reads :forge_worker", do: Application.get_env(:forge_worker, :zz_probe_key, 1)
  end

  defmodule ReadsCoreEnvInUnit do
    use ForgeTest.Case, tier: :unit
    test "reads :forge_core", do: Application.fetch_env(:forge_core, :zz_probe_key)
  end

  defmodule ReadsAllForgeEnvInUnit do
    use ForgeTest.Case, tier: :unit
    test "reads all of :forge", do: Application.get_all_env(:forge)
  end
  """

  # A sync module is refused when it compiles: there is no list of modules it is let through for.
  @sync """
  defmodule WantsToRunAlone do
    use ForgeTest.Case, tier: :e2e, async: false

    test "is sync", do: :ok
  end
  """

  # Offences the formatter finds without a test failing: the run must still exit with a status.
  @undeclared """
  defmodule NoTier do
    use ExUnit.Case, async: true
    test "declares nothing", do: :ok
  end

  defmodule TaggedOtherwise do
    use ForgeTest.Case, tier: :unit
    @tag tier: :integration
    test "overrides its module's tier", do: :ok
  end
  """

  # The logger removes a handler that fails, in the process of whichever test logged: not a write
  # that test made. The handler is another's (added here, outside any test).
  @failing_handler """
  ForgeTest.start()

  defmodule FailingHandler do
    def log(_event, _config), do: raise("a handler that fails")
  end

  :logger.add_handler(:failing_handler_of_another_test, FailingHandler, %{})

  defmodule LogsWhileAnotherTestsHandlerFails do
    use ForgeTest.Case, tier: :unit
    require Logger

    test "logging is not a write" do
      Logger.error("a line the failing handler gets")
    end
  end
  """

  # A test that says it is end to end, inside a unit module, is judged as the e2e test it says it is.
  @override """
  ForgeTest.start()

  defmodule OverridesToE2e do
    use ForgeTest.Case, tier: :unit

    # Why end to end: it runs a program.
    @tag tier: :e2e
    test "runs a program", do: System.cmd("true", [])

    test "stays unit", do: :ok
  end
  """

  # A name is global state: whoever registers one in a test makes the next test that wants it fail
  # (`:erlang.register/2`, which `Process.register/2` and every `name:` option reach, and
  # `:global.register_name/2`).
  @registering """
  ForgeTest.start()

  defmodule RegistersLocalName do
    use ForgeTest.Case, tier: :unit
    test "registers a name", do: Process.register(self(), :child_suite_local_name)
  end

  defmodule RegistersThroughAnAgent do
    use ForgeTest.Case, tier: :unit
    test "starts a named agent" do
      Agent.start_link(fn -> 1 end, name: :child_suite_agent)
      # The agent is linked and ends with the test, before the judging; the tracer reads whose it is
      # while it lives.
      ForgeTest.Guard.settle()
    end
  end

  defmodule RegistersGlobalName do
    use ForgeTest.Case, tier: :unit
    test "registers a global name", do: :global.register_name(:child_suite_global_name, self())
  end

  defmodule ReRegistersGlobalName do
    use ForgeTest.Case, tier: :unit
    test "re-registers a global name", do: :global.re_register_name(:child_suite_global_again, self())
  end

  defmodule RegistersNothing do
    use ForgeTest.Case, tier: :unit
    test "starts an unnamed agent", do: {:ok, _} = Agent.start_link(fn -> 1 end)
  end
  """

  # Work an application starts under a supervisor is not a child of the test that asked for it, so
  # the guard never saw it; a followed supervisor's children are traced, and each is attributed to
  # its test through `$callers`. The supervisor is running before the kit starts, as an application's is.
  defp following(follow, body) do
    """
    {:ok, sup} = Task.Supervisor.start_link(name: ChildTasks)
    # Unlinked: it would go with the script's process, which ends before ExUnit runs the tests.
    Process.unlink(sup)
    ForgeTest.start(follow: #{follow})

    defmodule StartsAProgramUnderASupervisor do
      use ForgeTest.Case, tier: :unit
      #{body}
    end
    """
  end

  @task_runs_a_program """
  test "a followed supervisor's task starts a program" do
        Task.Supervisor.async(ChildTasks, fn -> System.cmd("true", []) end) |> Task.await()
      end
  """

  defp run(source) do
    dir = ForgeTest.Case.tmp_dir()
    path = Path.join(dir, "suite.exs")
    File.write!(path, source)

    System.cmd("elixir", ["-pa", @ebin, path],
      cd: dir,
      stderr_to_stdout: true,
      env: [
        {"MIX_ENV", "test"},
        {"FORGE_TEST_LIST", ""},
        # Where the kit's source is, for a campaign that mutates it (`ForgeTest.Mutation`).
        {"FORGE_MUTATE_ROOT", File.cwd!()}
      ]
    )
  end

  test "a suite that keeps its tiers passes" do
    assert {output, 0} = run(@clean)
    assert output =~ "2 tests, 0 failures"
  end

  test "a suite that does what its tier forbids fails, and says what" do
    {output, status} = run(@clean <> @offending)

    assert status != 0
    assert output =~ "SpawnsInUnit is unit"
    assert output =~ "started a subprocess"
    assert output =~ "ReadsOutsideInUnit is unit"
    assert output =~ "touched the file system"
    assert output =~ "WritesEnvInUnit is unit"
    assert output =~ "wrote global state"
    assert output =~ "SleepsInIntegration is integration"
    assert output =~ "slept"

    for module <-
          ~w(ReadsForgeEnvInUnit ReadsWorkerEnvInUnit ReadsCoreEnvInUnit ReadsAllForgeEnvInUnit) do
      assert output =~ module <> " is unit", module
    end

    assert output =~ "read the application environment of :forge_worker"
  end

  test "a sync module is refused, and no list lets one through" do
    {output, status} = run(@sync)
    assert status != 0
    assert output =~ "async:" <> " false"
  end

  test "a module with no tier, or a test tagged with another, fails a run in which every test passed" do
    {output, status} = run(@clean <> @undeclared)

    assert output =~ "4 tests, 0 failures"
    assert status != 0
    assert output =~ "NoTier declares no tier"
    assert output =~ "tagged tier :integration"
  end

  test "a logger handler that fails and is removed is not the logging test's write" do
    assert {output, 0} = run(@failing_handler)
    assert output =~ "1 test, 0 failures"
  end

  test "one test of a lower module may be end to end, and only that test" do
    assert {output, 0} = run(@override)
    assert output =~ "2 tests, 0 failures"

    {output, status} = run(String.replace(@override, "@" <> "tag tier: :e2e\n", ""))
    assert status != 0
    assert output =~ "started a subprocess"
  end

  test "a name registered in a test is refused, through every way to register one" do
    {output, status} = run(@registering)

    assert status != 0

    for module <-
          ~w(RegistersLocalName RegistersThroughAnAgent RegistersGlobalName ReRegistersGlobalName) do
      assert output =~ module <> " is unit", module
    end

    assert output =~ "wrote global state (:erlang.register)"
    assert output =~ "wrote global state (:global.register_name)"
    assert output =~ "wrote global state (:global.re_register_name)"
    refute output =~ "RegistersNothing is"
  end

  test "a program a followed supervisor's task starts is the test's that asked for it" do
    {output, status} = run(following("[ChildTasks]", @task_runs_a_program))

    assert status != 0
    assert output =~ "StartsAProgramUnderASupervisor is unit"
    assert output =~ "started a subprocess"
  end

  test "a supervisor that is not followed starts what the guard does not see, and a missing name is skipped" do
    assert {output, 0} = run(following("[]", @task_runs_a_program))
    assert output =~ "1 test, 0 failures"

    assert {output, status} = run(following("[NotRunning, ChildTasks]", @task_runs_a_program))
    assert status != 0
    assert output =~ "started a subprocess"
  end
end
