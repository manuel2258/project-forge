defmodule ForgeWorker.JobLinesE2ETest.StuckVolume do
  @moduledoc "A volume that will not go: a subvolume still mounted, a file still held open."

  def delete(_path), do: {:error, :busy}
end

defmodule ForgeWorker.JobLinesE2ETest.UnmakeableVolume do
  @moduledoc """
  A volume that cannot be made: a root that is not btrfs, a quota, a full disk. `create/1` is
  the only function a cold clone reaches, and the only one here.
  """

  def create(_path), do: {:error, {:btrfs, "subvolume", 1, "ERROR: not a btrfs filesystem\n"}}
end

defmodule ForgeWorker.JobLinesE2ETest do
  @moduledoc """
  What the worker could not do for a job is a line in the machine's log, tied to the job
  (`docs/design/worker-log.md` § What goes in, and what does not), for the lines that only a real
  machine produces: a checkout that git refuses to make a worktree of, and a Unix user `userdel`
  will not remove. The rest are in `ForgeWorker.JobLinesTest`.

  **Why end to end.** Real git repositories for `Workspace.prepare/3` and `promote/3`, and the real
  `chown` and `userdel` of `Slice.Systemd.leave/2`: a fake would answer what the test asks the real
  thing.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.Workspace
  alias ForgeWorker.JobLinesE2ETest.{StuckVolume, UnmakeableVolume}
  alias ForgeWorker.Slice.Systemd

  @direct {ForgeWorker.Slice.Direct, %{kind: :direct}}

  setup do
    # The test is the link, for its own processes (`ForgeWorker.Log`): a name is global state.
    ForgeTest.Config.put(:forge_worker, :link, self())
    %{root: tmp_dir("root"), job_id: uuid()}
  end

  # The line about `job_id` of `type`, and nothing about any other job in between.
  defp line(type, job_id) do
    assert_receive {:log, %{"type" => ^type, "job_id" => ^job_id} = entry}, 5_000
    entry
  end

  describe "the worktree" do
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

      on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :volume) end)
      %{origin: origin}
    end

    defp assignment(origin, job_id) do
      %{
        "job_id" => job_id,
        "spec" => %{"state" => "planning", "attempt" => 1},
        "git" => %{"url" => origin, "branch" => "ticket/1", "base" => nil}
      }
    end

    test "a ticket volume that will not become the worktree starts it colder, and says so",
         context do
      job = assignment(context.origin, context.job_id)
      template = Workspace.template(job, context.root)
      File.mkdir_p!(template)
      File.write!(Path.join(template, "junk.txt"), "not a checkout\n")

      assert {:ok, _dir} = Workspace.prepare(job, context.root, @direct)

      entry = line("volume.unused", context.job_id)
      assert entry["message"] =~ "could not use the ticket volume"
      assert entry["message"] =~ "starts colder"
    end

    test "a worktree that will not become the ticket's template says so", context do
      job = assignment(context.origin, context.job_id)

      assert :ok = Workspace.promote(job, context.root, Path.join(context.root, "no-such-tree"))

      assert line("volume.unkept", context.job_id)["message"] =~ "next job starts colder"
    end

    # A cold clone makes its worktree a volume first, so that the finished tree can become the
    # ticket's template. A machine that will not make one still runs the job — warmth is not
    # correctness — and the line is the only thing that says why the next job starts cold.
    test "a worktree that cannot be made a volume says so, and the job runs anyway", context do
      job = assignment(context.origin, context.job_id)
      ForgeTest.Config.put(:forge_worker, :volume, UnmakeableVolume)

      assert {:ok, dir} = Workspace.prepare(job, context.root, @direct)
      assert File.read!(Path.join(dir, "README.md")) == "# Game\n"

      entry = line("volume.uncreated", context.job_id)
      assert entry["level"] == "warning"
      assert entry["message"] =~ "not a btrfs filesystem"
      assert entry["message"] =~ "next job starts colder"
    end

    test "a worktree that will not go says so", context do
      job = assignment(context.origin, context.job_id)
      ForgeTest.Config.put(:forge_worker, :volume, StuckVolume)

      assert :ok = Workspace.discard(job, context.root)

      assert line("worktree.undeleted", context.job_id)["message"] =~ ":busy"
    end

    defp git!(dir, args) do
      args = if dir, do: ["-C", dir | args], else: args
      {out, 0} = System.cmd("git", args, stderr_to_stdout: true)
      out
    end
  end

  describe "the process" do
    # Not a user this machine can make or unmake here, so both halves of cleaning up fail —
    # which is what the test needs, and what a real machine says when they do.
    #
    # Both failures are forced rather than hoped for, so the test says the same run as root or
    # not: a path that is not there will not chown, and a name `userdel` reads as an option it
    # refuses before it asks about privileges.
    test "a job's files not taken back, and its user not removed, say so", context do
      owner = %{job_id: context.job_id, kind: :systemd, user: "--not-a-user", gid: "0"}
      paths = [Path.join(context.root, "nothing-here")]

      ExUnit.CaptureLog.capture_log(fn -> assert Systemd.leave(owner, paths) == :ok end)

      assert line("slice.uncleaned", context.job_id)["message"] =~ "files back"
      assert line("slice.uncleaned", context.job_id)["message"] =~ "could not remove"
    end
  end
end
