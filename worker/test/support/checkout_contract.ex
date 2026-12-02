defmodule ForgeWorker.CheckoutContract do
  @moduledoc """
  The contract of `ForgeWorker.Checkout`: **one suite that runs against both implementations**
  (`docs/design/testing.md` § Seams). `ForgeWorker.Checkout.MemoryContractTest` `use`s it in the unit
  tier over `Checkout.Memory`, `ForgeWorker.Checkout.GitContractTest` in the end-to-end tier over git
  itself. Every question is asked through the facade (`ForgeWorker.Checkout`) and every remote is
  made and read through `ForgeWorker.CheckoutFixtures`, which dispatch on the implementation, so the
  fixtures are contract-tested too. **Commit ids are never compared across implementations**: an id
  is compared with another of the same repository.

  What it holds them to: a cold `ensure` checks out the branch and takes the lease; a refresh resets
  the tree to the branch, drops uncommitted work and untracked files (unless told not to) and keeps
  what is ignored; a resume keeps the work and the lease; `squash` is one commit on the lease, or
  nothing; a `push` moves the branch when it is still at the lease and, when somebody moved it,
  writes nothing to it and keeps the work under `refs/forge/kept/<job>`; `adopt` takes a branch an
  agent's own push moved only when the run's history holds it; `detach`, `head`, `rev`, `ignored`,
  `remote`; and the token is written nowhere in the tree.
  """

  defmacro __using__(_opts) do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias ForgeWorker.Checkout
      alias ForgeWorker.CheckoutFixtures, as: Remote

      @token "SECRET-TOKEN-never-written-down"
      @files %{
        "README.md" => "readme\n",
        "src/a.txt" => "a\n",
        "gone.txt" => "to be removed\n",
        ".gitignore" => "build/\n*.o\n"
      }
      @branch "ticket/1"

      setup do
        url = Remote.remote(@files)
        dir = Path.join(ForgeTest.Case.tmp_dir(), "worktree")
        {:ok, url: url, dir: dir}
      end

      defp as, do: &{&1, &2}

      defp opts(c, extra \\ []) do
        extra ++ [dir: c.dir, url: c.url, branch: @branch, as: as(), token: @token]
      end

      defp checkout!(c, extra \\ []), do: :ok = Checkout.ensure(opts(c, extra))
      defp read(c, path), do: File.read!(Path.join(c.dir, path))
      defp head!(c), do: elem(Checkout.head(c.dir, as()), 1)
      defp lease!(c), do: elem(Checkout.lease(c.dir, @branch, as()), 1)

      test "a cold ensure checks out the branch, and takes the lease", c do
        checkout!(c)

        assert read(c, "README.md") == "readme\n"
        assert read(c, "src/a.txt") == "a\n"
        assert File.dir?(Path.join(c.dir, ".git"))

        remote = Remote.remote_head(c.url, @branch)
        assert head!(c) == remote
        assert lease!(c) == remote
        assert {:ok, ^remote} = Checkout.rev(c.dir, "refs/remotes/origin/" <> @branch, as())
      end

      test "a branch made on the remote is checked out at the head it was made from", c do
        Remote.branch(c.url, "chat/made", "main")
        assert Remote.remote_head(c.url, "chat/made") == Remote.remote_head(c.url, "main")

        :ok = Checkout.ensure(opts(c, branch: "chat/made"))
        assert head!(c) == Remote.remote_head(c.url, "main")
      end

      test "a branch that is not there, and a repository that is not, are errors", c do
        assert {:error, _reason} = Checkout.ensure(opts(c, branch: "no/such"))
        assert {:error, _reason} = Checkout.ensure(opts(c, url: "/nowhere/at/all.git"))
      end

      test "the default branch is fetched beside it, and the work is not on it", c do
        checkout!(c, default: "main")

        main = Remote.remote_head(c.url, "main")
        assert {:ok, ^main} = Checkout.rev(c.dir, "refs/remotes/origin/main", as())
        assert {:error, _} = Checkout.ensure(opts(c, default: "bad..name"))
      end

      test "the token is written nowhere in the tree", c do
        checkout!(c, default: "main")

        found =
          for path <- Path.wildcard(Path.join(c.dir, "**"), match_dot: true),
              File.regular?(path),
              File.read!(path) =~ @token,
              do: path

        assert found == []
      end

      describe "a later ensure" do
        setup c do
          checkout!(c)
          c
        end

        test "resets the tree to the branch, dropping uncommitted work and what is untracked",
             c do
          File.write!(Path.join(c.dir, "README.md"), "edited\n")
          File.write!(Path.join(c.dir, "stray.txt"), "debris\n")
          File.rm!(Path.join(c.dir, "gone.txt"))

          moved =
            Remote.commit_to_remote(c.url, @branch, %{
              "README.md" => "second\n",
              "gone.txt" => nil
            })

          checkout!(c)

          assert read(c, "README.md") == "second\n"
          refute File.exists?(Path.join(c.dir, "stray.txt"))
          refute File.exists?(Path.join(c.dir, "gone.txt"))
          assert head!(c) == moved
          assert lease!(c) == moved
        end

        test "keeps what is ignored, and what is untracked when told not to clean", c do
          File.mkdir_p!(Path.join(c.dir, "build"))
          File.write!(Path.join(c.dir, "build/out.bin"), "built\n")
          File.write!(Path.join(c.dir, "stray.txt"), "debris\n")

          checkout!(c)
          assert read(c, "build/out.bin") == "built\n"
          refute File.exists?(Path.join(c.dir, "stray.txt"))

          File.write!(Path.join(c.dir, "stray.txt"), "debris\n")
          checkout!(c, clean: false)
          assert read(c, "stray.txt") == "debris\n"
        end

        test "a resume keeps the work and the lease the run began with", c do
          began = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "work in progress\n")
          moved = Remote.commit_to_remote(c.url, @branch, %{"src/b.txt" => "b\n"})

          checkout!(c, resume: true)

          assert read(c, "README.md") == "work in progress\n"
          assert lease!(c) == began
          # What it fetched is there to be asked for, though the tree was left alone.
          assert {:ok, ^moved} = Checkout.rev(c.dir, "refs/remotes/origin/" <> @branch, as())
          assert head!(c) == began
        end

        test "fetches from the remote it was last pointed at", c do
          other = Remote.remote(%{"README.md" => "the other\n"})
          assert :ok = Checkout.remote(c.dir, other, as())

          checkout!(c, url: other)
          assert read(c, "README.md") == "the other\n"
        end
      end

      describe "squashing and pushing" do
        setup c do
          checkout!(c)
          c
        end

        test "a squash is one commit on the lease, and a push moves the branch to it", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "changed\n")
          File.write!(Path.join(c.dir, "new.txt"), "new\n")
          File.rm!(Path.join(c.dir, "gone.txt"))
          File.mkdir_p!(Path.join(c.dir, "build"))
          File.write!(Path.join(c.dir, "build/out.bin"), "ignored\n")
          File.write!(Path.join(c.dir, "stray.o"), "ignored\n")

          assert {:ok, true} = Checkout.squash(c.dir, lease, "the work", as())
          head = head!(c)
          assert head != lease
          assert lease!(c) == lease

          assert :ok = Checkout.push(opts(c, job_id: "job-1"))

          assert Remote.remote_head(c.url, @branch) == head
          assert lease!(c) == head
          assert Remote.remote_file(c.url, @branch, "README.md") == "changed\n"
          assert Remote.remote_file(c.url, @branch, "new.txt") == "new\n"
          assert Remote.remote_file(c.url, @branch, "gone.txt") == nil
          assert Remote.remote_file(c.url, @branch, "build/out.bin") == nil
          assert Remote.remote_file(c.url, @branch, "stray.o") == nil
        end

        test "a squash of nothing says so, and leaves the head on the lease", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "ignored.o"), "x\n")

          assert {:ok, false} = Checkout.squash(c.dir, lease, "nothing", as())
          assert head!(c) == lease
        end

        test "a squash puts what a run committed itself on the lease as one change", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "one\n")
          assert {:ok, true} = Checkout.squash(c.dir, lease, "first", as())
          first = head!(c)
          File.write!(Path.join(c.dir, "src/a.txt"), "two\n")
          assert {:ok, true} = Checkout.squash(c.dir, lease, "second", as())

          assert head!(c) != first
          assert :ok = Checkout.push(opts(c, job_id: "job-1"))
          assert Remote.remote_file(c.url, @branch, "README.md") == "one\n"
          assert Remote.remote_file(c.url, @branch, "src/a.txt") == "two\n"
        end

        test "a branch somebody moved is not written, and the work is kept aside", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "mine\n")
          assert {:ok, true} = Checkout.squash(c.dir, lease, "mine", as())
          head = head!(c)

          theirs = Remote.commit_to_remote(c.url, @branch, %{"README.md" => "theirs\n"})

          assert {:moved, %{"lease" => ^lease, "kept" => ^head, "remote" => ^theirs}} =
                   Checkout.push(opts(c, job_id: "job-7"))

          assert Remote.remote_head(c.url, @branch) == theirs
          assert Remote.remote_file(c.url, @branch, "README.md") == "theirs\n"
          assert Remote.remote_ref(c.url, "refs/forge/kept/job-7") == head
          assert lease!(c) == lease
        end

        test "work is not kept under a name that is not a job's", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "mine\n")
          {:ok, true} = Checkout.squash(c.dir, lease, "mine", as())
          Remote.commit_to_remote(c.url, @branch, %{"README.md" => "theirs\n"})

          assert {:error, {:not_a_job, "../x"}} = Checkout.push(opts(c, job_id: "../x"))
          assert {:error, {:not_a_job, nil}} = Checkout.push(opts(c))
        end

        test "adopt takes a branch the run's own history put there, and no one else's", c do
          lease = lease!(c)

          # Somebody else's commit: not in the run's history, so not the run's lease.
          Remote.commit_to_remote(c.url, @branch, %{"src/b.txt" => "theirs\n"})
          assert {:ok, ^lease} = Checkout.adopt(opts(c))
          assert lease!(c) == lease
        end

        test "adopt takes what an agent's own push put there, which the run holds", c do
          lease = lease!(c)
          File.write!(Path.join(c.dir, "README.md"), "agent\n")
          assert {:ok, true} = Checkout.squash(c.dir, lease, "agent", as())
          pushed = head!(c)
          Remote.agent_push(c.dir, @branch)

          assert {:ok, ^pushed} = Checkout.adopt(opts(c))
          assert lease!(c) == pushed
          assert Remote.remote_head(c.url, @branch) == pushed
        end
      end

      describe "looking at it" do
        setup c do
          checkout!(c)
          c
        end

        test "head and rev answer for HEAD and for a ref, and refuse what is not one", c do
          head = head!(c)
          assert {:ok, ^head} = Checkout.rev(c.dir, "HEAD", as())
          assert {:ok, ^head} = Checkout.rev(c.dir, head, as())
          assert {:error, _} = Checkout.rev(c.dir, "refs/nothing", as())
        end

        test "detach puts the tree on a commit it fetched, and refuses what it has not", c do
          first = head!(c)

          second =
            Remote.commit_to_remote(c.url, @branch, %{
              "README.md" => "second\n",
              "gone.txt" => nil
            })

          checkout!(c, resume: true)
          File.write!(Path.join(c.dir, "stray.txt"), "kept\n")

          assert :ok = Checkout.detach(c.dir, second, as: as())
          assert head!(c) == second
          assert read(c, "README.md") == "second\n"
          refute File.exists?(Path.join(c.dir, "gone.txt"))
          assert read(c, "stray.txt") == "kept\n"

          assert :ok = Checkout.detach(c.dir, first, as: as())
          assert read(c, "gone.txt") == "to be removed\n"

          assert {:error, {:not_a_commit, "main"}} = Checkout.detach(c.dir, "main", as: as())
          assert {:error, _} = Checkout.detach(c.dir, String.duplicate("a", 40), as: as())
        end

        test "ignored lists what git ignores at the topmost level, and nothing it tracks", c do
          File.mkdir_p!(Path.join(c.dir, "build/deep"))
          File.write!(Path.join(c.dir, "build/deep/out.bin"), "x\n")
          File.write!(Path.join(c.dir, "build/top.bin"), "x\n")
          File.mkdir_p!(Path.join(c.dir, "src"))
          File.write!(Path.join(c.dir, "src/m.o"), "x\n")
          File.write!(Path.join(c.dir, "stray.txt"), "not ignored, only untracked\n")

          assert {:ok, entries} = Checkout.ignored(c.dir, as())
          assert Enum.sort(entries) == [{"build", :dir}, {"src/m.o", :file}]
        end
      end
    end
  end
end
