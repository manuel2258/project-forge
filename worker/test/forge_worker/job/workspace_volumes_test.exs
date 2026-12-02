defmodule ForgeWorker.Job.WorkspaceVolumesTest do
  @moduledoc """
  A ticket's volume (`docs/design/worker-tier.md` § The ticket volume): the template a job's work is
  promoted to and the next job starts from, discarded, swept, never swept while a promotion is in
  flight, never made for a conversation, and thrown away when it cannot become the branch. **The
  lifecycle on the strict volume** (`ForgeWorker.Volume.Memory`: it refuses to snapshot a path no
  volume operation made, as btrfs does — the blind spot behind ticket 12), with the in-memory
  checkout (`ForgeWorker.Checkout.Memory`) and canned sizes.

  What git does to the tree in each of these is `ForgeWorker.Checkout.GitContractTest`'s and
  `ForgeWorker.Job.WorkspaceTest`'s; a template with no `origin` and what `git status` says of a
  template stay there, with real git.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures

  alias ForgeWorker.Checkout
  alias ForgeWorker.CheckoutFixtures, as: Remote
  alias ForgeWorker.Job.Workspace
  alias ForgeWorker.Volume.Memory

  @direct {ForgeWorker.Slice.Direct, %{kind: :direct}}
  @day 24 * 60 * 60

  setup do
    Memory.install()
    Checkout.Memory.install()
    ForgeWorker.Disk.Canned.install()

    origin =
      Remote.remote(
        %{"README.md" => "# Game\n"},
        ["main", "ticket/1", "ticket/2", "chat/abc"]
      )

    %{origin: origin, root: tmp_dir("root")}
  end

  defp assignment(origin, opts \\ []) do
    %{
      "job_id" => Keyword.get(opts, :job_id, uuid()),
      "spec" => %{"state" => "planning", "attempt" => 1},
      "resume_session" => nil,
      "git" => %{"url" => origin, "branch" => "ticket/1", "base" => nil}
    }
  end

  # What the agent leaves behind: a commit, and a build directory git was told to ignore.
  defp run!(job, root, message) do
    {:ok, dir} = Workspace.prepare(job, root, @direct)
    File.write!(Path.join(dir, ".gitignore"), "build/\n")
    File.mkdir_p!(Path.join(dir, "build"))
    File.write!(Path.join(dir, "build/warm.o"), message)
    File.write!(Path.join(dir, "NOTES.md"), message)
    {:ok, _head} = Workspace.commit_and_push(job, dir, message, @direct)
    :ok = Workspace.promote(job, root, dir)
    :ok = Workspace.discard(job, root)
    dir
  end

  test "a ticket's next job starts where its last one left off", %{origin: origin, root: root} do
    run!(assignment(origin), root, "first")

    assert {:ok, second} = Workspace.prepare(assignment(origin), root, @direct)

    # The ignored build output the seed mechanism exists to carry, now carried between two jobs of
    # one ticket rather than only out of the project's seed.
    assert File.read!(Path.join(second, "build/warm.o")) == "first"

    # And it is this branch at the head the platform has, exactly as a cold start would be.
    assert {:ok, head} = Checkout.head(second, &{&1, &2})
    assert head == Remote.remote_head(origin, "ticket/1")
    assert File.read!(Path.join(second, "NOTES.md")) == "first"
  end

  # A clone that fails must leave nothing behind. `prepare/3` reads a worktree that is already
  # there as an unfinished run's own and refreshes it, so an empty directory left by a clone that
  # never got going sends the job's next attempt past the ticket's template.
  test "a cold clone that fails leaves nothing for the retry to mistake for a tree", c do
    job = assignment(c.origin)
    broken = put_in(job, ["git", "url"], "memory://not-a-remote")

    assert {:error, _reason} = Workspace.prepare(broken, c.root, @direct)
    refute File.exists?(Workspace.dir(job, c.root))

    # The ticket gets its template meanwhile, from another of its jobs.
    run!(assignment(c.origin), c.root, "first")

    assert {:ok, dir} = Workspace.prepare(job, c.root, @direct)
    assert File.read!(Path.join(dir, "build/warm.o")) == "first"
  end

  test "each job's own work reaches the next one through the template", c do
    run!(assignment(c.origin), c.root, "first")
    run!(assignment(c.origin), c.root, "second")

    assert {:ok, third} = Workspace.prepare(assignment(c.origin), c.root, @direct)
    assert File.read!(Path.join(third, "build/warm.o")) == "second"
  end

  # What `bin/check` points MIX_HOME and HEX_HOME at: a dependency cache, hidden, at the checkout
  # root, carried with its contents and *untracked*: the squash's `add -A` must not commit it.
  test "a hidden dependency cache at the checkout root is carried, and not committed", c do
    first = assignment(c.origin)
    {:ok, dir} = Workspace.prepare(first, c.root, @direct)

    File.write!(Path.join(dir, ".gitignore"), ".mix-home/\n")
    File.mkdir_p!(Path.join(dir, ".mix-home/archives/hex-2.5.3"))
    File.write!(Path.join(dir, ".mix-home/archives/hex-2.5.3/hex.app"), "installed once")
    {:ok, _head} = Workspace.commit_and_push(first, dir, "first", @direct)
    :ok = Workspace.promote(first, c.root, dir)
    :ok = Workspace.discard(first, c.root)

    assert {:ok, second} = Workspace.prepare(assignment(c.origin), c.root, @direct)

    assert File.read!(Path.join(second, ".mix-home/archives/hex-2.5.3/hex.app")) ==
             "installed once"

    assert Remote.remote_file(c.origin, "ticket/1", ".mix-home/archives/hex-2.5.3/hex.app") == nil
  end

  test "a promotion that fails leaves the ticket the template it had", c do
    job = assignment(c.origin)
    run!(job, c.root, "first")
    template = Workspace.template(job, c.root)

    assert :ok = Workspace.promote(job, c.root, Path.join(c.root, "no-such-worktree"))

    assert File.read!(Path.join(template, "build/warm.o")) == "first"
    assert Path.wildcard(template <> ".promoting.*") == []
  end

  test "a conversation gets none: it keeps one worktree for its whole life", c do
    chat = put_in(assignment(c.origin), ["git", "branch"], "chat/abc")

    assert Workspace.template(chat, c.root) == nil
    {:ok, dir} = Workspace.prepare(chat, c.root, @direct)
    assert :ok = Workspace.promote(chat, c.root, dir)
    assert Path.wildcard(Path.join([c.root, "volumes", "*", "*"])) == []
  end

  # The branch becomes a path. The platform builds it and `pre-receive` enforces its shape, so this
  # is belt and braces — and the belt that would be missing if either ever slipped.
  test "a branch that is not a ticket's is never turned into a path", c do
    for branch <- ["ticket/../../etc", "ticket/1/../2", "tickets/1", "ticket/", "ticket/1x"] do
      job = put_in(assignment(c.origin), ["git", "branch"], branch)
      assert Workspace.template(job, c.root) == nil, "#{branch} was made into a path"
    end

    assert Workspace.template(put_in(assignment(c.origin), ["git", "branch"], nil), c.root) == nil
  end

  test "a ticket volume nothing has used lately is swept, and a fresh one is kept", c do
    stale = assignment(c.origin)
    run!(stale, c.root, "first")
    stale_path = Workspace.template(stale, c.root)

    fresh = put_in(assignment(c.origin), ["git", "branch"], "ticket/2")
    run!(fresh, c.root, "second")
    fresh_path = Workspace.template(fresh, c.root)

    # Three days ago, against a two-day retention.
    File.touch!(stale_path, System.os_time(:second) - 3 * @day)

    assert Workspace.sweep(c.root, 2 * @day * 1000) == 1

    refute File.exists?(stale_path)
    assert File.dir?(fresh_path)
  end

  # A warm start is what makes a job fast, not what makes it correct. A volume that cannot become
  # this branch is thrown away and the job takes the colder path rather than failing.
  test "a template that cannot become the branch is dropped, not fatal", c do
    job = assignment(c.origin)
    template = Workspace.template(job, c.root)

    # A volume that is not a checkout, and not empty either: a clone into it fails as well, so the
    # only way out is to delete it and start over.
    :ok = Memory.create(template)
    File.write!(Path.join(template, "junk.txt"), "not a checkout\n")

    assert {:ok, dir} = Workspace.prepare(job, c.root, @direct)
    assert File.read!(Path.join(dir, "README.md")) == "# Game\n"
    refute File.exists?(Path.join(dir, "junk.txt"))
  end

  # A volume's age has to mean "when this ticket last ran", and the tree's own mtime does not: a
  # snapshot carries the mtime of what it came from. Without the touch this volume is swept minutes
  # after the job that filled it.
  test "a ticket that ran just now survives, however old its files are", c do
    job = assignment(c.origin)

    {:ok, dir} = Workspace.prepare(job, c.root, @direct)
    File.write!(Path.join(dir, "NOTES.md"), "first")
    {:ok, _head} = Workspace.commit_and_push(job, dir, "first", @direct)
    File.touch!(dir, System.os_time(:second) - 3 * @day)
    :ok = Workspace.promote(job, c.root, dir)

    assert Workspace.sweep(c.root, 2 * @day * 1000) == 0
    assert File.dir?(Workspace.template(job, c.root))
  end

  # A promotion stages into a sibling of the volume it is replacing. Sweeping one would delete a
  # finishing job's copy out from under it, which is the seed's `.fetching.` rule again.
  test "a promotion in flight is never swept", c do
    job = assignment(c.origin)
    run!(job, c.root, "first")

    in_flight = Workspace.template(job, c.root) <> ".promoting.abcdef"
    :ok = Memory.create(in_flight)
    File.touch!(in_flight, System.os_time(:second) - 3 * @day)

    assert Workspace.sweep(c.root, 2 * @day * 1000) == 0
    assert File.dir?(in_flight)
  end

  test "a volume that cannot be snapshotted is a colder start, and its failure is not fatal", c do
    job = assignment(c.origin)
    run!(job, c.root, "first")

    ForgeTest.Config.put(:forge_worker, :refuse_snapshot, "volumes/ticket")

    assert {:ok, dir} = Workspace.prepare(assignment(c.origin), c.root, @direct)
    assert File.read!(Path.join(dir, "README.md")) == "# Game\n"
    refute File.exists?(Path.join(dir, "build/warm.o"))
  end
end
