defmodule ForgeWorker.Job.ExecWindowsTest do
  @moduledoc """
  What a job on a Windows machine is given of the machine and of its own state
  (`docs/design/worker-windows.md` § The profile, and what a job is given): the user's environment whole,
  so no allowlist; no `HOME`, which would move the profile, but a `CLAUDE_CONFIG_DIR` that is the
  job's own `home/.claude` and the bash Claude Code runs its shell commands in; and the project's
  secrets in the environment block and in no file. The host is set for each test's own processes
  through the overlay, and a Linux one is held beside it, unchanged (criterion 19).
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Exec

  defp windows, do: ForgeTest.Config.put(:forge_worker, :host_os, :windows)

  describe "memory_env/1" do
    test "tells a Linux job its ceiling" do
      assert Exec.memory_env(%{memory_max: 1024}) == [{"FORGE_MEMORY_MAX", "1024"}]
    end

    test "tells a Windows job nothing: no ceiling is enforced there, whatever the platform sent" do
      windows()
      assert Exec.memory_env(%{memory_max: 1024}) == []
    end
  end

  describe "inherited_env/0" do
    test "is the allowlist on Linux, where it is set" do
      ForgeTest.Config.put(:forge_worker, :system_env, %{"PATH" => "/usr/bin", "SECRET" => "no"})

      assert Exec.inherited_env() == [{"PATH", "/usr/bin"}]
    end

    test "is nothing on Windows, where the user's own environment is inherited whole" do
      ForgeTest.Config.put(:forge_worker, :system_env, %{"PATH" => "C:/Windows"})
      windows()
      assert Exec.inherited_env() == []
    end
  end

  describe "home_env/1" do
    test "is HOME, the job's own home, on Linux" do
      assert Exec.home_env("/jobs/j1") == [{"HOME", "/jobs/j1/home"}]
    end

    test "is no HOME on Windows: the profile is the user's, and only Claude Code's state is the job's" do
      windows()
      ForgeTest.Config.put(:forge_worker, :bash, "C:/Program Files/Git/bin/bash.exe")

      env = Exec.home_env("C:/forge/work/jobs/j1")

      assert List.keyfind(env, "HOME", 0) == nil
      assert {"CLAUDE_CONFIG_DIR", "C:\\forge\\work\\jobs\\j1\\home\\.claude"} in env

      assert {"CLAUDE_CODE_GIT_BASH_PATH", "C:\\Program Files\\Git\\bin\\bash.exe"} in env
    end
  end

  describe "deliver_secrets/2" do
    setup do
      job_dir = Path.join(ForgeTest.Case.tmp_dir(), "job")
      File.mkdir_p!(job_dir <> ".worker")
      %{job_dir: job_dir}
    end

    test "on Windows is the environment and no file, and a file left by an earlier run is removed",
         %{job_dir: job_dir} do
      leftover = Path.join(job_dir <> ".worker", "secrets.env")
      File.write!(leftover, "OLD=value\n")
      windows()

      assert {nil, [{"TOKEN", "s3cret"}]} = Exec.deliver_secrets(job_dir, [{"TOKEN", "s3cret"}])
      refute File.exists?(leftover)
    end

    test "on Linux is the file and nothing in the environment", %{job_dir: job_dir} do
      assert {path, []} = Exec.deliver_secrets(job_dir, [{"TOKEN", "s3cret"}])
      assert is_binary(path)
      assert File.read!(path) =~ "TOKEN"
    end
  end
end
