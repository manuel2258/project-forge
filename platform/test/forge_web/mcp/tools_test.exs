defmodule ForgeWeb.Mcp.ToolsTest do
  @moduledoc """
  What MCP's tool list shows a token and what each tool needs (`docs/design/tokens.md` § The one
  guard). Pure: a token is a struct here, because the list and the need are asked of its areas and
  nothing else. The list is a courtesy; a call is refused on the need whether or not it was listed
  (`ForgeWeb.McpTest`).
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Accounts.Scope
  alias Forge.Git.Token
  alias Forge.Tokens.Areas
  alias ForgeWeb.Mcp.Tools

  # Each tool and the API route it is the twin of: a tool needs what its route does.
  @twins %{
    "whoami" => {:get, "/api/v1/me"},
    "list_projects" => {:get, "/api/v1/projects"},
    "get_project" => {:get, "/api/v1/projects/:project"},
    "list_tickets" => {:get, "/api/v1/tickets"},
    "get_ticket" => {:get, "/api/v1/tickets/:project/:number"},
    "ticket_events" => {:get, "/api/v1/tickets/:project/:number/events"},
    "get_change" => {:get, "/api/v1/tickets/:project/:number/review"},
    "get_command_steps" => {:get, "/api/v1/tickets/:project/:number/jobs/:job_id"},
    "list_documents" => {:get, "/api/v1/tickets/:project/:number/artifacts"},
    "read_document" => {:get, "/api/v1/tickets/:project/:number/artifacts/:name"},
    "list_builds" => {:get, "/api/v1/tickets/:project/:number/builds"},
    "list_build_folder" => {:get, "/api/v1/tickets/:project/:number/builds/:job_id/folder"},
    "read_build_file" => {:get, "/api/v1/tickets/:project/:number/builds/:job_id/file"},
    "download_build" => {:get, "/api/v1/tickets/:project/:number/builds/:job_id/download"},
    "list_pages" => {:get, "/api/v1/tickets/:project/:number/pages"},
    "read_page" => {:get, "/api/v1/tickets/:project/:number/pages/:name/data"},
    "write_page_key" => {:put, "/api/v1/tickets/:project/:number/pages/:name/data/:key"},
    "open_ticket" => {:post, "/api/v1/projects/:project/tickets"},
    "take_over" => {:post, "/api/v1/tickets/:project/:number/take-over"},
    "hand_back" => {:post, "/api/v1/tickets/:project/:number/hand-back"},
    "write_document" => {:post, "/api/v1/tickets/:project/:number/artifacts/:name"},
    "answer_question" => {:post, "/api/v1/tickets/:project/:number/answers"},
    "decide" => {:post, "/api/v1/tickets/:project/:number/approve"},
    "move_ticket" => {:post, "/api/v1/tickets/:project/:number/transition"},
    "run_again" => {:post, "/api/v1/tickets/:project/:number/retry"},
    "stop_run" => {:post, "/api/v1/tickets/:project/:number/stop"},
    "keep_job_work" => {:post, "/api/v1/tickets/:project/:number/keep-work"},
    "hold" => {:post, "/api/v1/tickets/:project/:number/hold"},
    "release" => {:post, "/api/v1/tickets/:project/:number/release"},
    "cancel" => {:post, "/api/v1/tickets/:project/:number/cancel"},
    "restore" => {:post, "/api/v1/tickets/:project/:number/restore"},
    "unpack_ticket" => {:post, "/api/v1/tickets/:project/:number/unpack"},
    "set_priority" => {:post, "/api/v1/tickets/:project/:number/priority"},
    "add_dependency" => {:post, "/api/v1/tickets/:project/:number/dependencies"},
    "remove_dependency" => {:delete, "/api/v1/tickets/:project/:number/dependencies/:on"}
  }

  # The tools that are no API route's twin: what they need is written here, once.
  @only_mcp %{
    "search_documents" => {:documents, :read},
    "list_jobs" => {:tickets, :read},
    "request_access" => :job
  }

  defp job_scope(kind, grant \\ nil) do
    %Scope{
      token: %Token{
        id: "t",
        job_id: "j",
        job: %Forge.Jobs.Job{id: "j", kind: kind},
        grant: grant,
        reach: :project,
        areas: Areas.build(%{})
      }
    }
  end

  defp scope(areas) do
    %Scope{
      token: %Token{id: "t", owner_id: "u", reach: :every_project, areas: Areas.build(areas)}
    }
  end

  defp names(scope), do: scope |> Tools.list() |> Enum.map(& &1["name"])

  test "every tool needs what its API twin's route needs" do
    routes = ForgeWeb.TokenRoutes.all()
    needs = Tools.needs()

    assert needs |> Map.keys() |> Enum.sort() ==
             (Map.keys(@twins) ++ Map.keys(@only_mcp)) |> Enum.sort()

    for {tool, route} <- @twins do
      assert needs[tool] == routes[route].need, tool
    end

    for {tool, need} <- @only_mcp, do: assert(needs[tool] == need, tool)
  end

  # The one tool only a job's token is offered, and a command's job has no token at the doors.
  test "request_access is offered to a job's token and to no other" do
    assert "request_access" in names(job_scope(:workflow))
    assert "request_access" in names(job_scope(:chat))
    refute "request_access" in names(scope(Map.new(Areas.areas(), &{&1, :write})))
    assert names(job_scope(:command)) == []
  end

  test "a job's token is offered the reading tools before a grant and a write tool after one" do
    before = names(job_scope(:workflow))
    assert "list_tickets" in before and "read_document" in before and "search_documents" in before
    refute "write_document" in before
    refute "decide" in before

    granted = %Forge.Grants.Grant{areas: Areas.build(%{documents: :write})}
    assert "write_document" in names(job_scope(:workflow, granted))
  end

  test "a token with no area is offered the baseline's tools and no more" do
    assert names(scope(%{})) |> Enum.sort() ==
             ~w(get_project list_projects list_tickets whoami)
  end

  test "a read of an area offers its reading tools and none that write" do
    offered = names(scope(%{documents: :read}))

    assert "list_documents" in offered and "read_document" in offered
    refute "write_document" in offered
    refute "get_ticket" in offered
    refute "list_pages" in offered
  end

  test "write includes read, and Decisions adds only what answers and decides" do
    offered = names(scope(%{pages: :write}))
    assert "read_page" in offered and "write_page_key" in offered

    decisions = names(scope(%{decisions: :write}))
    assert Enum.sort(decisions -- names(scope(%{}))) == ~w(answer_question decide move_ticket)
  end

  test "a token holding every area is offered every tool" do
    all = for area <- Areas.areas(), into: %{}, do: {area, :write}
    offered = Enum.sort(Map.keys(@twins) ++ ["list_jobs", "search_documents"])
    assert names(scope(all)) |> Enum.sort() == offered
  end
end
