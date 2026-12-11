defmodule ForgeWorker.Job.RunnerEnvTest do
  @moduledoc """
  What a variable the driver says a process must not have becomes (`Runner.split_env/1`,
  `docs/design/worker-windows.md` § The profile, and what a job is given): dropped on Linux, where
  the process starts from nothing, and **kept as `false` on Windows**, where it inherits the user's
  whole environment and `Proc.Windows` has to unset it.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Runner

  @env [
    {"FORGE_JOB", "/jobs/j"},
    {"ANTHROPIC_API_KEY", false},
    {"CLAUDE_CODE_OAUTH_TOKEN", {:secret, "t"}}
  ]

  test "a variable that must be absent is dropped on Linux" do
    ForgeTest.Config.put(:forge_worker, :host_os, :linux)

    assert Runner.split_env(@env) ==
             {[{"FORGE_JOB", "/jobs/j"}], [{"CLAUDE_CODE_OAUTH_TOKEN", "t"}]}
  end

  test "it is kept, as false, on Windows, and the others are unchanged" do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    assert Runner.split_env(@env) ==
             {[{"FORGE_JOB", "/jobs/j"}, {"ANTHROPIC_API_KEY", false}],
              [{"CLAUDE_CODE_OAUTH_TOKEN", "t"}]}
  end
end
