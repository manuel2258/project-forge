defmodule ForgeWorker.Job.ExecTest do
  @moduledoc """
  The worker's allowlist against the names a project secret may not take (`docs/design/secrets.md`
  § Names). Two lists kept by hand in two projects: this is what keeps a variable added to the
  allowlist from becoming one a secret could set over it.

  And the one route a secret takes into a process: a file only root can read, loaded by the
  process itself (`docs/design/secrets.md` § Delivery).

  What needs real processes — the secrets file read by a shell the test starts — is
  `ForgeWorker.Job.ExecE2ETest`.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Exec

  test "no project secret can take a name the worker passes to a job" do
    for name <- Exec.inherited() do
      assert ForgeCore.Secret.validate_name(name) != :ok, name
    end
  end

  describe "the secrets file" do
    setup do
      dir = Path.join(ForgeTest.Case.tmp_dir(), "exec-#{System.unique_integer([:positive])}")
      job_dir = Path.join(dir, "job")
      File.mkdir_p!(job_dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{job_dir: job_dir}
    end

    test "is in the worker's own directory, closed to everyone else, and goes when asked", %{
      job_dir: job_dir
    } do
      path = Exec.write_secrets(job_dir, [{"KEY_A", "value-a1"}])

      assert Path.dirname(path) == ForgeWorker.Job.Dir.worker_dir(job_dir)
      assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

      assert Exec.remove_secrets(job_dir) == :ok
      refute File.exists?(path)

      # None to write is none left behind from an earlier round.
      path = Exec.write_secrets(job_dir, [{"KEY_A", "value-a1"}])
      assert Exec.write_secrets(job_dir, []) == nil
      refute File.exists?(path)
    end

    test "with nothing in it, the process is started as it was" do
      assert Exec.load_secrets("claude", ["-p"], nil) == {"claude", ["-p"]}
    end
  end
end
