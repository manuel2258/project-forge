defmodule Forge.TestOwnerPlug do
  @moduledoc """
  Ties a request the endpoint serves to the test that made it (`docs/design/testing.md` § No global
  state, the database across processes the test does not start).

  The endpoint's request process is started by the listener, not by a test: it has no `$callers`,
  the SQL sandbox has not allowed it and `ForgeTest.Config` finds no test's values for it. A caller
  the test controls but the BEAM does not own — `git` over smart HTTP — sends `header/0`, and a
  browser, whose headers no test controls, carries the token in its user agent (`user_agent/1`).
  This plug, which the endpoint has **in `:test` only**, allows the request's process to the test's
  database connection and tells `ForgeTest.Owner` whose request it is; `on_mount/4` does the same
  for a LiveView's own process. A request with neither does nothing.
  """

  @behaviour Plug

  @name "x-forge-test-owner"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with {:ok, owner} <- owner_of(conn) do
      allow(owner, self())
    end

    conn
  end

  # The header says whose request it is; a browser, which no test controls the headers of, says it
  # in its user agent (`user_agent/1`), which is on every request it makes, a service worker's and a
  # socket's included.
  defp owner_of(conn) do
    case Plug.Conn.get_req_header(conn, @name) do
      [token | _same] -> decode(token)
      [] -> conn |> Plug.Conn.get_req_header("user-agent") |> from_user_agents()
    end
  end

  defp allow(owner, pid) do
    Ecto.Adapters.SQL.Sandbox.allow(Forge.Repo, owner, pid)
    ForgeTest.Owner.allow(owner, pid)
  end

  @agent ~r|forge-test-owner/([A-Za-z0-9_=-]+)|

  @doc """
  The user agent of a browser a test drives: a text that ends in the test's token, which `call/2`
  reads from the request and `on_mount/4` from the socket's connect info. An agent that is not
  shaped like one is a request of no test.
  """
  @spec user_agent(pid()) :: String.t()
  def user_agent(owner \\ test_pid()), do: "forge-test-owner/" <> value(owner)

  @doc "The text `agent` is, with this test's token on the end: what a test that sets its own user agent sends."
  @spec user_agent(String.t(), pid()) :: String.t()
  def user_agent(agent, owner), do: agent <> " " <> user_agent(owner)

  defp from_user_agents([agent | _same]) when is_binary(agent) do
    case Regex.run(@agent, agent) do
      [_, token] -> decode(token)
      _ -> :error
    end
  end

  defp from_user_agents(_none), do: :error

  @doc """
  A LiveView's own process is not the request's: it is started by the socket, and the user agent of
  the browser arrives as the socket's connect info (`:user_agent`, in the endpoint's `/live` socket in
  `:test`). Every `live_session` of the router runs this first (`@owner_mount` in `router.ex`, `:test` only),
  and the process is allowed to the test's database connection and settings as a request's is.
  """
  def on_mount(:default, _params, _session, socket) do
    if Phoenix.LiveView.connected?(socket) do
      with agent when is_binary(agent) <- connect_agent(socket),
           {:ok, owner} <- from_user_agents([agent]) do
        allow(owner, self())
      end
    end

    {:cont, socket}
  end

  # A LiveView that is nested has no connect info of its own, and asking raises.
  defp connect_agent(socket) do
    Phoenix.LiveView.get_connect_info(socket, :user_agent)
  rescue
    ArgumentError -> nil
  end

  @doc "The header a request of the calling test carries, as `Name: value` for `git -c http.extraHeader=`."
  @spec header(pid()) :: String.t()
  def header(owner \\ test_pid()), do: "X-Forge-Test-Owner: " <> value(owner)

  @doc """
  The test a process belongs to (itself, a task it started, a process it was allowed): the header of
  a request made from a task is the test's, so the request is the test's too.
  """
  @spec test_pid() :: pid()
  def test_pid do
    case ForgeTest.Owner.info(self()) do
      %{pid: pid} -> pid
      nil -> self()
    end
  end

  @doc """
  What `git` needs in its environment to send `header/1` on every HTTP request it makes. A test
  sets it as `:git_env` for itself (`Forge.TestDirs`), so the platform's own git is attributed to
  the test as well.

  **Two ways, because one is lost on the way to a hook.** `GIT_CONFIG_COUNT` and its keys reach a
  `git` the platform starts, but `git receive-pack` hands a hook the keys and *not the count*
  (seen with git 2.56.1: a `post-receive` hook has `GIT_CONFIG_KEY_0` and `GIT_CONFIG_VALUE_0` and no `GIT_CONFIG_COUNT`), so the mirror push a
  `post-receive` hook makes sent no header and its request had no owner: the 500 `ForgeWeb.GitHttpTest`
  and four other modules stayed on the legacy list for (`docs/design/testing.md` § The legacy list).
  `GIT_CONFIG_GLOBAL`, a file under `dir` holding the same header, is passed on to a hook unchanged.
  """
  @spec git_env(pid(), String.t() | nil) :: [{String.t(), String.t()}]
  def git_env(owner \\ test_pid(), dir \\ nil) do
    [
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "http.extraHeader"},
      {"GIT_CONFIG_VALUE_0", header(owner)}
    ] ++ global_config(owner, dir)
  end

  defp global_config(_owner, nil), do: []

  defp global_config(owner, dir) do
    file = Path.join(dir, "gitconfig-owner")
    File.write!(file, "[http]\n\textraHeader = #{header(owner)}\n")
    [{"GIT_CONFIG_GLOBAL", file}]
  end

  @doc "The header's value alone, for a client that takes headers as pairs."
  @spec value(pid()) :: String.t()
  def value(owner \\ test_pid()), do: Base.url_encode64(:erlang.term_to_binary(owner))

  defp decode(token) do
    with {:ok, binary} <- Base.url_decode64(token),
         owner when is_pid(owner) <- :erlang.binary_to_term(binary, [:safe]) do
      {:ok, owner}
    else
      _ -> :error
    end
  end
end
