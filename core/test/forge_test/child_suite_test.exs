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

  # A module on the project's legacy list writes the application environment through the overlay and
  # gets the old value back when its test ends. Run in order (`seed: 0`), so that the second test
  # follows the first.
  @legacy """
  ForgeTest.start(seed: 0)

  defmodule LegacyWrites do
    use ForgeTest.Case, tier: :e2e, async: false

    test "puts the application environment as well" do
      ForgeTest.Config.put(:forge_child, Scope, 1)
      assert Application.get_env(:forge_child, Scope) == 1
      assert ForgeTest.Config.lookup(:forge_child, Scope) == {:ok, 1}
    end

    test "has it back as it was when the test is over" do
      assert Application.get_env(:forge_child, Scope) == nil
    end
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

  defp run(source, legacy \\ []) do
    dir = ForgeTest.Case.tmp_dir()
    path = Path.join(dir, "suite.exs")
    File.write!(path, source)

    unless legacy == [] do
      File.mkdir_p!(Path.join(dir, "test"))
      File.write!(Path.join([dir, "test", "legacy_modules.txt"]), Enum.join(legacy, "\n") <> "\n")
    end

    System.cmd("elixir", ["-pa", @ebin, path],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", "test"}, {"FORGE_TEST_LIST", ""}]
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

  test "a legacy module's overlay value is written through, and given back when its test ends" do
    assert {output, 0} = run(@legacy, ["LegacyWrites"])
    assert output =~ "2 tests, 0 failures"
  end

  test "the same module not on the legacy list is refused its sync run" do
    {output, status} = run(@legacy)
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
end
