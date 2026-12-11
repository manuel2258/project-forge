defmodule ForgeWorker.Job.Mcp do
  @moduledoc """
  Forge's MCP server, handed to every agent job and every conversation (`docs/design/api-and-ui.md`
  § MCP): where it is, the job's own credential for it, and the files a harness reads it from.
  **A command job has none of this**: it is started by `ForgeWorker.Job.Command`, which neither
  composes `env/0` nor puts `:mcp` among harness options.

  The credential is the job's own git token, which the platform accepts at its MCP door for a job
  of an agent or a chat (`docs/design/tokens.md`). The job already holds it in its environment as
  `$FORGE_GIT_TOKEN`, so a file that holds it is read by no one new.

  **The secret never goes in argv, an event or a log line.** It is carried in the harness options
  behind a closure, as the inference credential is, which prints as a function in a crash report;
  it is written to a file in the job's `HOME` that the job's user alone can open (mode 0600, made
  before the slice hands the directory over); and a driver puts only that file's *path* on the
  command line. `HOME` is outside the checkout and outside what is uploaded: a session upload reads
  `.claude/projects` or `.codex/sessions` and nothing else (`ForgeWorker.Job.Dir`).
  """

  alias ForgeWorker.Config
  alias ForgeWorker.Job.Dir

  # The environment variable the job's token is in; Codex is told this name and reads the value.
  @token_env "FORGE_GIT_TOKEN"

  @doc "The name of the environment variable that holds the job's token."
  @spec token_env() :: String.t()
  def token_env, do: @token_env

  @doc """
  Puts `:mcp` — `%{url: mcp_url, token: fun}`, the token behind a zero-arity function — among
  `harness_opts` for an assignment that carries a git token, and removes it for one that does not
  or for a worker that has no platform to name.
  """
  @spec put(keyword(), map()) :: keyword()
  def put(harness_opts, %{"git" => %{"token" => token}}) when is_binary(token) do
    case Config.mcp_url() do
      nil -> Keyword.delete(harness_opts, :mcp)
      url -> Keyword.put(harness_opts, :mcp, %{url: url, token: fn -> token end})
    end
  end

  def put(harness_opts, _assignment), do: Keyword.delete(harness_opts, :mcp)

  @doc """
  The two addresses a job's process is told, as `FORGE_MCP_URL` and `FORGE_API_URL`: the server's
  and the JSON API's, both under the platform the worker dials. None for a worker with no platform.
  """
  @spec env() :: [{String.t(), String.t()}]
  def env do
    for {name, url} <- [{"FORGE_MCP_URL", Config.mcp_url()}, {"FORGE_API_URL", Config.api_url()}],
        is_binary(url),
        do: {name, url}
  end

  @doc "The file Claude Code is given as `--mcp-config`, in the job's own `HOME`."
  @spec claude_config_path(String.t()) :: String.t()
  def claude_config_path(job_dir), do: Path.join(Dir.home_dir(job_dir), ".forge-mcp.json")

  @doc """
  Writes Claude Code's MCP configuration for `mcp` (`put/2`'s option), mode 0600, and returns its
  path — or removes a file an earlier run left, and returns nil, when there is none to write.
  """
  @spec write_claude_config(String.t(), map() | nil) :: String.t() | nil
  def write_claude_config(job_dir, nil) do
    File.rm(claude_config_path(job_dir))
    nil
  end

  def write_claude_config(job_dir, %{url: url, token: token}) do
    path = claude_config_path(job_dir)

    config = %{
      "mcpServers" => %{
        "forge" => %{
          "type" => "http",
          "url" => url,
          "headers" => %{"Authorization" => "Bearer " <> token.()}
        }
      }
    }

    Dir.write_private!(path, Jason.encode!(config))
    path
  end

  @doc """
  Writes Codex's configuration in `$CODEX_HOME` (`home/.codex/config.toml`): the server and the
  **name** of the variable its token is in (`bearer_token_env_var`), never the token. Nothing else
  of the driver's is kept in this file (its login is `auth.json`), so it is written whole. Removes
  the file when there is no server to name.
  """
  @spec write_codex_config(String.t(), map() | nil) :: :ok
  def write_codex_config(job_dir, mcp) do
    dir = Path.join(Dir.home_dir(job_dir), ".codex")
    path = Path.join(dir, "config.toml")

    case mcp do
      nil ->
        # Only in a real directory: `File.rm/1` would follow a link planted at `.codex`.
        if match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)), do: File.rm(path)
        :ok

      %{url: url} ->
        real_dir!(dir)

        Dir.write_private!(path, """
        [mcp_servers.forge]
        url = #{Jason.encode!(url)}
        bearer_token_env_var = #{Jason.encode!(@token_env)}
        """)
    end
  end

  # The directory is the job's user's from an earlier run, so it is looked at without following a
  # link (`lstat`, the model `File.write/2` below does not share): a link planted at `.codex` would
  # have the worker, as root, write wherever it points. Whatever is there that is not a directory
  # is removed.
  defp real_dir!(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, _not_a_directory} ->
        File.rm_rf!(dir)
        File.mkdir!(dir)

      {:error, :enoent} ->
        File.mkdir!(dir)
    end
  end
end
