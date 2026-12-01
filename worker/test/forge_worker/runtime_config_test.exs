defmodule ForgeWorker.RuntimeConfigTest do
  @moduledoc """
  What `config/runtime.exs` decides for a worker release, read the way a release reads it.

  The whole file sits behind `if config_env() != :test`, so nothing in it applies to this suite
  and nothing in this suite could reach it by accident. `Config.Reader` with `env: :prod` is what
  a release does, and it is the only way to assert on these values at all.

  **One rule lives here and nowhere else: a variable that is present and empty is not a
  setting.** `ClaudeCode.command/3` reads the executable as
  `Keyword.get(opts, :executable, "claude")`, which hands back `""` for a key that is present and
  empty — so a machine booted with `FORGE_CLAUDE_EXECUTABLE=` spawned
  `nix develop … --command "" …` and failed every job on it. The fallback to `claude` only happens
  when the key is *absent*, which is what the filter in that file makes it. The platform's own
  `runtime_config_test.exs` cannot cover this: the platform spawns no harness and never forwards
  this key to a machine.

  **Why end to end.** `config/runtime.exs` evaluated in a VM of its own with a real system
  environment.
  """

  use ForgeTest.Case, tier: :e2e

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  # Cleared for the duration, or whatever is in the shell that ran the suite decides what this
  # reads — and all three are what is under test.
  # `FORGE_VOLUME` is here because the same file *raises* on a value it does not know, so an
  # operator with a typo'd one exported fails all three of these from inside the config.
  @cleared ~w(FORGE_CLAUDE_EXECUTABLE FORGE_CODEX_EXECUTABLE FORGE_CLAUDE_MODEL FORGE_CLAUDE_EFFORT
              FORGE_NIX_ENV FORGE_SLICE FORGE_VOLUME
              ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN)

  # The variables the next read has, for this test's process only: the file is read in a VM of its
  # own that has exactly these (`ForgeWorker.RuntimeConfigRead`).
  setup do
    Process.put(:env, %{})
    :ok
  end

  defp set(name, value), do: Process.put(:env, Map.put(Process.get(:env), name, value))

  defp config,
    do: ForgeWorker.RuntimeConfigRead.read(@runtime, :prod, Process.get(:env), @cleared)

  defp harness_opts, do: get_in(config(), [:forge_worker, :harness_opts]) || []

  test "a harness variable set to nothing configures nothing" do
    set("FORGE_CLAUDE_EXECUTABLE", "")
    set("FORGE_CODEX_EXECUTABLE", "")
    set("FORGE_CLAUDE_MODEL", "")
    set("FORGE_CLAUDE_EFFORT", "")

    opts = harness_opts()

    refute Keyword.has_key?(opts, :executable)
    refute Keyword.has_key?(opts, :codex_executable)
    refute Keyword.has_key?(opts, :model)
    refute Keyword.has_key?(opts, :effort)

    # The whole point of the key being absent rather than empty: this is what the driver does
    # with it, and `""` would have won over the default.
    assert Keyword.get(opts, :executable, "claude") == "claude"
  end

  test "a harness variable that names something is configured" do
    set("FORGE_CLAUDE_EXECUTABLE", "/bin/claude")
    set("FORGE_CODEX_EXECUTABLE", "/bin/codex")
    set("FORGE_CLAUDE_MODEL", "opus")
    set("FORGE_CLAUDE_EFFORT", "high")

    opts = harness_opts()

    assert opts[:codex_executable] == "/bin/codex"

    assert opts[:executable] == "/bin/claude"
    assert opts[:model] == "opus"
    assert opts[:effort] == "high"
  end

  # **No credential, on a machine either** (`docs/design/credentials.md` § The node's own key is
  # gone): a job brings its own in the assignment. A machine upgraded with either variable still
  # set must not have it reach the harness.
  test "no machine-wide agent credential is read, whatever the environment says" do
    # Both are in `@cleared`, so the child starts without whatever the operator's shell had.
    set("ANTHROPIC_API_KEY", "sk-ant-api03-machine")
    set("CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-machine")

    config = config()

    refute Keyword.has_key?(get_in(config, [:forge_worker, :harness_opts]) || [], :credential)
    refute inspect(config, limit: :infinity) =~ "sk-ant-api03-machine"
    refute inspect(config, limit: :infinity) =~ "sk-ant-oat01-machine"
  end
end
