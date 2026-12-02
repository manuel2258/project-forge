defmodule ForgeWorker.Job.WorkspaceVolumeTest do
  @moduledoc """
  **A job's worktree is a volume however it was made, a cold clone included**, which is what
  lets the finished tree become the ticket's template (`docs/design/worker-tier.md` § The ticket
  volume).

  `ForgeWorker.Job.WorkspaceTest` runs the whole mechanism on `Volume.Copy`, where `cp -a`
  snapshots any directory at all and a worktree that was never made a volume looks exactly like
  one that was. On the image it does not: production logged `volume.unkept` 148 times in three
  days because every cold clone's worktree was a plain directory.

  Not async: which implementation is in force is one application environment key for the node.

  **Why end to end.** Real git with the ticket's volume on disk.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.Workspace
  alias ForgeWorker.Volume.Memory

  # The development slice's user, as in `ForgeWorker.Job.WorkspaceTest`: who runs git is
  # `ForgeWorker.Job.WorkspaceUserTest`'s subject, not this one's.
  @direct {ForgeWorker.Slice.Direct, %{kind: :direct}}

  setup do
    origin = Path.join(tmp_dir("origin"), "project.git")
    work = tmp_dir("work")
    git!(nil, ["init", "--bare", "--quiet", origin])
    git!(nil, ["clone", "--quiet", origin, work])
    git!(work, ["config", "user.name", "seed"])
    git!(work, ["config", "user.email", "seed@forge"])
    File.write!(Path.join(work, "README.md"), "# Game\n")
    git!(work, ["add", "."])
    git!(work, ["commit", "--quiet", "-m", "seed"])
    git!(work, ["push", "--quiet", "origin", "HEAD:refs/heads/ticket/1"])

    Memory.install()

    %{origin: origin, root: tmp_dir("root")}
  end

  defp assignment(origin) do
    %{
      "job_id" => uuid(),
      "spec" => %{"state" => "planning", "attempt" => 1},
      "git" => %{"url" => origin, "branch" => "ticket/1", "base" => nil}
    }
  end

  defp git!(dir, args) do
    args = if dir, do: ["-C", dir | args], else: args
    {out, status} = System.cmd("git", args, stderr_to_stdout: true)
    if status != 0, do: raise("git #{Enum.join(args, " ")} failed: #{out}")
    out
  end

  # The production failure end to end: with no template and no seed the job cloned into a plain
  # directory, promotion's snapshot was refused, no template was kept, and the ticket's next job
  # cloned cold again — for the whole life of the ticket.
  test "a cold clone leaves the ticket a template its next job starts from", context do
    %{origin: origin, root: root} = context
    first = assignment(origin)

    assert {:ok, dir} = Workspace.prepare(first, root, @direct)
    assert Memory.volume?(dir), "a cold clone's worktree is not a volume"

    File.write!(Path.join(dir, ".gitignore"), "build/\n")
    File.mkdir_p!(Path.join(dir, "build"))
    File.write!(Path.join(dir, "build/warm.o"), "first")
    {:ok, _head} = Workspace.commit_and_push(first, dir, "first", @direct)
    :ok = Workspace.promote(first, root, dir)
    :ok = Workspace.discard(first, root)

    template = Workspace.template(first, root)
    assert File.dir?(template), "the cold clone was never kept as the ticket's template"
    assert Memory.volume?(template), "the template is not a volume the next job can snapshot"

    # Which is the whole point of keeping it: the next job starts warm instead of cloning.
    assert {:ok, second} = Workspace.prepare(assignment(origin), root, @direct)
    assert File.read!(Path.join(second, "build/warm.o")) == "first"
  end
end
