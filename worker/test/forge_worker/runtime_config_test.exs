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

  **The other rules live here too: the `worker.env` a Windows launcher names** (`FORGE_ENV_FILE`,
  `docs/design/worker-windows.md` § Installing): `NAME=value` lines loaded into the environment
  before anything else reads it, `#` and blank lines skipped, a line split at its first `=`, a
  variable already set not overridden, and a line that is not `NAME=value` an error that names the
  file and the line. It is read by the harness settings below, which is how it is observed here.

  **Why end to end.** `config/runtime.exs` evaluated in a VM of its own with a real system
  environment.
  """

  use ForgeTest.Case, tier: :e2e

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  # Cleared for the duration, or whatever is in the shell that ran the suite decides what this
  # reads — and all three are what is under test.
  # `FORGE_VOLUME` is here because the same file *raises* on a value it does not know, so an
  # operator with a typo'd one exported fails all three of these from inside the config.
  @cleared ~w(FORGE_ENV_FILE FORGE_CLAUDE_EXECUTABLE FORGE_CODEX_EXECUTABLE FORGE_CLAUDE_MODEL FORGE_CLAUDE_EFFORT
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

  test "FORGE_NIX_ENV is left out when unset, so the host's own default decides" do
    refute Keyword.has_key?(config()[:forge_worker], :nix_env)

    set("FORGE_NIX_ENV", "0")
    assert config()[:forge_worker][:nix_env] == false

    set("FORGE_NIX_ENV", "true")
    assert config()[:forge_worker][:nix_env] == true
  end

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

  describe "FORGE_ENV_FILE" do
    defp env_file(text) do
      path = Path.join(ForgeTest.Case.tmp_dir(), "worker.env")
      File.write!(path, text)
      set("FORGE_ENV_FILE", path)
      path
    end

    test "its lines become the environment the rest of the file reads" do
      env_file("""
      # the machine's own
      FORGE_CLAUDE_MODEL=opus

      FORGE_CLAUDE_EFFORT=high=er
      """)

      opts = harness_opts()

      assert opts[:model] == "opus"
      # Split at the first `=`: a value may hold more.
      assert opts[:effort] == "high=er"
    end

    test "spaces around the = are not part of the name or the value, which a hand-edited file has" do
      env_file("FORGE_CLAUDE_MODEL = opus\nFORGE_CLAUDE_EFFORT =   high  \n")

      opts = harness_opts()

      assert opts[:model] == "opus"
      assert opts[:effort] == "high"
    end

    test "a variable that is already set is not overridden" do
      set("FORGE_CLAUDE_MODEL", "sonnet")
      env_file("FORGE_CLAUDE_MODEL=opus\nFORGE_CLAUDE_EFFORT=high\n")

      opts = harness_opts()

      assert opts[:model] == "sonnet"
      assert opts[:effort] == "high"
    end

    test "a byte order mark and carriage returns, which Notepad writes, are not part of anything" do
      env_file("\uFEFFFORGE_CLAUDE_MODEL=opus\r\nFORGE_CLAUDE_EFFORT=high\r\n")

      opts = harness_opts()

      assert opts[:model] == "opus"
      assert opts[:effort] == "high"
    end

    test "a line that is not NAME=value is an error naming the file and the line" do
      path = env_file("FORGE_CLAUDE_MODEL=opus\nthis is not a setting\n")

      error =
        try do
          config()
        rescue
          e in RuntimeError -> e.message
        end

      assert error =~ path
      assert error =~ "line 2"
    end

    test "a file that cannot be read is an error naming it, not a machine without its token" do
      set("FORGE_ENV_FILE", Path.join(ForgeTest.Case.tmp_dir(), "no-such.env"))

      error =
        try do
          config()
        rescue
          e in RuntimeError -> e.message
        end

      assert error =~ "no-such.env"
      assert error =~ "cannot be read"
    end
  end
end
