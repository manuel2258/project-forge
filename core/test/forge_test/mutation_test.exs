defmodule ForgeTest.MutationTest do
  @moduledoc """
  The mutation runner's own rules (`docs/design/testing.md` § Mutation runner): a mutation is applied
  to the VM and written nowhere, `find` must occur exactly once, a child's result is read as killed,
  survived or invalid and never a kill by accident, and a campaign is asked for only when it is
  named. That a child `mix test` really runs under a mutation is `ForgeTest.MutationRunTest`'s.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.Mutation

  defp sample(body) do
    module = Module.concat(ForgeTest.MutationSample, "M#{System.unique_integer([:positive])}")
    dir = ForgeTest.Case.tmp_dir()
    path = Path.join(dir, "sample.ex")
    text = "defmodule #{inspect(module)} do\n#{body}\nend\n"
    File.write!(path, text)

    ExUnit.Callbacks.on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    [{^module, _}] = Code.compile_string(text, path)
    {module, dir, text}
  end

  defp entry(fields) do
    Map.merge(
      %{id: "e", file: "sample.ex", find: "a > b", replace: "a >= b", tests: ["t_test.exs"]},
      Map.new(fields)
    )
  end

  test "find is replaced when it occurs once, and refused when it occurs twice or not at all" do
    assert {:ok, "x >= y"} = Mutation.mutate("x > y", ">", ">=")
    assert {:error, :not_found} = Mutation.mutate("x > y", "<", "<=")
    assert {:error, :ambiguous} = Mutation.mutate("x > y > z", ">", ">=")
  end

  test "a mutation changes the VM's module and the file is left as it was" do
    {module, dir, text} = sample("  def bigger?(a, b), do: a > b\n")
    assert module.bigger?(2, 2) == false

    # The compiler warns that the module is redefined, which is the point of it.
    Mutation.apply_entry!(entry([]), dir)

    assert module.bigger?(2, 2) == true
    assert File.read!(Path.join(dir, "sample.ex")) == text
  end

  test "an entry that matches twice or nowhere is an error in the campaign, not a mutation" do
    {_module, dir, _text} = sample("  def f(a, b), do: {a > b, a > b}\n")

    assert_raise ArgumentError, ~r/ambiguous/, fn -> Mutation.apply_entry!(entry([]), dir) end

    assert_raise ArgumentError, ~r/not_found/, fn ->
      Mutation.apply_entry!(entry(find: "a < b", replace: "a <= b"), dir)
    end
  end

  test "a campaign file is read and checked" do
    dir = ForgeTest.Case.tmp_dir()
    File.mkdir_p!(Path.join(dir, "test/mutations"))
    write = &File.write!(Path.join(dir, "test/mutations/x.exs"), &1)

    write.(~s|[%{id: "a", file: "f", find: "1", replace: "2", tests: ["t"]}]|)
    assert [%{id: "a"}] = Mutation.entries!("x", dir)

    write.(~s|[%{id: "a", file: "f", find: "1", replace: "2"}]|)
    assert_raise ArgumentError, ~r/lacks \[:tests\]/, fn -> Mutation.entries!("x", dir) end

    write.(~s|[%{id: "a", file: "f", find: "1", replace: "1", tests: ["t"]}]|)
    assert_raise ArgumentError, ~r/changes nothing/, fn -> Mutation.entries!("x", dir) end

    write.(~s|[%{id: "a", file: "f", find: "1", replace: "2", tests: []}]|)
    assert_raise ArgumentError, ~r/names no test file/, fn -> Mutation.entries!("x", dir) end

    two = ~s|%{id: "a", file: "f", find: "1", replace: "2", tests: ["t"]}|
    write.("[#{two}, #{two}]")
    assert_raise ArgumentError, ~r/two entries with one id/, fn -> Mutation.entries!("x", dir) end

    write.("[]")
    assert_raise ArgumentError, ~r/not a list of entries/, fn -> Mutation.entries!("x", dir) end
  end

  test "a child's output is a kill only when tests ran and some failed" do
    assert Mutation.classify("12 tests, 1 failure\n", 2) == :killed
    assert Mutation.classify("1 test, 0 failures\n", 0) == :survived
    assert {:invalid, _} = Mutation.classify("** (CompileError) boom\n", 1)
    assert {:invalid, _} = Mutation.classify("0 tests, 0 failures\n", 0)
    assert {:invalid, _} = Mutation.classify("3 tests, 0 failures\n", 1)
    assert {:invalid, _} = Mutation.classify("partial output", :timeout)
    assert {:invalid, _} = Mutation.classify("2 tests, 2 failures\n[timed out]", :timeout)
  end

  test "a campaign is asked for by area, and by ids within it" do
    assert Mutation.parse_selection("worker", "worker") == :all
    assert Mutation.parse_selection("worker#a,b", "worker") == ["a", "b"]
    assert Mutation.parse_selection("platform", "worker") == nil
    assert Mutation.parse_selection("workers", "worker") == nil
    assert Mutation.parse_selection(nil, "worker") == nil
  end

  test "an equivalent mutant is marked at the code, within a few lines of the find" do
    dir = ForgeTest.Case.tmp_dir()
    near = "# equivalent mutant: the clause is unreachable\ndef f(a), do: a + 0\n"

    far =
      "# equivalent mutant: elsewhere\n" <> String.duplicate("\n", 20) <> "def f(a), do: a + 0\n"

    e = entry(find: "a + 0", replace: "a - 0")

    File.write!(Path.join(dir, "sample.ex"), near)
    assert Mutation.marked_equivalent?(e, dir)

    File.write!(Path.join(dir, "sample.ex"), far)
    refute Mutation.marked_equivalent?(e, dir)

    File.write!(Path.join(dir, "sample.ex"), "def f(a), do: a + 0\n")
    refute Mutation.marked_equivalent?(e, dir)
  end

  describe "verdict/3, the rule a campaign's entry is held to" do
    # The test's one directory holds both files: an entry names the one it means.
    defp code_with(file, comment) do
      dir = ForgeTest.Case.tmp_dir()
      File.write!(Path.join(dir, file), "x = 1\n#{comment}a > b\ny = 2\n")
      {dir, entry(file: file, equivalent: "never equal")}
    end

    test "a kill is what an entry that says nothing must reach" do
      assert :ok = Mutation.verdict(:killed, entry([]), "/unused")
    end

    test "a survivor fails the campaign unless the entry says it is equivalent" do
      assert {:fail, message} = Mutation.verdict(:survived, entry([]), "/unused")
      assert message =~ "SURVIVED"
      assert message =~ "e SURVIVED"
    end

    test "a child that did not run is an error in the campaign, whatever the entry says" do
      assert {:fail, message} = Mutation.verdict({:invalid, "boom"}, entry([]), "/unused")
      assert message =~ "did not run"
      assert message =~ "boom"

      assert {:fail, _} =
               Mutation.verdict({:invalid, "boom"}, entry(equivalent: "nothing"), "/unused")
    end

    test "an entry that says it is equivalent must survive, and the code must say so too" do
      {dir, marked} =
        code_with("marked.ex", "# equivalent mutant: a and b are never equal here\n")

      {_dir, unmarked} = code_with("unmarked.ex", "")

      assert :ok = Mutation.verdict(:survived, marked, dir)

      assert {:fail, message} = Mutation.verdict(:survived, unmarked, dir)
      assert message =~ "no `equivalent mutant` comment"

      assert {:fail, message} = Mutation.verdict(:killed, marked, dir)
      assert message =~ "not equivalent"
    end
  end
end
