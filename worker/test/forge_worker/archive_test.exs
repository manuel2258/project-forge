defmodule ForgeWorker.ArchiveTest do
  @moduledoc """
  The archive as a job directory has it (`docs/design/archive.md` § The worker's side): made once
  the directory is prepared, gone with the job, and gone before the files are handed back.

  What starts the door's real socket directory is `ForgeWorker.ArchiveE2ETest`.
  """

  # Not async, as before: `:platform_url` below is application-wide. The mount is not: it is told
  # the root of this test's own directory (`ForgeWorker.RecordingMount`).

  use ForgeTest.Case, tier: :integration

  import ForgeWorker.Fixtures

  alias ForgeWorker.{Archive, RecordingMount}

  @grant %{url: "http://platform.test", token: "secret-token"}

  setup do
    root = tmp_dir("archive")
    job_dir = Path.join(root, "job")
    File.mkdir_p!(job_dir)
    RecordingMount.watch(root)
    %{root: root, job_dir: job_dir}
  end

  test "it is a folder beside the rest, named once", %{job_dir: job_dir} do
    assert Archive.dir(job_dir) == Path.join(job_dir, "archive")
  end

  test "a machine with no mount has one file saying so and no server", context do
    RecordingMount.unwatch(context.root)

    assert Archive.start(context.job_dir, @grant, "j") == :ok
    assert File.ls!(Archive.dir(context.job_dir)) == ["README.md"]
    assert Registry.lookup(ForgeWorker.Job.Registry, {:archive, context.job_dir}) == []
  end

  test "the grant is the platform and the job's own token, and nothing without both" do
    ForgeTest.Config.put(:forge_worker, :platform_url, "http://p.test")

    assert Archive.grant(%{"git" => %{"url" => "u", "token" => "t"}}) ==
             %{url: "http://p.test", token: "t"}

    assert Archive.grant(%{"git" => %{"url" => "u"}}) == nil
    assert Archive.grant(%{"git" => %{"url" => "u", "token" => nil}}) == nil
    assert Archive.grant(%{}) == nil

    # The environment the worker was started with says one, or nothing.
    ForgeTest.Config.delete(:forge_worker, :platform_url)
    ForgeTest.Config.put(:forge_worker, :system_env, %{"FORGE_PLATFORM_URL" => "http://env.test"})

    assert Archive.grant(%{"git" => %{"url" => "u", "token" => "t"}}) ==
             %{url: "http://env.test", token: "t"}

    ForgeTest.Config.put(:forge_worker, :system_env, %{})
    assert Archive.grant(%{"git" => %{"token" => "t"}}) == nil
  end

  test "sweeping unmounts a 9p mount left under the root and nothing else", context do
    root = Path.dirname(context.job_dir)

    info = """
    41 29 0:44 / #{root}/job/archive ro - 9p x ro
    42 29 0:45 / /elsewhere/job/archive ro - 9p x ro
    43 29 0:46 / #{root}/job/other rw - ext4 /dev/x rw
    """

    assert Archive.sweep(root, info) == 1
    folder = Path.join(root, "job/archive")
    assert_received {:unmounted, ^folder}
    refute_received {:unmounted, "/elsewhere/job/archive"}
    refute_received {:unmounted, _}
  end
end
