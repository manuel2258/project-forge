defmodule Forge.Git.BackendContract do
  @moduledoc """
  The contract of `Forge.Git.Backend`: **one suite that runs against both implementations**
  (`docs/design/testing.md` § Seams). `Forge.Git.MemoryContractTest` `use`s it in the unit tier, over
  `Forge.Git.Memory`; `Forge.Git.CliContractTest` in the end-to-end tier, over the git on the
  machine. Whatever an in-memory repository answers, git answers the same, and a test that finds
  the two different has found a defect in one of them.

  Every question is asked through the facade (`Forge.Git`) and every repository is written through
  the fixtures (`Forge.GitFixtures`, `Forge.ProjectFixtures`), which dispatch on the backend, so
  the fixtures are contract-tested too. **Commit ids are never compared across implementations**:
  a test compares what a commit says, or an id with another id of the same repository.
  """

  # A contract suite is a block of tests that each using module compiles in its own tier.
  defmacro __using__(_opts) do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias Forge.Git
      alias Forge.GitFixtures
      alias Forge.ProjectFixtures

      @pointer "version https://git-lfs.github.com/spec/v1\n" <>
                 "oid sha256:#{String.duplicate("ab", 32)}\n" <> "size 12345\n"

      setup do
        repo =
          GitFixtures.seeded_repo(%{
            "a.txt" => "one\n",
            "dir/b.txt" => "bee\n",
            "dir/sub/c.txt" => "see\n",
            "lfs.bin" => @pointer
          })

        {:ok, repo: repo, base: head!(repo)}
      end

      defp head!(repo) do
        {:ok, sha} = Git.resolve(repo, "main")
        sha
      end

      defp commit(repo, files, message \\ "change"),
        do: GitFixtures.commit_to(repo, "main", files, message)

      defp names(entries), do: entries |> Enum.map(& &1.name) |> Enum.sort()

      # Resolving ------------------------------------------------------------------------------

      test "resolve answers a branch, a full ref name, a sha and the parents of one", %{
        repo: repo,
        base: base
      } do
        assert {:ok, ^base} = Git.resolve(repo, "main")
        assert {:ok, ^base} = Git.resolve(repo, "refs/heads/main")
        assert {:ok, ^base} = Git.resolve(repo, base)
        second = commit(repo, %{"a.txt" => "two\n"})
        third = commit(repo, %{"a.txt" => "three\n"})
        assert {:ok, ^third} = Git.resolve(repo, "main")
        assert {:ok, ^second} = Git.resolve(repo, "main^")
        assert {:ok, ^base} = Git.resolve(repo, "main~2")
        assert {:ok, ^base} = Git.resolve(repo, "main^^")
        assert {:ok, ^third} = Git.resolve(repo, "refs/heads/main^{commit}")
      end

      test "resolve says which ref it could not find", %{repo: repo} do
        assert {:error, {:unknown_ref, "nope"}} = Git.resolve(repo, "nope")
        assert {:error, {:unknown_ref, "refs/heads/nope"}} = Git.resolve(repo, "refs/heads/nope")
        assert {:error, {:unknown_ref, "main^^"}} = Git.resolve(repo, "main^^")
        assert {:error, {:unknown_ref, "main~5"}} = Git.resolve(repo, "main~5")
        sha = String.duplicate("e", 40)
        assert {:error, {:unknown_ref, ^sha}} = Git.resolve(repo, sha)
      end

      # Content at a commit ----------------------------------------------------------------------

      test "show, blob_size and exists? read a file at a commit", %{repo: repo, base: base} do
        assert {:ok, "bee\n"} = Git.show(repo, base, "dir/b.txt")
        assert {:ok, "bee\n"} = Git.show(repo, "main", "dir/b.txt")
        assert {:ok, 4} = Git.blob_size(repo, base, "dir/b.txt")
        assert Git.exists?(repo, base, "dir/b.txt")
        assert Git.exists?(repo, base, "dir")
        refute Git.exists?(repo, base, "dir/nope.txt")
        assert {:error, :not_found} = Git.show(repo, base, "nope")
        assert {:error, :not_found} = Git.show(repo, "nope", "a.txt")
        assert {:error, :not_found} = Git.blob_size(repo, base, "nope")
      end

      test "blob_size is not found for a directory and show sees a commit, not the branch's tip",
           %{
             repo: repo,
             base: base
           } do
        assert {:error, :not_found} = Git.blob_size(repo, base, "dir")
        commit(repo, %{"a.txt" => "changed\n"})
        assert {:ok, "one\n"} = Git.show(repo, base, "a.txt")
        assert {:ok, "changed\n"} = Git.show(repo, "main", "a.txt")
      end

      test "a file's bytes come back as they were written", %{repo: repo} do
        content = <<0, 255, 10, 13, 200>> <> "é\n"
        sha = commit(repo, %{"odd.bin" => content, "résumé.md" => "x\n"})
        assert {:ok, ^content} = Git.show(repo, sha, "odd.bin")
        assert {:ok, 8} = Git.blob_size(repo, sha, "odd.bin")
        assert {:ok, "x\n"} = Git.show(repo, sha, "résumé.md")
      end

      test "ls_dir lists what is directly in a directory", %{repo: repo, base: base} do
        {:ok, root} = Git.ls_dir(repo, base, "")
        assert "a.txt" in names(root)
        assert "dir" in names(root)
        refute "b.txt" in names(root)

        {:ok, dir} = Git.ls_dir(repo, base, "dir")

        assert [
                 %{name: "b.txt", path: "dir/b.txt", kind: :blob, bytes: 4, lfs: nil},
                 %{name: "sub", path: "dir/sub", kind: :tree, bytes: nil, lfs: nil}
               ] = dir

        assert {:ok, [%{path: "dir/sub/c.txt", bytes: 4}]} = Git.ls_dir(repo, base, "dir/sub")
        assert {:ok, []} = Git.ls_dir(repo, base, "nope")
        assert {:ok, []} = Git.ls_dir(repo, base, "a.txt")
      end

      test "ls_dir marks a Git LFS pointer with the size of what it stands for", %{
        repo: repo,
        base: base
      } do
        {:ok, root} = Git.ls_dir(repo, base, "")
        assert %{lfs: 12_345, kind: :blob} = Enum.find(root, &(&1.name == "lfs.bin"))
        assert %{lfs: nil} = Enum.find(root, &(&1.name == "a.txt"))
        refute Enum.any?(root, &Map.has_key?(&1, :object))
      end

      test "ls_dir answers an unknown commit with an error", %{repo: repo} do
        assert {:error, _reason} = Git.ls_dir(repo, String.duplicate("e", 40), "")
      end

      test "ls_paths gives a file as itself and a path ending in a slash as what is inside it", %{
        repo: repo,
        base: base
      } do
        {:ok, entries} = Git.ls_paths(repo, base, ["a.txt", "dir/"])
        assert [%{path: "a.txt"}, %{path: "dir/b.txt"}, %{path: "dir/sub"}] = entries
        assert Enum.all?(entries, &(is_binary(&1.object) and byte_size(&1.object) == 40))
        assert [%{kind: :blob, bytes: 4}, %{kind: :tree, bytes: nil}] = tl(Enum.drop(entries, 0))
        assert {:ok, [%{path: "dir", kind: :tree}]} = Git.ls_paths(repo, base, ["dir"])
        assert {:ok, []} = Git.ls_paths(repo, base, ["nope", "nope/"])
        assert {:ok, [%{path: "dir/sub/c.txt"}]} = Git.ls_paths(repo, base, ["dir/sub/c.txt"])
      end

      test "a blob's id is git's own, in both implementations", %{repo: repo, base: base} do
        {:ok, [%{object: object}]} = Git.ls_paths(repo, base, ["dir/b.txt"])
        # `printf 'bee\n' | git hash-object --stdin`
        assert object == "af9c6fd168ea28cf99aa2c2dd9057a8b720e2262"
        assert [^object] = Git.small_blobs(repo, [object])
      end

      test "small_blobs keeps the blobs under 1024 bytes, in the order asked", %{
        repo: repo,
        base: base
      } do
        big = String.duplicate("x", 2000)
        sha = commit(repo, %{"big.txt" => big})
        {:ok, [%{object: small}]} = Git.ls_paths(repo, base, ["a.txt"])
        {:ok, [%{object: large}]} = Git.ls_paths(repo, sha, ["big.txt"])
        {:ok, [%{object: tree}]} = Git.ls_paths(repo, base, ["dir"])
        absent = String.duplicate("0", 40)
        assert [^small] = Git.small_blobs(repo, [large, small, tree, absent])
        assert [] = Git.small_blobs(repo, [])
      end

      # The repository ------------------------------------------------------------------------

      test "empty_tree is git's empty tree, and a root commit can stand on it", %{repo: repo} do
        assert {:ok, "4b825dc642cb6eb9a060e54bf8d69288fbee4904"} = Git.empty_tree(repo)

        assert {:ok, "4b825dc642cb6eb9a060e54bf8d69288fbee4904"} =
                 Git.empty_tree(repo, write: true)
      end

      test "create_repository makes a repository whose default branch has a first commit" do
        path = Path.join(GitFixtures.tmp_dir("new"), "project.git")
        project = %Forge.Projects.Project{default_branch: "trunk", name: "p"}
        assert :ok = Git.create_repository(path, project)
        assert {:ok, ["trunk"]} = Git.branches(path)
        assert {:ok, sha} = Git.resolve(path, "trunk")
        assert {:error, :no_parent} = Git.parent(path, sha)

        assert {:ok, %{commits: [%{subject: "Empty", author: "forge"}]}} =
                 Git.history(path, "trunk", 0, 5)

        assert :ok = Git.create_repository(path, project)
        assert {:ok, ^sha} = Git.resolve(path, "trunk")
      end

      test "install_hooks records the default branch where the hooks read it, and may be repeated" do
        path = Path.join(GitFixtures.tmp_dir("new"), "project.git")
        project = %Forge.Projects.Project{default_branch: "trunk", name: "p"}
        assert :ok = Git.create_repository(path, project)
        assert {:ok, "trunk"} = Git.config_get(path, "forge.defaultBranch")

        moved = %{project | default_branch: "main"}
        assert :ok = Git.install_hooks(path, moved)
        assert :ok = Git.install_hooks(path, moved)
        assert {:ok, "main"} = Git.config_get(path, "forge.defaultBranch")
      end

      test "ensure_initial_commit leaves a branch that is there, and makes one that is not" do
        path = Path.join(GitFixtures.tmp_dir("new"), "project.git")
        assert :ok = Git.init_bare(path)
        assert {:ok, []} = Git.branches(path)
        assert :ok = Git.ensure_initial_commit(path, "main")
        {:ok, sha} = Git.resolve(path, "main")
        assert :ok = Git.ensure_initial_commit(path, "main")
        assert {:ok, ^sha} = Git.resolve(path, "main")
        assert :ok = Git.init_bare(path)
        assert {:ok, ["main"]} = Git.branches(path)
      end

      test "valid_branch_name? is git's check-ref-format" do
        for name <- ["main", "ticket/3", "feat/a-b_c", "v1.2", "é", "a@b", "@", "a/b/c", "x.y/z"] do
          assert Git.valid_branch_name?(name), "#{inspect(name)} is valid"
        end

        for name <- [
              "",
              "-x",
              "a..b",
              "a b",
              "a~b",
              "a^b",
              "a:b",
              "a?b",
              "a*b",
              "a[b",
              "/a",
              "a/",
              "a//b",
              "a.",
              ".a",
              "a/.b",
              "a.lock",
              "a/b.lock",
              "a@{b",
              "a\\b",
              "a\tb",
              "a\x7fb"
            ] do
          refute Git.valid_branch_name?(name), "#{inspect(name)} is not valid"
        end
      end

      # Branch tips -----------------------------------------------------------------------------

      test "branches are the short names under refs/heads, sorted", %{repo: repo, base: base} do
        assert {:ok, ["main"]} = Git.branches(repo)
        assert :ok = Git.create_branch(repo, "ticket/2", base)
        assert :ok = Git.create_branch(repo, "ticket/10", "main")
        assert :ok = Git.pin(repo, "refs/forge/approved/2", base)
        assert {:ok, ["main", "ticket/10", "ticket/2"]} = Git.branches(repo)
        assert Git.branch_exists?(repo, "ticket/2")
        refute Git.branch_exists?(repo, "ticket/3")
        refute Git.branch_exists?(repo, "forge/approved/2")
      end

      test "create_branch fails for a branch that is there, a bad name and a bad commit", %{
        repo: repo,
        base: base
      } do
        assert :ok = Git.create_branch(repo, "work", base)
        assert {:error, _} = Git.create_branch(repo, "work", base)
        assert {:error, _} = Git.create_branch(repo, "bad name", base)
        assert {:error, _} = Git.create_branch(repo, "other", String.duplicate("e", 40))
        assert {:error, _} = Git.create_branch(repo, "work/sub", base)
        assert {:error, _} = Git.create_branch(repo, "main/sub", base)
        refute Git.branch_exists?(repo, "other")
      end

      test "move_branch is a compare-and-swap", %{repo: repo, base: base} do
        second = commit(repo, %{"a.txt" => "two\n"})
        assert :ok = Git.create_branch(repo, "work", base)
        assert {:error, _} = Git.move_branch(repo, "work", second, second)
        assert {:ok, ^base} = Git.resolve(repo, "work")
        assert :ok = Git.move_branch(repo, "work", second, base)
        assert {:ok, ^second} = Git.resolve(repo, "work")

        # already at the new value: not an error, so a move whose transaction rolled back can be made again
        assert :ok = Git.move_branch(repo, "work", second, base)
        assert {:error, _} = Git.move_branch(repo, "work", String.duplicate("e", 40), second)
        assert {:ok, ^second} = Git.resolve(repo, "work")
      end

      test "delete_branch removes a branch and is not an error for one that is not there", %{
        repo: repo,
        base: base
      } do
        assert :ok = Git.create_branch(repo, "work", base)
        assert :ok = Git.delete_branch(repo, "work")
        refute Git.branch_exists?(repo, "work")
        assert :ok = Git.delete_branch(repo, "work")
        assert Git.branch_exists?(repo, "main")
      end

      test "a pinned commit stays reachable when its branch is gone", %{repo: repo, base: base} do
        second = commit(repo, %{"a.txt" => "two\n"})
        assert :ok = Git.create_branch(repo, "work", second)
        assert Git.reachable?(repo, second)
        assert :ok = Git.move_branch(repo, "main", base, second)
        assert Git.reachable?(repo, second)
        assert :ok = Git.delete_branch(repo, "work")
        refute Git.reachable?(repo, second)
        assert :ok = Git.pin(repo, "refs/forge/approved/1", second)
        assert Git.reachable?(repo, second)
        assert Git.reachable?(repo, base)
        refute Git.reachable?(repo, String.duplicate("e", 40))
        refute Git.reachable?(repo, "no such thing")
      end

      test "pin refuses a commit that is not there", %{
        repo: repo,
        base: base
      } do
        assert {:error, _} = Git.pin(repo, "refs/forge/approved/1", String.duplicate("e", 40))
      end

      test "push_internal moves a ref forward, refuses what is not a fast-forward and honours a lease",
           %{repo: repo, base: base} do
        second = commit(repo, %{"a.txt" => "two\n"})
        assert :ok = Git.push_internal(repo, "#{second}:refs/heads/work")
        assert {:ok, ^second} = Git.resolve(repo, "work")
        assert :ok = Git.push_internal(repo, "refs/heads/main:refs/heads/work")
        assert {:error, _} = Git.push_internal(repo, "#{base}:refs/heads/work")
        assert {:ok, ^second} = Git.resolve(repo, "work")
        # a lease that holds lets a push that is not a fast-forward replace the ref
        assert :ok =
                 Git.push_internal(repo, "#{base}:refs/heads/work",
                   lease: {"refs/heads/work", second}
                 )

        assert {:ok, ^base} = Git.resolve(repo, "work")
        # one that does not hold refuses it
        assert {:error, _} =
                 Git.push_internal(repo, "#{second}:refs/heads/work",
                   lease: {"refs/heads/work", second}
                 )

        assert {:ok, ^base} = Git.resolve(repo, "work")
        assert {:error, _} = Git.push_internal(repo, "#{String.duplicate("e", 40)}:refs/heads/x")
      end

      # History ---------------------------------------------------------------------------------

      test "commits_since and log read a branch's own commits, newest first", %{
        repo: repo,
        base: base
      } do
        one = commit(repo, %{"a.txt" => "two\n"}, "second\n\nwith a body")
        two = commit(repo, %{"b.txt" => "x\n"}, "third")
        assert {:ok, [^two, ^one]} = Git.commits_since(repo, base, "main")
        assert {:ok, []} = Git.commits_since(repo, "main", base)
        assert {:ok, []} = Git.commits_since(repo, "main", "main")

        assert {:ok, [%{sha: ^two, subject: "third", author: "t", at: %DateTime{}}, second]} =
                 Git.log(repo, base, "main")

        assert %{sha: ^one, subject: "second"} = second

        assert {:ok, [%{sha: ^two}, %{sha: ^one}]} =
                 Git.log(repo, base, "main", first_parent: true)
      end

      test "a subject is the first paragraph on one line", %{repo: repo, base: base} do
        commit(repo, %{"a.txt" => "two\n"}, "one\ntwo words\n\nbody")
        assert {:ok, [%{subject: "one two words"}]} = Git.log(repo, base, "main")
      end

      test "a subject and an author that are not UTF-8 are read as text, with U+FFFD", %{
        repo: repo,
        base: base
      } do
        # Not `commit/3`: git converts a Latin-1 message to UTF-8 when it writes one
        # (`GitFixtures.raw_commit_to/4`).
        sha = GitFixtures.raw_commit_to(repo, "main", "Pr\xFCfung roh", "M\xFCller")

        assert {:ok, [%{sha: ^sha, subject: "Pr\uFFFDfung roh", author: "M\uFFFDller", at: at}]} =
                 Git.log(repo, base, "main")

        assert at.year >= 2023

        assert {:ok,
                %{commits: [%{sha: ^sha, subject: "Pr\uFFFDfung roh", author: "M\uFFFDller"} | _]}} =
                 Git.history(repo, "main", 0, 5)
      end

      test "commits_since and log say when a revision is not there", %{repo: repo, base: base} do
        assert {:error, {_, _}} = Git.commits_since(repo, base, "nope")
        assert {:error, {_, _}} = Git.commits_since(repo, "nope", "main")
        assert {:error, {_, _}} = Git.log(repo, base, "nope")
      end

      test "history pages through a ref's own commits", %{repo: repo, base: base} do
        shas = for n <- 1..5, do: commit(repo, %{"n.txt" => "#{n}\n"}, "commit #{n}")
        newest_first = Enum.reverse(shas) ++ [base]

        assert {:ok, %{commits: page, more: true}} = Git.history(repo, "main", 0, 2)
        assert Enum.map(page, & &1.sha) == Enum.take(newest_first, 2)
        assert {:ok, %{commits: page, more: true}} = Git.history(repo, "main", 2, 2)
        assert Enum.map(page, & &1.sha) == newest_first |> Enum.drop(2) |> Enum.take(2)
        assert {:ok, %{commits: page, more: false}} = Git.history(repo, "main", 4, 2)
        assert Enum.map(page, & &1.sha) == Enum.drop(newest_first, 4)
        assert {:ok, %{commits: [], more: false}} = Git.history(repo, "main", 10, 2)
        assert {:error, {_, _}} = Git.history(repo, "nope", 0, 2)
      end

      test "history of a path is the commits that changed it", %{repo: repo, base: base} do
        one = commit(repo, %{"a.txt" => "two\n"}, "touch a")
        _other = commit(repo, %{"b.txt" => "x\n"}, "touch b")
        three = commit(repo, %{"a.txt" => "three\n"}, "touch a again")
        assert {:ok, %{commits: page}} = Git.history(repo, "main", 0, 10, "a.txt")
        assert Enum.map(page, & &1.sha) == [three, one, base]

        assert {:ok, %{commits: [%{subject: "touch b"}]}} =
                 Git.history(repo, "main", 0, 10, "b.txt")

        assert {:ok, %{commits: [], more: false}} = Git.history(repo, "main", 0, 10, "nope.txt")
      end

      test "log and commits_since read a history with a merge in it by the commits' dates", %{
        repo: repo,
        base: base
      } do
        # The two sides' dates interleave, and the side's are newer than the trunk's second.
        :ok = Git.create_branch(repo, "side", base)

        write = fn branch, path, days ->
          ProjectFixtures.commit_files!(repo, branch, %{path => "x\n"},
            author: "t",
            days_ago: days,
            message: path
          )
        end

        m1 = write.("main", "m1", 8)
        m2 = write.("main", "m2", 7)
        s1 = write.("side", "s1", 6)
        s2 = write.("side", "s2", 5)
        {:ok, tree} = Git.merge_tree(repo, m2, s2)
        {:ok, merge} = Git.commit_tree(repo, tree, [m2, s2], "merge", {"alice", "a@example.test"})
        :ok = Git.move_branch(repo, "main", merge, m2)

        assert {:ok, [^merge, ^s2, ^s1, ^m2, ^m1]} = Git.commits_since(repo, base, "main")

        assert {:ok, [%{sha: ^merge}, %{sha: ^s2}, %{sha: ^s1}, %{sha: ^m2}, %{sha: ^m1}]} =
                 Git.log(repo, base, "main")

        assert {:ok, [%{sha: ^merge}, %{sha: ^m2}, %{sha: ^m1}]} =
                 Git.log(repo, base, "main", first_parent: true)
      end

      test "parent is the first parent, and a root commit has none", %{repo: repo, base: base} do
        one = commit(repo, %{"a.txt" => "two\n"})
        assert {:ok, ^base} = Git.parent(repo, one)
        assert {:error, :no_parent} = Git.parent(repo, base)
        assert {:error, :no_parent} = Git.parent(repo, String.duplicate("e", 40))
      end

      test "ancestor? and merge_base", %{repo: repo, base: base} do
        one = commit(repo, %{"a.txt" => "two\n"})
        assert :ok = Git.create_branch(repo, "side", base)
        side = GitFixtures.commit_to(repo, "side", %{"c.txt" => "c\n"}, "side")
        assert Git.ancestor?(repo, base, one)
        assert Git.ancestor?(repo, one, one)
        refute Git.ancestor?(repo, one, base)
        refute Git.ancestor?(repo, one, side)
        refute Git.ancestor?(repo, "nope", one)
        refute Git.ancestor?(repo, one, "nope")
        assert {:ok, ^base} = Git.merge_base(repo, "main", "side")
        assert {:ok, ^base} = Git.merge_base(repo, side, one)
        assert {:ok, ^one} = Git.merge_base(repo, one, "main")
        assert {:error, _} = Git.merge_base(repo, "main", "nope")
      end

      test "merge_base of a commit the repository does not have is an error", %{repo: repo} do
        other = GitFixtures.seeded_repo(%{"z.txt" => "z\n"})
        {:ok, theirs} = Git.resolve(other, "main")
        assert {:error, _} = Git.merge_base(repo, "main", theirs)
      end

      # The repository's own configuration -----------------------------------------------------

      test "config is read, set, listed by a pattern and removed by section", %{repo: repo} do
        mirror_urls = ~S(^forge\.mirror\.[a-z0-9-]+\.url$)

        assert :error = Git.config_get(repo, "forge.mirror.a.url")
        assert [] = Git.config_list(repo, mirror_urls)

        assert :ok = Git.config_put(repo, "forge.mirror.a.url", "https://example.test/a.git")
        assert :ok = Git.config_put(repo, "forge.mirror.b.url", "https://example.test/b.git")
        assert :ok = Git.config_put(repo, "forge.mirror.a.refs", "main")

        assert {:ok, "https://example.test/a.git"} = Git.config_get(repo, "forge.mirror.a.url")
        assert {:ok, "main"} = Git.config_get(repo, "forge.mirror.a.refs")

        assert [
                 {"forge.mirror.a.url", "https://example.test/a.git"},
                 {"forge.mirror.b.url", "https://example.test/b.git"}
               ] = Git.config_list(repo, mirror_urls)

        # Setting nothing removes the key, and a key that was never set is no error.
        assert :ok = Git.config_put(repo, "forge.mirror.a.refs", nil)
        assert :ok = Git.config_put(repo, "forge.mirror.never.set", nil)
        assert :error = Git.config_get(repo, "forge.mirror.a.refs")

        # A section goes whole, and one that is not there is no error either.
        assert :ok = Git.config_remove_section(repo, "forge.mirror.a")
        assert :ok = Git.config_remove_section(repo, "forge.mirror.a")
        assert :error = Git.config_get(repo, "forge.mirror.a.url")
        assert [{"forge.mirror.b.url", _}] = Git.config_list(repo, mirror_urls)
      end

      # Merging --------------------------------------------------------------------------------

      defp diverge(repo, base, main_files, side_files) do
        :ok = Git.create_branch(repo, "side", base)
        side = GitFixtures.commit_to(repo, "side", side_files, "side")
        main = commit(repo, main_files, "main")
        {main, side}
      end

      test "merge_tree and commit_tree make a merge of two branches that touched other files", %{
        repo: repo,
        base: base
      } do
        {main, side} = diverge(repo, base, %{"main.txt" => "m\n"}, %{"side.txt" => "s\n"})

        assert {:ok, tree} = Git.merge_tree(repo, main, side)

        assert {:ok, merge} =
                 Git.commit_tree(
                   repo,
                   tree,
                   [main, side],
                   "Merge side\n",
                   {"alice", "a@example.test"}
                 )

        assert :ok = Git.move_branch(repo, "main", merge, main)

        assert {:ok, "m\n"} = Git.show(repo, merge, "main.txt")
        assert {:ok, "s\n"} = Git.show(repo, merge, "side.txt")
        assert {:ok, "one\n"} = Git.show(repo, merge, "a.txt")
        assert {:ok, ^main} = Git.resolve(repo, merge <> "^1")
        assert {:ok, ^side} = Git.resolve(repo, merge <> "^2")
        assert {:ok, ^main} = Git.parent(repo, merge)
        assert Git.ancestor?(repo, side, "main")
      end

      test "merging a branch that did nothing, or the same thing, is the other's tree", %{
        repo: repo,
        base: base
      } do
        {main, side} = diverge(repo, base, %{"same.txt" => "x\n"}, %{"same.txt" => "x\n"})
        assert {:ok, tree} = Git.merge_tree(repo, main, side)
        assert {:ok, ^tree} = Git.merge_tree(repo, main, base)
      end

      test "merge_tree names the paths two branches could not agree on", %{repo: repo, base: base} do
        {main, side} = diverge(repo, base, %{"x.txt" => "m\n"}, %{"x.txt" => "s\n"})
        assert {:conflict, ["x.txt"]} = Git.merge_tree(repo, main, side)
      end

      test "merge_tree reports a file one branch changed and the other deleted", %{
        repo: repo,
        base: base
      } do
        {main, side} = diverge(repo, base, %{"a.txt" => "uno\n"}, %{"a.txt" => nil})
        assert {:conflict, ["a.txt"]} = Git.merge_tree(repo, main, side)
      end

      # A file both branches changed is merged line by line, and a conflict is a change of one side
      # that overlaps or touches a change of the other.
      defp long_text(changes \\ %{}) do
        for n <- 1..20, into: "" do
          Map.get(changes, n, "line#{String.pad_leading("#{n}", 2, "0")}\n")
        end
      end

      defp long_base(repo), do: commit(repo, %{"long.txt" => long_text()}, "long")

      defp merged_long(repo, main, side) do
        {:ok, tree} = Git.merge_tree(repo, main, side)
        {:ok, merge} = Git.commit_tree(repo, tree, [main, side], "Merge\n", nil)
        {:ok, text} = Git.show(repo, merge, "long.txt")
        text
      end

      test "merge_tree merges the lines of a file both branches changed far apart", %{repo: repo} do
        base = long_base(repo)

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text(%{3 => "main three\n"})},
            %{"long.txt" => long_text(%{15 => "side fifteen\n"})}
          )

        assert merged_long(repo, main, side) ==
                 long_text(%{3 => "main three\n", 15 => "side fifteen\n"})
      end

      test "merge_tree keeps apart two changes with a line between them", %{repo: repo} do
        base = long_base(repo)

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text(%{5 => "main five\n"})},
            %{"long.txt" => long_text(%{7 => "side seven\n"})}
          )

        assert merged_long(repo, main, side) ==
                 long_text(%{5 => "main five\n", 7 => "side seven\n"})
      end

      test "merge_tree takes a change both branches made once", %{repo: repo} do
        base = long_base(repo)
        same = %{4 => "both four\n"}

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text(Map.put(same, 12, "main twelve\n"))},
            %{"long.txt" => long_text(Map.put(same, 18, "side eighteen\n"))}
          )

        assert merged_long(repo, main, side) ==
                 long_text(Map.merge(same, %{12 => "main twelve\n", 18 => "side eighteen\n"}))
      end

      test "merge_tree conflicts two changes that touch", %{repo: repo} do
        base = long_base(repo)

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text(%{5 => "main five\n"})},
            %{"long.txt" => long_text(%{6 => "side six\n"})}
          )

        assert {:conflict, ["long.txt"]} = Git.merge_tree(repo, main, side)
      end

      test "merge_tree conflicts two changes of one line", %{repo: repo} do
        base = long_base(repo)

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text(%{9 => "main nine\n"})},
            %{"long.txt" => long_text(%{9 => "side nine\n"})}
          )

        assert {:conflict, ["long.txt"]} = Git.merge_tree(repo, main, side)
      end

      test "merge_tree conflicts two different lines added at the end", %{repo: repo} do
        base = long_base(repo)

        {main, side} =
          diverge(
            repo,
            base,
            %{"long.txt" => long_text() <> "main last\n"},
            %{"long.txt" => long_text() <> "side last\n"}
          )

        assert {:conflict, ["long.txt"]} = Git.merge_tree(repo, main, side)
      end

      test "merge_tree of a commit that is not there is an error", %{repo: repo, base: base} do
        assert {:error, {_, _}} = Git.merge_tree(repo, base, "nope")
      end

      test "commit_tree records who wrote the commit, and the platform when nobody did", %{
        repo: repo,
        base: base
      } do
        {:ok, tree} = Git.merge_tree(repo, base, base)

        assert {:ok, sha} =
                 Git.commit_tree(repo, tree, [base], "by alice\n", {"alice", "a@example.test"})

        assert {:ok, [%{sha: ^sha, subject: "by alice", author: "alice"}]} =
                 Git.log(repo, base, sha)

        assert {:ok, other} = Git.commit_tree(repo, tree, [base], "by the engine\n", nil)
        assert {:ok, [%{author: "forge"}]} = Git.log(repo, base, other)
      end

      test "commit_tree refuses a tree or a parent that is not there", %{repo: repo, base: base} do
        {:ok, tree} = Git.merge_tree(repo, base, base)
        missing = String.duplicate("0", 40)
        assert {:error, {_, _}} = Git.commit_tree(repo, missing, [base], "x\n", nil)
        assert {:error, {_, _}} = Git.commit_tree(repo, tree, [missing], "x\n", nil)
      end

      # Changes between two commits ---------------------------------------------------------------

      test "diff_stat counts the lines a change added and removed, per file", %{
        repo: repo,
        base: base
      } do
        head =
          commit(repo, %{
            "a.txt" => "one\ntwo\nthree\n",
            "dir/b.txt" => "bee\nbee\n",
            "new.txt" => "x\ny\nz\n",
            "empty.txt" => "",
            "bin.dat" => <<0, 1, 2, 3>>,
            "résumé.md" => "r\n"
          })

        assert {:ok, stat} = Git.diff_stat(repo, base, head)

        assert stat == [
                 {"a.txt", 2, 0},
                 {"bin.dat", :binary, :binary},
                 {"dir/b.txt", 1, 0},
                 {"empty.txt", 0, 0},
                 {"new.txt", 3, 0},
                 {"résumé.md", 1, 0}
               ]

        assert {:ok, []} = Git.diff_stat(repo, head, head)
      end

      test "diff_stat counts a replaced line as one added and one removed", %{
        repo: repo,
        base: base
      } do
        head = commit(repo, %{"a.txt" => "uno\n", "dir/sub/c.txt" => nil})
        assert {:ok, [{"a.txt", 1, 1}, {"dir/sub/c.txt", 0, 1}]} = Git.diff_stat(repo, base, head)
      end

      test "diff_stat counts a last line with no newline as a line", %{repo: repo, base: base} do
        head = commit(repo, %{"a.txt" => "one"})
        assert {:ok, [{"a.txt", 1, 1}]} = Git.diff_stat(repo, base, head)
      end

      # The patch text is what the API and a job's `changeset` input carry, so both implementations
      # are held to git's own bytes. `Forge.Git.Memory.Patch` refuses what it cannot print exactly
      # (a change a line could slide in, a path git quotes), asserted in `Forge.Git.MemoryTest`.
      defp blob7(content) do
        :crypto.hash(:sha, "blob #{byte_size(content)}\0" <> content)
        |> Base.encode16(case: :lower)
        |> binary_part(0, 7)
      end

      test "diff is git's patch for a modified, an added and an empty file", %{
        repo: repo,
        base: base
      } do
        head =
          commit(repo, %{
            "a.txt" => "one\ntwo\nthree\n",
            "new.txt" => "n1\nn2\n",
            "empty.txt" => ""
          })

        assert {:ok, patch} = Git.diff(repo, base, head)

        assert patch ==
                 "diff --git a/a.txt b/a.txt\n" <>
                   "index #{blob7("one\n")}..#{blob7("one\ntwo\nthree\n")} 100644\n" <>
                   "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,3 @@\n one\n+two\n+three\n" <>
                   "diff --git a/empty.txt b/empty.txt\nnew file mode 100644\n" <>
                   "index 0000000..#{blob7("")}\n" <>
                   "diff --git a/new.txt b/new.txt\nnew file mode 100644\n" <>
                   "index 0000000..#{blob7("n1\nn2\n")}\n" <>
                   "--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1,2 @@\n+n1\n+n2\n"
      end

      test "diff prints a deleted file and a replaced line", %{repo: repo, base: base} do
        head = commit(repo, %{"dir/sub/c.txt" => nil, "a.txt" => "uno\n"})

        assert {:ok, patch} = Git.diff(repo, base, head)

        assert patch ==
                 "diff --git a/a.txt b/a.txt\n" <>
                   "index #{blob7("one\n")}..#{blob7("uno\n")} 100644\n" <>
                   "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-one\n+uno\n" <>
                   "diff --git a/dir/sub/c.txt b/dir/sub/c.txt\ndeleted file mode 100644\n" <>
                   "index #{blob7("see\n")}..0000000\n" <>
                   "--- a/dir/sub/c.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-see\n"
      end

      test "diff says a binary file differs, marks a missing last newline, and is narrowed by paths",
           %{repo: repo, base: base} do
        head = commit(repo, %{"bin.dat" => <<0, 1, 2, 3>>, "a.txt" => "one"})

        assert {:ok, patch} = Git.diff(repo, base, head)

        assert patch ==
                 "diff --git a/a.txt b/a.txt\n" <>
                   "index #{blob7("one\n")}..#{blob7("one")} 100644\n" <>
                   "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-one\n+one\n\\ No newline at end of file\n" <>
                   "diff --git a/bin.dat b/bin.dat\nnew file mode 100644\n" <>
                   "index 0000000..#{blob7(<<0, 1, 2, 3>>)}\n" <>
                   "Binary files /dev/null and b/bin.dat differ\n"

        assert {:ok, only} = Git.diff(repo, base, head, ["bin.dat"])
        assert only =~ "diff --git a/bin.dat b/bin.dat"
        refute only =~ "a/a.txt"
      end

      test "diff keeps changes apart that are far from each other, and names the function above",
           %{repo: repo} do
        before = Enum.map_join(1..30, &"l#{&1}\n")
        first = commit(repo, %{"big.txt" => before})

        second =
          commit(
            repo,
            %{
              "big.txt" =>
                Enum.map_join(1..30, &if(&1 in [3, 25], do: "X#{&1}\n", else: "l#{&1}\n"))
            }
          )

        assert {:ok, patch} = Git.diff(repo, first, second)

        assert patch ==
                 "diff --git a/big.txt b/big.txt\n" <>
                   "index #{blob7(before)}..#{blob7(Enum.map_join(1..30, &if(&1 in [3, 25], do: "X#{&1}\n", else: "l#{&1}\n")))} 100644\n" <>
                   "--- a/big.txt\n+++ b/big.txt\n" <>
                   "@@ -1,6 +1,6 @@\n l1\n l2\n-l3\n+X3\n l4\n l5\n l6\n" <>
                   "@@ -22,7 +22,7 @@ l21\n l22\n l23\n l24\n-l25\n+X25\n l26\n l27\n l28\n"
      end

      test "diff of a commit with itself is empty, and of a commit that is not there an error", %{
        repo: repo,
        base: base
      } do
        assert {:ok, ""} = Git.diff(repo, base, base)
        assert {:error, {_, _}} = Git.diff(repo, base, "nope")
      end

      test "diff_stat is an error for a commit that is not there", %{repo: repo, base: base} do
        assert {:error, {_, _}} = Git.diff_stat(repo, base, "nope")
      end

      test "changed_paths lists the paths that changed, narrowed by a pathspec", %{
        repo: repo,
        base: base
      } do
        head =
          commit(repo, %{"a.txt" => "two\n", "dir/b.txt" => "ok\n", "dir/sub/new.txt" => "n\n"})

        assert {:ok, ["a.txt", "dir/b.txt", "dir/sub/new.txt"]} =
                 Git.changed_paths(repo, base, head, [])

        assert {:ok, ["dir/b.txt", "dir/sub/new.txt"]} =
                 Git.changed_paths(repo, base, head, ["dir"])

        assert {:ok, ["dir/sub/new.txt"]} = Git.changed_paths(repo, base, head, ["dir/sub/"])
        assert {:ok, ["a.txt"]} = Git.changed_paths(repo, base, head, ["a.txt", "nope"])
        assert {:ok, []} = Git.changed_paths(repo, base, head, ["nope"])
        assert {:error, {_, _}} = Git.changed_paths(repo, base, "nope", [])
      end

      test "changed_paths with renames: false lists a removal and an addition each under its own path",
           %{repo: repo, base: base} do
        # `a.txt` moved as it was: git's default reading pairs the two as one rename.
        head = commit(repo, %{"a.txt" => nil, "moved.txt" => "one\n"})

        assert {:ok, ["a.txt", "moved.txt"]} =
                 Git.changed_paths(repo, base, head, [], renames: false)
      end

      test "lfs_changes lists the files where a side is a pointer, with what each stands for", %{
        repo: repo,
        base: base
      } do
        pointer = fn size ->
          "version https://git-lfs.github.com/spec/v1\noid sha256:#{String.duplicate("cd", 32)}\nsize #{size}\n"
        end

        head =
          commit(repo, %{
            "lfs.bin" => pointer.(99),
            "added.bin" => pointer.(7),
            "plain.txt" => "not a pointer\n"
          })

        assert {:ok, changes} = Git.lfs_changes(repo, base, head)
        assert changes == %{"lfs.bin" => {12_345, 99}, "added.bin" => {nil, 7}}

        gone = commit(repo, %{"lfs.bin" => nil})
        assert {:ok, %{"lfs.bin" => {99, nil}}} = Git.lfs_changes(repo, head, gone)
        assert {:ok, %{}} = Git.lfs_changes(repo, gone, gone)
      end

      # What the Files view reads ---------------------------------------------------------------

      test "with renames off, a moved file is a removal and an addition, in the list and the patch",
           %{repo: repo, base: base} do
        head = commit(repo, %{"dir/b.txt" => nil, "moved.txt" => "bee\n"})

        assert {:ok, [{"dir/b.txt", 0, 1}, {"moved.txt", 1, 0}]} =
                 Git.diff_stat(repo, base, head, renames: false)

        assert {:ok, patch} = Git.diff(repo, base, head, [], renames: false)
        assert patch =~ "deleted file mode 100644"
        assert patch =~ "new file mode 100644"
        refute patch =~ "rename from"
      end

      test "a path given to diff is literal: a star is a star", %{repo: repo, base: base} do
        head = commit(repo, %{"g*.txt" => "star\n", "gx.txt" => "ex\n"})

        assert {:ok, patch} = Git.diff(repo, base, head, ["g*.txt"])
        assert patch =~ "diff --git a/g*.txt b/g*.txt"
        refute patch =~ "gx.txt"
        assert {:ok, ""} = Git.diff(repo, base, head, ["g?.txt"])
        assert {:ok, ""} = Git.diff(repo, base, head, [":(glob)*.txt"])
      end

      test "max_bytes accepts a patch of exactly that size and refuses one byte more", %{
        repo: repo,
        base: base
      } do
        head = commit(repo, %{"a.txt" => "one\ntwo\n", "new.txt" => "n\n"})
        {:ok, patch} = Git.diff(repo, base, head)
        size = byte_size(patch)

        assert {:ok, ^patch} = Git.diff(repo, base, head, [], max_bytes: size)
        assert {:error, {:too_large, max}} = Git.diff(repo, base, head, [], max_bytes: size - 1)
        assert max == size - 1
        assert {:ok, ^patch} = Git.diff(repo, base, head, [], max_bytes: size + 1)
        assert {:error, {_, _}} = Git.diff(repo, base, "nope", [], max_bytes: 10)
      end

      defp numbered_lines(range, replace \\ %{}) do
        Enum.map_join(range, fn n -> Map.get(replace, n, "l#{n}") <> "\n" end)
      end

      test "hunks of a modified, an added and a deleted file", %{repo: repo, base: base} do
        head =
          commit(repo, %{"a.txt" => "uno\n", "new.txt" => "n1\nn2\n", "dir/sub/c.txt" => nil})

        assert {:ok, [{1, 1, 1, 1}]} = Git.hunks(repo, base, head, "a.txt")
        assert {:ok, [{0, 0, 1, 2}]} = Git.hunks(repo, base, head, "new.txt")
        assert {:ok, [{1, 1, 0, 0}]} = Git.hunks(repo, base, head, "dir/sub/c.txt")
        assert {:ok, []} = Git.hunks(repo, base, head, "dir/b.txt")
        assert {:ok, []} = Git.hunks(repo, base, head, "nope.txt")
        assert {:error, {_, _}} = Git.hunks(repo, base, "nope", "a.txt")
      end

      test "hunks of a pure insertion, a pure deletion and two separate changes", %{repo: repo} do
        first = commit(repo, %{"big.txt" => numbered_lines(1..30)})

        inserted =
          commit(repo, %{"big.txt" => numbered_lines(1..10) <> "NEW\n" <> numbered_lines(11..30)})

        assert {:ok, [{10, 0, 11, 1}]} = Git.hunks(repo, first, inserted, "big.txt")

        deleted =
          commit(repo, %{"big.txt" => numbered_lines(1..30) |> String.replace("l5\n", "")})

        assert {:ok, [{5, 1, 4, 0}]} = Git.hunks(repo, first, deleted, "big.txt")

        two = commit(repo, %{"big.txt" => numbered_lines(1..30, %{3 => "X3", 25 => "X25"})})
        assert {:ok, [{3, 1, 3, 1}, {25, 1, 25, 1}]} = Git.hunks(repo, first, two, "big.txt")

        many = commit(repo, %{"big.txt" => numbered_lines(1..30, %{3 => "A\nB\nC"})})
        assert {:ok, [{3, 1, 3, 3}]} = Git.hunks(repo, first, many, "big.txt")
      end

      test "hunks of a binary file and of an empty added file are none", %{repo: repo, base: base} do
        head = commit(repo, %{"bin.dat" => <<0, 1, 2>>, "empty.txt" => ""})
        assert {:ok, []} = Git.hunks(repo, base, head, "bin.dat")
        assert {:ok, []} = Git.hunks(repo, base, head, "empty.txt")
      end

      test "blob_lines reads a window of a file, and says whether more follows", %{repo: repo} do
        sha = commit(repo, %{"ten.txt" => Enum.map_join(1..10, &"line#{&1}\n")})

        assert {:ok, %{lines: ["line1", "line2", "line3", "line4"], more: true, binary: false}} =
                 Git.blob_lines(repo, sha, "ten.txt", 1, 4)

        assert {:ok, %{lines: ["line8", "line9", "line10"], more: false}} =
                 Git.blob_lines(repo, sha, "ten.txt", 8, 4)

        assert {:ok, %{lines: ["line7", "line8", "line9", "line10"], more: false}} =
                 Git.blob_lines(repo, sha, "ten.txt", 7, 4)

        assert {:ok, %{lines: ["line6", "line7", "line8", "line9"], more: true}} =
                 Git.blob_lines(repo, sha, "ten.txt", 6, 4)

        assert {:ok, %{lines: [], more: false}} = Git.blob_lines(repo, sha, "ten.txt", 11, 4)
      end

      test "blob_lines takes off a carriage return, and a last line with no newline is a line", %{
        repo: repo
      } do
        sha =
          commit(repo, %{
            "crlf.txt" => "a\r\nb\r\n",
            "bare.txt" => "a\nb",
            "blank.txt" => "a\n\n\nb\n",
            "empty.txt" => ""
          })

        assert {:ok, %{lines: ["a", "b"], more: false}} =
                 Git.blob_lines(repo, sha, "crlf.txt", 1, 5)

        assert {:ok, %{lines: ["a", "b"], more: false}} =
                 Git.blob_lines(repo, sha, "bare.txt", 1, 5)

        assert {:ok, %{lines: ["b"], more: false}} = Git.blob_lines(repo, sha, "bare.txt", 2, 5)
        assert {:ok, %{lines: ["a"], more: true}} = Git.blob_lines(repo, sha, "bare.txt", 1, 1)

        assert {:ok, %{lines: ["a", "", ""], more: true}} =
                 Git.blob_lines(repo, sha, "blank.txt", 1, 3)

        assert {:ok, %{lines: ["a"], more: true}} = Git.blob_lines(repo, sha, "blank.txt", 1, 1)

        assert {:ok, %{lines: [], more: false, binary: false}} =
                 Git.blob_lines(repo, sha, "empty.txt", 1, 5)
      end

      test "blob_lines of a file much longer than a read crosses its chunks whole", %{repo: repo} do
        sha = commit(repo, %{"long.txt" => Enum.map_join(1..60_000, &"line number #{&1}\n")})

        assert {:ok, %{lines: lines, more: true}} =
                 Git.blob_lines(repo, sha, "long.txt", 59_990, 5)

        assert lines == for(n <- 59_990..59_994, do: "line number #{n}")

        assert {:ok, %{lines: lines, more: false}} =
                 Git.blob_lines(repo, sha, "long.txt", 59_999, 10)

        assert lines == ["line number 59999", "line number 60000"]

        assert {:ok, %{lines: ["line number 1"], more: true}} =
                 Git.blob_lines(repo, sha, "long.txt", 1, 1)
      end

      test "blob_lines cuts a line past max_line_bytes, at a character, and marks it", %{
        repo: repo
      } do
        max = Git.max_line_bytes()
        mark = " … [line cut here]"
        exact = String.duplicate("a", max)

        sha =
          commit(repo, %{
            "cut.txt" =>
              Enum.join(
                [
                  "short",
                  exact,
                  exact <> "b",
                  exact <> "\r",
                  # A `\r` in the middle of a long line is not the one a line ends with.
                  exact <> "\rb",
                  "x" <> String.duplicate("é", max),
                  # Characters of three and four bytes, cut with two and three bytes of one inside the cut.
                  "xx" <> String.duplicate("€", max),
                  "x" <> String.duplicate("😀", max),
                  "last"
                ],
                "\n"
              ) <> "\n"
          })

        assert {:ok, %{lines: lines, more: false, binary: false}} =
                 Git.blob_lines(repo, sha, "cut.txt", 1, 12)

        assert lines == [
                 "short",
                 exact,
                 exact <> mark,
                 exact,
                 exact <> mark,
                 "x" <> String.duplicate("é", div(max, 2) - 1) <> mark,
                 "xx" <> String.duplicate("€", div(max - 2, 3)) <> mark,
                 "x" <> String.duplicate("😀", div(max - 1, 4)) <> mark,
                 "last"
               ]

        # A window that begins after a long line is not affected by it, and one inside a long line's
        # place says what follows.
        assert {:ok, %{lines: ["last"], more: false}} = Git.blob_lines(repo, sha, "cut.txt", 9, 3)
        assert {:ok, %{lines: [^exact], more: true}} = Git.blob_lines(repo, sha, "cut.txt", 4, 1)
      end

      test "blob_lines of a file that is one line of a megabyte is that line, cut", %{repo: repo} do
        sha = commit(repo, %{"one.txt" => String.duplicate("z", 1_000_000)})
        cut = String.duplicate("z", Git.max_line_bytes()) <> " … [line cut here]"

        assert {:ok, %{lines: [^cut], more: false, binary: false}} =
                 Git.blob_lines(repo, sha, "one.txt", 1, 400)
      end

      test "a path that begins with a dash is read like any other", %{repo: repo, base: base} do
        head = commit(repo, %{"-dash.txt" => "one\ntwo\n", "-d/-in.txt" => "x\n"})

        assert {:ok, %{lines: ["one", "two"], more: false}} =
                 Git.blob_lines(repo, head, "-dash.txt", 1, 5)

        assert {:ok, 8} = Git.blob_size(repo, head, "-dash.txt")
        assert {:ok, "one\ntwo\n"} = Git.show(repo, head, "-dash.txt")
        assert {:ok, [{0, 0, 1, 2}]} = Git.hunks(repo, base, head, "-dash.txt")
        assert {:ok, patch} = Git.diff(repo, base, head, ["-dash.txt"])
        assert patch =~ "+one"
        assert {:ok, ["-dash.txt"]} = Git.changed_paths(repo, base, head, ["-dash.txt"])
        assert {:ok, [%{path: "-d/-in.txt"}]} = Git.ls_dir(repo, head, "-d")
        assert {:ok, [%{path: "-dash.txt"}]} = Git.ls_paths(repo, head, ["-dash.txt"])

        assert {:ok, %{commits: [%{subject: "change"}]}} =
                 Git.history(repo, "main", 0, 1, "-dash.txt")
      end

      test "hunks after a line that is longer than a read are all found", %{repo: repo} do
        # The patch of this change is two hunks with a line of 300,000 bytes between them, which git
        # writes in more than one read (a pipe's chunk is 64 KiB at most): the header of the second
        # hunk follows the end of that line in a chunk of its own.
        before = numbered_lines(1..150)
        first = commit(repo, %{"gap.txt" => before})

        long = String.duplicate("x", 300_000)

        second =
          commit(repo, %{
            "gap.txt" => numbered_lines(1..150, %{3 => long, 100 => "X100", 140 => "X140"})
          })

        assert {:ok, [{3, 1, 3, 1}, {100, 1, 100, 1}, {140, 1, 140, 1}]} =
                 Git.hunks(repo, first, second, "gap.txt")
      end

      test "blob_lines says binary for a NUL in the first bytes and has no lines", %{repo: repo} do
        sha = commit(repo, %{"bin.dat" => "text\n" <> <<0>> <> "more\n"})

        assert {:ok, %{lines: [], more: false, binary: true}} =
                 Git.blob_lines(repo, sha, "bin.dat", 1, 5)
      end

      test "blob_lines is not found for a tree, a path that is not there and a commit that is not",
           %{repo: repo, base: base} do
        assert {:error, :not_found} = Git.blob_lines(repo, base, "dir", 1, 5)
        assert {:error, :not_found} = Git.blob_lines(repo, base, "nope.txt", 1, 5)
        assert {:error, :not_found} = Git.blob_lines(repo, "nope", "a.txt", 1, 5)
      end

      # What the fixtures write ---------------------------------------------------------------

      test "the fixtures' commits carry the author and the message they were given", %{
        repo: repo,
        base: base
      } do
        sha =
          ProjectFixtures.commit_files!(repo, "main", %{"a.txt" => "z\n"},
            message: "by someone",
            author: "someone"
          )

        assert {:ok, [%{sha: ^sha, subject: "by someone", author: "someone"}]} =
                 Git.log(repo, base, "main")

        assert {:ok, "z\n"} = Git.show(repo, sha, "a.txt")
        assert {:ok, "one\n"} = Git.show(repo, base, "a.txt")
      end

      test "a commit removes a path mapped to nil, and an empty directory goes with it", %{
        repo: repo,
        base: base
      } do
        head = commit(repo, %{"dir/sub/c.txt" => nil})
        refute Git.exists?(repo, head, "dir/sub")
        assert Git.exists?(repo, head, "dir/b.txt")
        assert Git.exists?(repo, base, "dir/sub/c.txt")
      end

      test "a commit on a branch that is not there raises, and so does removing a path that is not",
           %{repo: repo, base: base} do
        assert catch_error(ProjectFixtures.commit_files!(repo, "work", %{"x" => "y\n"}, []))
        assert catch_error(ProjectFixtures.commit_files!(repo, "main", %{"nope.txt" => nil}, []))
        assert {:ok, ^base} = Git.resolve(repo, "main")
      end
    end
  end
end
