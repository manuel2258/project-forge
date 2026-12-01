defmodule Forge.Git.MemoryTest do
  @moduledoc """
  What `Forge.Git.Memory` does that git does not: the routing `Forge.Git` does by repository, what it
  refuses (`Forge.Git.Memory.Unsupported`: a refusal class here has a test that asserts it, so that
  the day it is answered the test says so), and the atomicity of its compare-and-swap. What it
  *answers* is `Forge.Git.BackendContract`'s.

  The contract suite does not assert the refusals; this module does. **Not asserted**: a change of
  mode in a patch (`Forge.Git.Memory.Patch`), which no fixture can write (every file is `100644`),
  so that refusal is an equivalent mutant of the code around it.
  """

  use Forge.Case, tier: :unit

  alias Forge.Git
  alias Forge.Git.Memory
  alias Forge.Git.Memory.{Store, Unsupported}
  alias Forge.GitFixtures

  setup do
    repo = GitFixtures.seeded_repo(%{"a.txt" => "one\n"})
    {:ok, base} = Git.resolve(repo, "main")
    {:ok, repo: repo, base: base}
  end

  test "a diff takes off the shared head and tail, answers a large addition, and refuses a large change" do
    many = for n <- 1..3000, do: "l#{n}\n"
    other = for n <- 1..3000, do: "m#{n}\n"

    assert_raise Unsupported, ~r/too large/, fn -> Memory.Patch.script(many, other) end
    assert [ins: ^many] = Memory.Patch.script([], many)
    assert [del: ^many] = Memory.Patch.script(many, [])
    assert [] = Memory.Patch.script([], [])

    # A change in the middle of a large file is searched as the middle alone.
    changed = List.replace_at(many, 1500, "changed\n")

    assert [eq: head, del: ["l1501\n"], ins: ["changed\n"], eq: tail] =
             Memory.Patch.script(many, changed)

    assert length(head) == 1500 and length(tail) == 1499
  end

  test "a unit test's repositories are in memory, and so are the questions about them", %{
    repo: repo
  } do
    assert Git.creation_backend() == Memory
    assert Git.backend(repo) == Memory
    assert Memory.registered?(repo)
    refute File.exists?(repo)
  end

  test "a repository that is not in memory is the command line's" do
    assert Git.backend(Path.join(ForgeTest.Case.tmp_dir(), "elsewhere.git")) == Git.Cli
  end

  test "any process finds a repository by its path, not only the test's own", %{
    repo: repo,
    base: base
  } do
    assert {:ok, ^base} = Task.await(Task.async(fn -> Git.resolve(repo, "main") end))
  end

  test "drop_repository takes the repository out of memory", %{repo: repo} do
    assert :ok = Git.drop_repository(repo)
    refute Memory.registered?(repo)
    assert Git.backend(repo) == Git.Cli
  end

  test "drop_under takes every repository under a directory and no other", %{repo: repo} do
    other = GitFixtures.seeded_repo(%{})
    Store.drop_under(Path.dirname(repo))
    refute Memory.registered?(repo)
    assert Memory.registered?(other)
  end

  test "exactly one of many moves of a branch from the same commit wins", %{
    repo: repo,
    base: base
  } do
    for n <- 1..8, do: :ok = Git.create_branch(repo, "side#{n}", base)

    for n <- 1..8,
        do: Memory.commit_files(repo, "side#{n}", %{"n" => "#{n}"}, message: "m#{n}")

    assert :ok = Git.create_branch(repo, "work", base)

    results =
      1..8
      |> Task.async_stream(fn n ->
        {:ok, tip} = Git.resolve(repo, "refs/heads/side#{n}")
        Git.move_branch(repo, "work", tip, base)
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 7
  end

  test "run on a repository in memory raises, and says why", %{repo: repo} do
    assert_raise ArgumentError, ~r/in memory/, fn -> Git.run(repo, ["status"]) end
  end

  describe "refuses what it cannot answer the way git does" do
    test "a patch where a line could be placed up or down", %{repo: repo, base: base} do
      # `one` added under `one`: git may print the added line above or below the one it repeats.
      head = GitFixtures.commit_to(repo, "main", %{"a.txt" => "one\none\n"})
      assert_raise Unsupported, ~r/up or down/, fn -> Git.diff(repo, base, head) end
    end

    test "a patch for a path git would quote", %{repo: repo, base: base} do
      head = GitFixtures.commit_to(repo, "main", %{"q\"x.txt" => "a\n"})
      assert_raise Unsupported, ~r/quote/, fn -> Git.diff(repo, base, head) end
    end

    test "a deletion and an addition in one change, which git may pair as a rename", %{
      repo: repo,
      base: base
    } do
      head = GitFixtures.commit_to(repo, "main", %{"a.txt" => nil, "b.txt" => "one\n"})
      assert_raise Unsupported, ~r/rename/, fn -> Git.diff_stat(repo, base, head) end
      assert_raise Unsupported, ~r/rename/, fn -> Git.changed_paths(repo, base, head, []) end
    end

    test "a tree with a .gitattributes in it", %{repo: repo, base: base} do
      head = GitFixtures.commit_to(repo, "main", %{"sub/.gitattributes" => "* text\n"})
      assert_raise Unsupported, ~r/gitattributes/, fn -> Git.diff_stat(repo, base, head) end
    end

    test "an abbreviated sha and a reflog", %{repo: repo, base: base} do
      assert_raise Unsupported, ~r/abbreviated/, fn ->
        Git.resolve(repo, String.slice(base, 0, 8))
      end

      assert_raise Unsupported, ~r/reflog/, fn -> Git.resolve(repo, "main@{1}") end
    end

    defp diverge(repo, base, main_files, side_files) do
      :ok = Git.create_branch(repo, "side", base)
      side = GitFixtures.commit_to(repo, "side", side_files)
      {GitFixtures.commit_to(repo, "main", main_files), side}
    end

    test "a merge where both sides changed one file, one change of which git may place elsewhere",
         %{repo: repo, base: base} do
      # `a.txt` is one line, `one`: a second `one` could be the line before or the line after.
      {main, side} = diverge(repo, base, %{"a.txt" => "one\none\n"}, %{"a.txt" => "uno\n"})
      assert_raise Unsupported, ~r/up or down/, fn -> Git.merge_tree(repo, main, side) end
    end

    test "a merge where both sides changed a binary file conflicts, as git's does", %{
      repo: repo,
      base: base
    } do
      {main, side} = diverge(repo, base, %{"a.txt" => "m\0\n"}, %{"a.txt" => "s\0\n"})
      assert {:conflict, ["a.txt"]} = Git.merge_tree(repo, main, side)
    end

    test "a merge where a side deleted a file and added another, which git may pair as a rename",
         %{repo: repo, base: base} do
      {main, side} =
        diverge(repo, base, %{"a.txt" => nil, "b.txt" => "one\n"}, %{"c.txt" => "c\n"})

      assert_raise Unsupported, ~r/rename/, fn -> Git.merge_tree(repo, main, side) end
    end

    test "a merge where a path is a file on one side and a directory on the other", %{
      repo: repo,
      base: base
    } do
      {main, side} = diverge(repo, base, %{"x" => "f\n"}, %{"x/y" => "d\n"})

      assert_raise Unsupported, ~r/directory on the other/, fn ->
        Git.merge_tree(repo, main, side)
      end
    end

    test "the history of a path through a merge commit, which git simplifies by the parent it equals",
         %{repo: repo, base: base} do
      {main, side} = diverge(repo, base, %{"m.txt" => "m\n"}, %{"s.txt" => "s\n"})
      {:ok, tree} = Git.merge_tree(repo, main, side)
      {:ok, merge} = Git.commit_tree(repo, tree, [main, side], "merge\n", nil)
      :ok = Git.move_branch(repo, "main", merge, main)

      assert_raise Unsupported, ~r/through a merge commit/, fn ->
        Git.history(repo, "main", 0, 5, "m.txt")
      end
    end

    test "histories with several best common ancestors, which git merges by a virtual base", %{
      repo: repo,
      base: base
    } do
      {main, side} = diverge(repo, base, %{"m.txt" => "m\n"}, %{"s.txt" => "s\n"})
      {:ok, tree} = Git.merge_tree(repo, main, side)
      {:ok, one} = Git.commit_tree(repo, tree, [main, side], "one\n", nil)
      {:ok, two} = Git.commit_tree(repo, tree, [side, main], "two\n", nil)
      assert_raise Unsupported, ~r/several best common/, fn -> Git.merge_base(repo, one, two) end
      assert_raise Unsupported, ~r/several best common/, fn -> Git.merge_tree(repo, one, two) end
    end

    test "a merge of histories that share nothing", %{repo: repo, base: base} do
      {:ok, empty} = Git.empty_tree(repo, write: true)
      {:ok, root} = Git.commit_tree(repo, empty, [], "unrelated\n", nil)
      assert_raise Unsupported, ~r/no common ancestor/, fn -> Git.merge_tree(repo, base, root) end
    end

    test "a commit's second parent is answered, and a third is not there", %{
      repo: repo,
      base: base
    } do
      {main, side} = diverge(repo, base, %{"m.txt" => "m\n"}, %{"s.txt" => "s\n"})
      {:ok, tree} = Git.merge_tree(repo, main, side)
      {:ok, merge} = Git.commit_tree(repo, tree, [main, side], "merge\n", nil)
      assert {:ok, ^side} = Git.resolve(repo, merge <> "^2")
      assert {:error, _} = Git.resolve(repo, merge <> "^3")
    end

    test "a glob or a magic pathspec", %{repo: repo, base: base} do
      assert_raise Unsupported, ~r/glob/, fn ->
        Git.changed_paths(repo, base, "main", ["*.txt"])
      end

      assert_raise Unsupported, ~r/glob/, fn -> Git.ls_paths(repo, base, [":(top)a.txt"]) end
    end

    test "a directory's listing as the content of a file", %{repo: repo, base: base} do
      GitFixtures.commit_to(repo, "main", %{"dir/x.txt" => "x\n"})
      assert_raise Unsupported, ~r/tree/, fn -> Git.show(repo, "main", "dir") end
      assert_raise Unsupported, ~r/empty/, fn -> Git.show(repo, base, "a/../a.txt") end
    end

    test "a push refspec that is not a plain src:dst", %{repo: repo} do
      assert_raise Unsupported, ~r/refspec/, fn -> Git.push_internal(repo, "main") end
    end

    test "a pin outside refs/, which git writes as a file of the repository", %{
      repo: repo,
      base: base
    } do
      assert_raise Unsupported, ~r/outside refs/, fn -> Git.pin(repo, "approved", base) end
    end

    test "a repository that is not in memory" do
      assert_raise Unsupported, ~r/no repository in memory/, fn ->
        Memory.branches(Path.join(ForgeTest.Case.tmp_dir(), "nowhere.git"))
      end
    end
  end
end
