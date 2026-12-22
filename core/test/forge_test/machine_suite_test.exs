defmodule ForgeTest.MachineSuiteTest do
  @moduledoc """
  The exit status of a real `mix test --exit-status 1` over a small suite that uses the kit: 0 when
  everything passes, **2 when every failure was a test handed `{:could_not_run, _}`** (a browser that
  would not start), and 1 as soon as anything else failed, in any way ExUnit counts one
  (`ForgeTest.Machine`, `ForgeTest.Formatter`).

  **Why end to end.** The status is decided by the order of `System.at_exit/1` hooks between Mix and
  the formatter, in a VM that is exiting; neither can be seen from inside the run being judged, and a
  stand-in for Mix would be a claim about Mix. So each case is a throwaway Mix project in a directory of
  its own that loads the kit from this project's build and runs the real `mix test`.
  """

  use ForgeTest.Case, tier: :e2e

  # Each case starts a Mix, which on a machine busy with other suites takes longer than ExUnit's 60 s;
  # a timeout here would be the flake this ticket is about.
  @moduletag timeout: 300_000

  @ebin Application.app_dir(:forge_core, "ebin")

  @mix_exs """
  defmodule Child.MixProject do
    use Mix.Project
    def project, do: [app: :child, version: "0.0.0", elixir: "~> 1.18", deps: []]
  end
  """

  @helper """
  Code.prepend_path("#{@ebin}")
  ForgeTest.start()
  """

  # What `Forge.Look.run/2` hands a test when the browser would not start. Behind a function so that
  # the compiler cannot see what it returns.
  @prelude """
  defmodule Child.Look do
    def run(reason \\\\ "the browser would not start: timeout"),
      do: Enum.random([{:could_not_run, reason}])
  end
  """

  defp suite(body) do
    """
    #{@prelude}

    defmodule Child.Test do
      use ForgeTest.Case, tier: :e2e
      #{body}
    end
    """
  end

  describe "a run" do
    test "that passes exits 0" do
      assert {_, 0} = run(suite(~S|test "passes", do: assert(1 == 1)|))
    end

    test "that expects a could-not-run and gets one exits 0" do
      body = ~S|test "expects it", do: assert({:could_not_run, _} = Child.Look.run())|
      assert {_, 0} = run(suite(body))
    end

    test "whose only failures are could-not-runs exits 2 and says it was the machine" do
      body = ~S"""
      test "equality", do: assert(:ok == Child.Look.run())
      test "match", do: assert({:failed, 1, _, _} = Child.Look.run("the browser would not start: late"))
      test "pattern", do: {:ok, _} = Child.Look.run()
      """

      assert {out, 2} = run(suite(body))
      assert out =~ "The machine could not run 3 tests"
      assert out =~ "This is the machine, not the change"
      assert out =~ "equality"
      assert out =~ "the browser would not start: late"
    end

    test "asserted with a message, which drops the operands, is not recognised and exits 1" do
      body = ~S"""
      test "message", do: (result = Child.Look.run(); assert(:ok == result, "it said: " <> inspect(result)))
      """

      assert {out, 1} = run(suite(body))
      refute out =~ "The machine could not run"
    end

    test "with the actual value on the left is not recognised and exits 1" do
      body = ~S"""
      test "reversed", do: assert(Child.Look.run() == :ok)
      """

      assert {_, 1} = run(suite(body))
    end

    test "with a real failure beside a could-not-run exits 1" do
      body = ~S"""
      test "machine", do: assert(:ok == Child.Look.run())
      test "real", do: assert(1 == 2)
      """

      assert {out, 1} = run(suite(body))
      refute out =~ "The machine could not run"
    end

    test "with a test that expected a could-not-run and then failed another assertion exits 1" do
      body = ~S"""
      test "expects it, and is wrong about why" do
        assert {:could_not_run, reason} = Child.Look.run("one reason")
        assert reason == "another reason"
      end
      """

      assert {_, 1} = run(suite(body))
    end

    test "with a could-not-run and a module whose setup_all failed exits 1" do
      body = ~S"""
      test "machine", do: assert(:ok == Child.Look.run())

      defmodule Child.BrokenSetup do
        use ForgeTest.Case, tier: :e2e
        setup_all do
          raise "setup_all failed"
        end
        test "never runs", do: :ok
      end
      """

      assert {_, 1} = run(suite(body))
    end

    test "with a could-not-run and a module whose on_exit in setup_all failed exits 1" do
      # Every test of that module passes: only the module fails, and no test names the failure.
      body = ~S"""
      test "machine", do: assert(:ok == Child.Look.run())

      defmodule Child.BrokenExit do
        use ForgeTest.Case, tier: :e2e
        setup_all do
          on_exit(fn -> raise "on_exit failed" end)
        end
        test "passes", do: :ok
      end
      """

      assert {out, 1} = run(suite(body))
      refute out =~ "The machine could not run"
    end

    test "with a could-not-run and a tier violation exits 1, not 2" do
      body = ~S"""
      test "machine", do: assert(:ok == Child.Look.run())

      defmodule Child.NoTier do
        use ExUnit.Case, async: true
        test "passes", do: :ok
      end
      """

      assert {out, 1} = run(suite(body))
      assert out =~ "The suite is not what docs/design/testing.md says it is"
      refute out =~ "The machine could not run"
    end

    test "that was handed a could-not-run with something other than a message is not recognised" do
      body = ~S|test "not text", do: assert(:ok == Child.Look.run(:timeout))|
      assert {out, 1} = run(suite(body))
      refute out =~ "The machine could not run"
    end

    test "with a could-not-run and a test that timed out exits 1" do
      body = ~S"""
      test "machine", do: assert(:ok == Child.Look.run())

      @tag timeout: 50
      test "slow", do: receive(do: (:never -> :ok), after: 2_000)
      """

      assert {_, 1} = run(suite(body))
    end

    test "that fails only for real exits 1, which is not Mix's own 2" do
      assert {_, 1} = run(suite(~S|test "real", do: assert(1 == 2)|))
    end
  end

  defp run(source) do
    dir = ForgeTest.Case.tmp_dir()
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "mix.exs"), @mix_exs)
    File.write!(Path.join(dir, "test/test_helper.exs"), @helper)
    File.write!(Path.join(dir, "test/child_test.exs"), source)

    System.cmd("mix", ["test", "--exit-status", "1"],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", "test"}, {"FORGE_TEST_LIST", ""}, {"MIX_TEST_PARTITION", nil}]
    )
  end
end
