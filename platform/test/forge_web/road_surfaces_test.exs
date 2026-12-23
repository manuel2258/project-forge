defmodule ForgeWeb.RoadSurfacesTest do
  @moduledoc """
  The documents a person's move is refused for are listed on every surface that offers it, and
  they are the same list (ticket 91, criterion 10, `docs/design/outside-work.md` § Hand-back):
  the JSON API's `steps[].missing`, MCP's `get_ticket` and a chat's `jumps[].missing`.

  The fixture is `Forge.MergeFixtures.road_workflow/0` with a ticket at rest in `refining`. Its
  `checking` is a command state that reads nothing itself, so a check of the target alone would
  list nothing for it; every document listed is a need of a later step on the road
  (`reviewing`), which is what each test aims at.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Forge.MergeFixtures, only: [road_files: 0]

  alias Forge.{Conversations, Jobs, Operator, Repo, Tickets}
  alias Forge.Git.Tokens

  @on_the_road ["implementation.md", "refinement.md", "triage.md"]

  setup %{conn: conn} do
    {:ok, project} =
      register_owned!(%{
        name: "surf-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo(road_files())
      })

    user = member_fixture(project)
    funded!(project)

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, secret, _token} = Tokens.issue(project, name: "agent", git: :developer, api: :write)

    {:ok, ticket} = Operator.admit(project, user, %{title: "An idea", on_hold: false})
    ticket = rest_in(ticket, "refining")

    %{
      conn: put_req_header(conn, "authorization", "Bearer " <> secret),
      project: project,
      user: user,
      ticket: ticket
    }
  end

  # The ticket at rest in `state` with no job live.
  defp rest_in(ticket, state) do
    for job <- Jobs.for_ticket(ticket.id), job.status in [:pending, :running] do
      job
      |> Forge.Jobs.Job.progress_changeset(%{status: :finished, outcome: :converged})
      |> Repo.update!()
    end

    ticket |> Ecto.Changeset.change(state: state, status: :stuck) |> Repo.update!()
  end

  defp missing_of(steps, state) do
    assert %{"missing" => missing} = Enum.find(steps, &(&1["state"] == state))
    Enum.sort(missing)
  end

  test "the API's steps list what the road to checking needs, not what checking reads", ctx do
    %{conn: conn, project: project, user: user, ticket: ticket} = ctx
    {:ok, _taken} = Operator.take_over(ticket, user)

    assert %{"ticket" => %{"steps" => steps}} =
             conn |> get("/api/v1/tickets/#{project.name}/#{ticket.number}") |> json_response(200)

    assert missing_of(steps, "checking") == @on_the_road
    assert missing_of(steps, "refining") == []
  end

  test "MCP's get_ticket lists the same documents", ctx do
    %{conn: conn, project: project, user: user, ticket: ticket} = ctx
    {:ok, _taken} = Operator.take_over(ticket, user)

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "get_ticket",
        "arguments" => %{"project" => project.name, "number" => ticket.number}
      }
    }

    assert %{"result" => %{"isError" => false, "structuredContent" => data}} =
             conn
             |> put_req_header("content-type", "application/json")
             |> post("/mcp", Jason.encode!(body))
             |> json_response(200)

    assert missing_of(data["ticket"]["steps"], "checking") == @on_the_road
  end

  test "a chat's jumps list the same documents", %{project: project, ticket: ticket} do
    {:ok, chat} = Conversations.open(project, "about this", ticket: ticket)

    spec = Jobs.assignment(chat, Tickets.get!(ticket.id), project, "token")["spec"]
    jumps = Map.new(spec["moving"]["jumps"], &{&1["to"], &1})

    assert Enum.sort(jumps["checking"]["missing"]) == @on_the_road
  end
end
