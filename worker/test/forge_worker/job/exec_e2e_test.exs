defmodule ForgeWorker.Job.ExecE2ETest do
  @moduledoc """
  The one route a secret takes into a process (`docs/design/secrets.md` § Delivery), as a real
  process takes it: a file only root can read, loaded by the process itself. The allowlist of
  names is `ForgeWorker.Job.ExecTest`.

  **Why end to end.** Each test starts a real `sh` through `Job.Exec` and reads what that process
  sees of its environment and its argv: the secrets file is read by the process itself, so what is
  under test is the process.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Job.Exec

  describe "the secrets file" do
    setup do
      dir = Path.join(ForgeTest.Case.tmp_dir(), "exec-#{System.unique_integer([:positive])}")
      job_dir = Path.join(dir, "job")
      File.mkdir_p!(job_dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{job_dir: job_dir}
    end

    # Every byte as it was given — a quote, a `$`, a backslash, a newline — because the process
    # reads it back through a shell.
    test "is loaded into the process's environment exactly, and is nowhere in its argv", %{
      job_dir: job_dir
    } do
      value = ~s(it's "$HOME" \\ `id`\n-----END KEY-----)
      path = Exec.write_secrets(job_dir, [{"KEY_A", value}, {"KEY_B", "plain-value"}])

      {executable, args} = Exec.load_secrets("printenv", ["KEY_A"], path)
      refute Enum.any?([executable | args], &(&1 =~ "plain-value" or &1 == value))

      assert {out, 0} = System.cmd(executable, args, env: [{"CREDENTIALS_DIRECTORY", nil}])
      assert out == value <> "\n"

      {executable, args} = Exec.load_secrets("printenv", ["KEY_B"], path)

      assert {"plain-value\n", 0} =
               System.cmd(executable, args, env: [{"CREDENTIALS_DIRECTORY", nil}])
    end

    # Inside a unit the file the worker wrote is root's, and the copy systemd made is the one the
    # job's user can read: `$CREDENTIALS_DIRECTORY` is where it is, and it wins.
    test "is read from the unit's credentials where there are any", %{job_dir: job_dir} do
      path = Exec.write_secrets(job_dir, [{"KEY_A", "from-the-worker"}])
      credentials = Path.join(job_dir, "credentials")
      File.mkdir_p!(credentials)

      File.write!(
        Path.join(credentials, Exec.secrets_credential()),
        "KEY_A='from-the-unit'\n"
      )

      {executable, args} = Exec.load_secrets("printenv", ["KEY_A"], path)

      assert {"from-the-unit\n", 0} =
               System.cmd(executable, args, env: [{"CREDENTIALS_DIRECTORY", credentials}])
    end

    test "that cannot be read stops the process before it runs", %{job_dir: job_dir} do
      {executable, args} =
        Exec.load_secrets("touch", [Path.join(job_dir, "ran")], Path.join(job_dir, "absent"))

      assert {_out, status} =
               System.cmd(executable, args,
                 env: [{"CREDENTIALS_DIRECTORY", nil}],
                 stderr_to_stdout: true
               )

      assert status != 0
      refute File.exists?(Path.join(job_dir, "ran"))
    end
  end
end
