defmodule ForgeWorker.HostTest do
  @moduledoc """
  The operating system the worker is on and what depends on it directly
  (`docs/design/worker-windows.md`): what `:os.type/0` names, the overlay a test sets it through,
  paths in the form a Windows program is given, and where the helper is.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Host

  test "Windows is what :os.type/0 calls win32, and everything else is Linux" do
    assert Host.os_from_type({:win32, :nt}) == :windows
    assert Host.os_from_type({:unix, :linux}) == :linux
    assert Host.os_from_type({:unix, :darwin}) == :linux
  end

  test "a test's overlay decides the host for its own processes, and the join says it" do
    assert Host.os() == :linux
    assert Host.os_name() == "linux"
    refute Host.windows?()

    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    assert Host.os() == :windows
    assert Host.os_name() == "windows"
    assert Host.windows?()
  end

  test "a path is given to a Windows program with backslashes, and to a Linux one as it was" do
    assert Host.native_path("C:/forge/work/jobs/j1") == "C:/forge/work/jobs/j1"

    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    assert Host.native_path("C:/forge/work/jobs/j1") == "C:\\forge\\work\\jobs\\j1"
  end

  test "the helper is FORGE_JOB_EXE, else forge-job.exe in the release's root" do
    ForgeTest.Config.put(:forge_worker, :release_root, "C:/forge/forge-worker")
    assert Host.job_exe() == "C:/forge/forge-worker/forge-job.exe"

    ForgeTest.Config.put(:forge_worker, :system_env, %{"FORGE_JOB_EXE" => "D:/tools/job.exe"})
    assert Host.job_exe() == "D:/tools/job.exe"

    ForgeTest.Config.put(:forge_worker, :system_env, %{"FORGE_JOB_EXE" => ""})
    assert Host.job_exe() == "C:/forge/forge-worker/forge-job.exe"
  end

  test "a program is never started with an empty argument, which Windows drops" do
    assert Host.no_empty_args!("git", ["config", "--local", "key", "value"]) == :ok
    assert Host.no_empty_args!("git", []) == :ok

    error =
      assert_raise ArgumentError, fn ->
        Host.no_empty_args!("git", ["config", "--local", "credential.helper", ""])
      end

    assert error.message =~ "empty argument to git"
    assert error.message =~ ~s("credential.helper", "")

    # On every host, which is what lets the Linux suite stand for the Windows machine.
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    assert_raise ArgumentError, fn -> Host.no_empty_args!("git", [""]) end
  end
end
