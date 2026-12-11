defmodule ForgeWorker.Job.McpTest do
  @moduledoc """
  Forge's MCP server as a job is given it (`ForgeWorker.Job.Mcp`): the address, the job's own token
  as its credential, and the two files the harnesses read it from. **The token is in the file and in
  the environment, and in no argument.**
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures

  alias ForgeWorker.Harness.{ClaudeCode, Codex}
  alias ForgeWorker.Job.Mcp

  @token "job-token-never-in-argv"

  setup do
    ForgeTest.Config.put(:forge_worker, :platform_url, "http://platform.test")
    job_dir = Path.join(tmp_dir("mcp"), "job")
    File.mkdir_p!(Path.join(job_dir, "home"))
    %{job_dir: job_dir, mcp: %{url: "http://platform.test/mcp", token: fn -> @token end}}
  end

  defp mode(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

  describe "put/2" do
    test "an assignment with a token gets the server's address and the token behind a function" do
      opts = Mcp.put([model: "haiku"], %{"git" => %{"url" => "u", "token" => @token}})

      assert %{url: "http://platform.test/mcp", token: token} = Keyword.fetch!(opts, :mcp)
      assert is_function(token, 0)
      assert token.() == @token
      assert opts[:model] == "haiku"

      # A crash report or `:sys.get_state/1` prints a function, never what it holds.
      refute inspect(opts) =~ @token
    end

    test "an assignment with no token, or a worker with no platform, gets none" do
      stale = [mcp: %{url: "x", token: fn -> "t" end}]

      refute Keyword.has_key?(Mcp.put(stale, %{"git" => %{"url" => "u", "token" => nil}}), :mcp)
      refute Keyword.has_key?(Mcp.put(stale, %{"git" => %{"url" => "u"}}), :mcp)
      refute Keyword.has_key?(Mcp.put(stale, %{}), :mcp)

      ForgeTest.Config.put(:forge_worker, :system_env, %{})
      ForgeTest.Config.delete(:forge_worker, :platform_url)
      refute Keyword.has_key?(Mcp.put(stale, %{"git" => %{"token" => "t"}}), :mcp)
    end
  end

  test "env names the server and the API, under the platform the worker dials" do
    assert Mcp.env() == [
             {"FORGE_MCP_URL", "http://platform.test/mcp"},
             {"FORGE_API_URL", "http://platform.test/api/v1"}
           ]

    ForgeTest.Config.delete(:forge_worker, :platform_url)
    ForgeTest.Config.put(:forge_worker, :system_env, %{})
    assert Mcp.env() == []
  end

  describe "Claude Code" do
    test "its config is closed to everyone but the job's user, and holds the URL and the header",
         %{job_dir: job_dir, mcp: mcp} do
      assert :ok = ClaudeCode.prepare(spec(), job_dir, mcp: mcp)

      path = Mcp.claude_config_path(job_dir)
      assert path == Path.join(job_dir, "home/.forge-mcp.json")
      assert mode(path) == 0o600

      assert Jason.decode!(File.read!(path)) == %{
               "mcpServers" => %{
                 "forge" => %{
                   "type" => "http",
                   "url" => "http://platform.test/mcp",
                   "headers" => %{"Authorization" => "Bearer " <> @token}
                 }
               }
             }
    end

    test "an older file is replaced, whatever it was, and removed when there is no server",
         %{job_dir: job_dir, mcp: mcp} do
      path = Mcp.claude_config_path(job_dir)
      File.write!(path, "old")
      File.chmod!(path, 0o644)
      :ok = ClaudeCode.prepare(spec(), job_dir, mcp: mcp)
      assert mode(path) == 0o600
      refute File.read!(path) =~ "old"

      :ok = ClaudeCode.prepare(spec(), job_dir, [])
      refute File.exists?(path)
    end

    # The file is in the job user's own `HOME` and an earlier run's job could have planted a link
    # there: it is replaced by a file of its own, or the token would be written where it points.
    test "a link planted at the config is replaced, not followed",
         %{job_dir: job_dir, mcp: mcp} do
      elsewhere = Path.join(Path.dirname(job_dir), "elsewhere.json")
      File.write!(elsewhere, "kept")
      path = Mcp.claude_config_path(job_dir)
      File.ln_s!(elsewhere, path)

      :ok = ClaudeCode.prepare(spec(), job_dir, mcp: mcp)

      assert File.read!(elsewhere) == "kept"
      assert {:ok, %File.Stat{type: :regular}} = File.lstat(path)
      assert File.read!(path) =~ @token
      assert mode(path) == 0o600
    end

    test "the command line carries the path and the strict flag, and never the token",
         %{job_dir: job_dir, mcp: mcp} do
      {_exe, args, env} = ClaudeCode.command(spec(), job_dir, mcp: mcp)

      path = Mcp.claude_config_path(job_dir)
      assert ["--mcp-config", ^path, "--strict-mcp-config"] = Enum.slice(args, mcp_index(args), 3)
      refute Enum.any?(args, &String.contains?(&1, @token))
      refute inspect(env) =~ @token

      # The flag is the driver's, in either shape, and only when there is a server.
      {_exe, streaming, _env} = ClaudeCode.command(spec(), job_dir, mcp: mcp, mode: :streaming)
      assert "--strict-mcp-config" in streaming

      {_exe, none, _env} = ClaudeCode.command(spec(), job_dir, [])
      refute "--mcp-config" in none
      refute "--strict-mcp-config" in none
    end

    defp mcp_index(args), do: Enum.find_index(args, &(&1 == "--mcp-config"))
  end

  describe "Codex" do
    test "its config names the server and the variable the token is in, and holds no token",
         %{job_dir: job_dir, mcp: mcp} do
      assert :ok = Codex.prepare(spec(), job_dir, mcp: mcp)

      path = Path.join(job_dir, "home/.codex/config.toml")
      assert mode(path) == 0o600

      assert File.read!(path) == """
             [mcp_servers.forge]
             url = "http://platform.test/mcp"
             bearer_token_env_var = "FORGE_GIT_TOKEN"
             """

      refute File.read!(path) =~ @token
    end

    # The directory is the job user's from an earlier run: a link planted there is replaced and not
    # followed, or the worker would write where it points.
    test "a link planted at .codex is not followed", %{job_dir: job_dir, mcp: mcp} do
      elsewhere = Path.join(Path.dirname(job_dir), "elsewhere")
      File.mkdir_p!(elsewhere)
      File.ln_s!(elsewhere, Path.join(job_dir, "home/.codex"))

      :ok = Codex.prepare(spec(), job_dir, mcp: mcp)
      assert File.ls!(elsewhere) == []
      assert {:ok, %File.Stat{type: :directory}} = File.lstat(Path.join(job_dir, "home/.codex"))
      assert File.exists?(Path.join(job_dir, "home/.codex/config.toml"))

      # And taking the file away does not follow one either.
      File.rm_rf!(Path.join(job_dir, "home/.codex"))
      File.write!(Path.join(elsewhere, "config.toml"), "kept")
      File.ln_s!(elsewhere, Path.join(job_dir, "home/.codex"))
      :ok = Codex.prepare(spec(), job_dir, [])
      assert File.read!(Path.join(elsewhere, "config.toml")) == "kept"
    end

    test "an older file is removed when there is no server, and its argv never changes",
         %{job_dir: job_dir, mcp: mcp} do
      :ok = Codex.prepare(spec(), job_dir, mcp: mcp)
      :ok = Codex.prepare(spec(), job_dir, [])
      refute File.exists?(Path.join(job_dir, "home/.codex/config.toml"))

      assert Codex.command(nil, job_dir, mcp: mcp) == Codex.command(nil, job_dir, [])
    end
  end

  describe "ForgeWorker.Harness.prepare/4" do
    test "asks a driver that writes files to, and a driver that has none is nothing",
         %{job_dir: job_dir, mcp: mcp} do
      assert :ok = ForgeWorker.Harness.prepare(ClaudeCode, spec(), job_dir, mcp: mcp)
      assert File.exists?(Mcp.claude_config_path(job_dir))

      assert :ok =
               ForgeWorker.Harness.prepare(
                 ForgeWorker.LinkTest.RaisingHarness,
                 spec(),
                 job_dir,
                 []
               )
    end
  end
end
