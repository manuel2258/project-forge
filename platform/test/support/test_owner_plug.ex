defmodule Forge.TestOwnerPlug do
  @moduledoc """
  Ties a request the endpoint serves to the test that made it (`docs/design/testing.md` § No global
  state, the database across processes the test does not start).

  The endpoint's request process is started by the listener, not by a test: it has no `$callers`,
  the SQL sandbox has not allowed it and `ForgeTest.Config` finds no test's values for it. A caller
  the test controls but the BEAM does not own — `git` over smart HTTP — sends `header/0`, and this
  plug, which the endpoint has **in `:test` only**, allows the
  request's process to the test's database connection and tells `ForgeTest.Owner` whose request it
  is. Without the header it does nothing.
  """

  @behaviour Plug

  @name "x-forge-test-owner"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with [token | _same] <- Plug.Conn.get_req_header(conn, @name),
         {:ok, owner} <- decode(token) do
      Ecto.Adapters.SQL.Sandbox.allow(Forge.Repo, owner, self())
      ForgeTest.Owner.allow(owner, self())
    end

    conn
  end

  @doc "The header a request of the calling test carries, as `Name: value` for `git -c http.extraHeader=`."
  @spec header(pid()) :: String.t()
  def header(owner \\ self()), do: "X-Forge-Test-Owner: " <> value(owner)

  @doc """
  What `git` needs in its environment to send `header/1` on every HTTP request it makes
  (`GIT_CONFIG_COUNT`: no command line to change). A test sets it as `:git_env` for itself
  (`Forge.TestDirs`), so the platform's own git — a mirror push from a hook, say — is attributed to
  the test as well.
  """
  @spec git_env(pid()) :: [{String.t(), String.t()}]
  def git_env(owner \\ self()) do
    [
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "http.extraHeader"},
      {"GIT_CONFIG_VALUE_0", header(owner)}
    ]
  end

  @doc "The header's value alone, for a client that takes headers as pairs."
  @spec value(pid()) :: String.t()
  def value(owner \\ self()), do: Base.url_encode64(:erlang.term_to_binary(owner))

  defp decode(token) do
    with {:ok, binary} <- Base.url_decode64(token),
         owner when is_pid(owner) <- :erlang.binary_to_term(binary, [:safe]) do
      {:ok, owner}
    else
      _ -> :error
    end
  end
end
