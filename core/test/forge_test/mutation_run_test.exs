defmodule ForgeTest.MutationRunTest do
  @moduledoc """
  **Why end to end.** A campaign runs `mix test` as a child of the suite with the mutation in the
  child's environment, and what it promises is about a real process: the mutation is in the child's
  VM and not in a file, a child that is cut off leaves the project byte for byte as it was, and a
  child that does not run is never counted as a kill. None of that is visible without starting one,
  against a small project of its own in a temporary directory.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeTest.Mutation

  @ebin Application.app_dir(:forge_core, "ebin")

  @files %{
    "mix.exs" => """
    defmodule Sample.MixProject do
      use Mix.Project
      def project, do: [app: :sample, version: "0.1.0", deps: []]
    end
    """,
    "lib/sample.ex" => """
    defmodule Sample do
      def big?(n), do: n > 10

      # Nothing asserts what this says.
      def label, do: "sample"

      def same(n), do: n + 0
    end
    """,
    # Mix drops a path it did not build (`elixir -pa` is gone by the time a test runs), so the kit is
    # put back where the sample's own helper can load it.
    "test/test_helper.exs" => """
    Code.prepend_path("#{@ebin}")
    ForgeTest.Mutation.apply_from_env!()
    ExUnit.start()
    """,
    "test/sample_test.exs" => """
    defmodule SampleTest do
      use ExUnit.Case
      test "big", do: assert(Sample.big?(11))
      test "not big", do: refute(Sample.big?(10))
      test "same", do: assert(Sample.same(3) == 3)
    end
    """,
    "test/hangs_test.exs" => """
    defmodule HangsTest do
      use ExUnit.Case
      @tag timeout: :infinity
      test "waits for ever", do: receive(do: (:never -> :ok))
    end
    """
  }

  defp project do
    root = Path.join(ForgeTest.Case.tmp_dir(), "sample")

    for {path, text} <- @files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), text)
    end

    root
  end

  defp run(root, id, opts \\ []) do
    entry = %{
      id: id,
      file: "lib/sample.ex",
      find: "n > 10",
      replace: "n > 100",
      tests: ["test/sample_test.exs"]
    }

    entry = Map.merge(entry, Map.new(Keyword.get(opts, :entry, [])))

    # The child reads its campaign where a project keeps it.
    File.mkdir_p!(Path.join(root, "test/mutations"))
    File.write!(Path.join(root, "test/mutations/sample.exs"), inspect([entry]))

    Mutation.run_entry("sample", entry,
      root: root,
      tmp: Path.join(root, "../child-tmp"),
      timeout: Keyword.get(opts, :timeout, 240_000)
    )
  end

  # Every file of the project but what Mix builds and the campaign, with its bytes.
  defp snapshot(root) do
    for path <- Path.wildcard(Path.join(root, "**/*"), match_dot: true),
        not String.contains?(path, ["/_build", "/test/mutations/"]),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  test "a mutation a test notices is killed, one nothing notices survives, and the files stay as they were" do
    root = project()
    before = snapshot(root)

    assert run(root, "k") == :killed

    assert run(root, "s", entry: [find: ~s|"sample"|, replace: ~s|"changed"|]) == :survived

    assert snapshot(root) == before
  end

  test "a child that does not run is invalid, never a kill" do
    root = project()

    assert {:invalid, output} = run(root, "x", entry: [find: "absent text", replace: "other"])
    assert output =~ "must occur exactly once"

    assert {:invalid, _} = run(root, "no-such-test", entry: [tests: ["test/missing_test.exs"]])
  end

  test "a child cut off mid-run leaves every file as it found it" do
    root = project()
    before = snapshot(root)

    # outside: the child's own BEAM is what is waited for, and killed when the time is up.
    assert {:invalid, output} =
             run(root, "hangs", timeout: 20_000, entry: [tests: ["test/hangs_test.exs"]])

    assert output =~ "timed out"

    assert snapshot(root) == before,
           "root #{root}: #{inspect(File.ls(root))}, its parent: #{inspect(File.ls(Path.dirname(root)))}"
  end

  test "a child that runs out of time is killed, and not left running" do
    dir = ForgeTest.Case.tmp_dir()
    pidfile = Path.join(dir, "child.pid")
    entry = %{id: "slow", file: "x", find: "a", replace: "b", tests: []}

    # The child writes its own pid and becomes a `sleep` that would outlive the test by ten minutes.
    assert {:invalid, output} =
             Mutation.run_entry("sample", entry,
               root: dir,
               tmp: Path.join(dir, "tmp"),
               cmd: {"sh", ["-c", ~s|echo $$ > "$0"; exec sleep 600|, pidfile]},
               timeout: 3_000
             )

    assert output =~ "timed out"
    pid = pidfile |> File.read!() |> String.trim()

    gone? = fn ->
      {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      status != 0
    end

    assert Enum.any?(1..100, fn _ -> gone?.() or still_there() end)
  end

  defp still_there do
    # outside: the operating system reaps the killed child when it gets to it.
    Process.sleep(50)
    false
  end
end
