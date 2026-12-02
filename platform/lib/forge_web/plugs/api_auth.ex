defmodule ForgeWeb.Plugs.ApiAuth do
  @moduledoc """
  Authenticates API and MCP requests by bearer token and assigns the current scope.

  One kind of bearer (`docs/design/tokens.md`): a token a person or a project owns
  (`Forge.Git.Tokens.authenticate/2`). **Every request carries a token**, so the scope has one: a
  person's token also carries its owner as `user`. The door (`:api` or `:mcp`, the plug's option) is
  what the token's *last used through* says. Every failure — unknown, expired, revoked, a job's, a
  suspended owner — is the same 401, so the response says nothing about which.
  """

  import Plug.Conn

  alias Forge.Accounts.Scope
  alias Forge.Git.Tokens

  def init(opts), do: Keyword.get(opts, :door, :api)

  def call(conn, door) do
    with [header] <- get_req_header(conn, "authorization"),
         {:ok, secret} <- bearer(header),
         {:ok, token} <- Tokens.authenticate(secret, door) do
      assign(conn, :current_scope, Scope.for_token(token))
    else
      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{
          error: %{reason: "unauthorized", detail: "a valid bearer token is required"}
        })
        |> halt()
    end
  end

  # The scheme is case-insensitive (RFC 9110); clients send both `Bearer` and `bearer`.
  defp bearer(header) do
    case String.split(header, " ", parts: 2) do
      [scheme, token] ->
        if String.downcase(scheme) == "bearer" and String.trim(token) != "",
          do: {:ok, String.trim(token)},
          else: :error

      _ ->
        :error
    end
  end
end
