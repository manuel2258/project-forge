defmodule ForgeWeb.Plugs.ApiAccess do
  @moduledoc """
  The refusal a token meets **before an API action looks anything up**: its area
  (`docs/design/tokens.md` § The areas). Runs first in every API controller:

      plug ForgeWeb.Plugs.ApiAccess, needs: @needs

  `@needs` maps each action to what it needs: `{area, :read | :write}`, `:baseline` (every token),
  `:register_projects`, or `{:person, need}` — a person's token only, so a project's is refused
  whatever it holds. **An action missing from the map is refused** (403): the default is to deny,
  so a route added without a need is a failing test and never an open door.

  A refusal is 403 `forbidden` naming the area and level (`this token needs tickets: write`), said
  by `ForgeWeb.Api.FallbackController` as it says the same refusal from an operation. It runs
  before the ticket is loaded, so the refusal says nothing about whether the ticket exists — a read
  token cannot use it to probe. Reach (404) is `ForgeWeb.Api.Reach`'s and the operation asks both
  again (`Forge.Operator`).
  """

  import Plug.Conn

  alias Forge.Accounts.Scope
  alias Forge.Tokens.Guard
  alias ForgeWeb.Api.FallbackController

  def init(opts), do: Keyword.fetch!(opts, :needs)

  def call(conn, needs) do
    %Scope{token: token} = conn.assigns.current_scope

    case Map.fetch(needs, Phoenix.Controller.action_name(conn)) do
      {:ok, need} -> check(conn, token, need)
      :error -> forbidden(conn, "this route is not open to tokens")
    end
  end

  defp check(conn, token, {:person, need}) do
    if is_binary(Guard.person_id(token)),
      do: check(conn, token, need),
      else: forbidden(conn, "a project's token cannot do this; it is a person's")
  end

  defp check(conn, token, need) do
    case Guard.area(token, need) do
      :ok ->
        conn

      {:error, {:forbidden, _need} = refusal} ->
        conn |> FallbackController.call({:error, refusal}) |> halt()
    end
  end

  defp forbidden(conn, detail) do
    conn
    |> put_status(:forbidden)
    |> Phoenix.Controller.json(%{error: %{reason: "forbidden", detail: detail}})
    |> halt()
  end
end
