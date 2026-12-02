defmodule ForgeWorker.Job.RunnerCodexE2ETest do
  @moduledoc """
  What a run does with the login a Codex process leaves behind when the process makes a link of it
  (`ForgeWorker.Job.RunnerCodexTest` has the rest, on the in-memory process).

  **Why end to end.** The stand-in Codex makes a link to `/etc/hostname` in the place of the login,
  and the runner's refusal to follow it is the real file system's (`lstat`, then no read): a link
  that points outside the test's own directories is what the unit tier's guard refuses to allow.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Harness.Codex
  alias ForgeWorker.Job.Runner

  setup do
    %{root: tmp_dir("root"), worktree: tmp_dir("worktree")}
  end

  defp run(context, scenario, extra \\ []) do
    test_pid = self()

    opts =
      [
        harness: Codex,
        spec: Keyword.get(extra, :spec, spec()),
        root: context.root,
        worktree: context.worktree,
        sink: fn event -> send(test_pid, {:event, event}) end,
        harness_opts:
          Keyword.get(extra, :harness_opts,
            codex_executable: fake_codex_executable(),
            credential: {:chatgpt_login, ~s({"tokens":{"refresh_token":"rt-secret"}})}
          ),
        extra_env: [{"FAKE_CODEX_SCENARIO", scenario} | Keyword.get(extra, :extra_env, [])]
      ] ++ Keyword.drop(extra, [:spec, :harness_opts, :extra_env])

    {:ok, pid} = Runner.start_link(opts)
    pid
  end

  describe "what the run leaves of its login" do
    test "a link in place of the login's directory is not followed either", context do
      worker_token_hash()
      {:ok, result} = context |> run("linkdir") |> Runner.await(10_000)
      refute Map.has_key?(result.harness, "credential_return")
    end

    test "a link in the login's place is not followed", context do
      worker_token_hash()
      {:ok, result} = context |> run("linked") |> Runner.await(10_000)
      refute Map.has_key?(result.harness, "credential_return")
    end
  end
end
