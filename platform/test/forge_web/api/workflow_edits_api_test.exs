defmodule ForgeWeb.Api.WorkflowEditsApiTest do
  @moduledoc """
  The switch that lets a ticket change its own workflow, over the JSON API
  (`docs/design/own-workflow.md` § The switch): **a person's own act**. A person's token with
  Tickets write turns it on and off; a project's token, a job's token (granted more or not) and a read
  token are refused, and the ticket's JSON says whether it is on and where its pin was read from.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures
  import Forge.GitFixtures

  alias Forge.Git.{Token, Tokens}
  alias Forge.{Projects, Repo, Tickets}

  setup %{conn: conn} do
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    user = user_fixture()
    {:ok, project} = Projects.register(%{name: "we-#{n()}", repo_path: seeded_repo()}, user)
    {:ok, ticket} = Tickets.admit(project, %{title: "Own it"}, {:user, user.id})

    %{
      conn: put_req_header(conn, "authorization", "Bearer " <> api_token_fixture(user, "test")),
      user: user,
      project: project,
      ticket: ticket
    }
  end

  defp n, do: System.unique_integer([:positive])
  defp as(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)
  defp ticket_url(project, ticket), do: "/api/v1/tickets/#{project.name}/#{ticket.number}"

  test "a person's token turns it on and off, and the ticket says so", ctx do
    assert %{"ticket" => %{"workflow_edits" => false, "workflow_from" => "default"}} =
             ctx.conn |> get(ticket_url(ctx.project, ctx.ticket)) |> json_response(200)

    assert %{"workflow_edits" => true} =
             ctx.conn
             |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", %{"on" => true})
             |> json_response(200)

    assert Tickets.get!(ctx.ticket.id).workflow_edits

    assert %{"workflow_edits" => false} =
             ctx.conn
             |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", %{"on" => false})
             |> json_response(200)

    refute Tickets.get!(ctx.ticket.id).workflow_edits
  end

  test "the event says it came through the API", ctx do
    ctx.conn |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", %{"on" => true})

    assert [%{payload: %{"on" => true, "via" => "api"}}] =
             ctx.ticket.id
             |> Forge.Events.for_ticket()
             |> Enum.filter(&(&1.type == "ticket.workflow_edits"))
  end

  test "a body that does not say on or off is refused and changes nothing", ctx do
    for body <- [%{}, %{"on" => "yes"}, %{"on" => nil}] do
      assert ctx.conn
             |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", body)
             |> json_response(400)
    end

    refute Tickets.get!(ctx.ticket.id).workflow_edits
  end

  test "a project's token is refused, whatever it holds", ctx do
    {:ok, secret, _row} =
      Tokens.issue(ctx.project, name: "ci", git: :reader, api: :write)

    assert ctx.conn
           |> as(secret)
           |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", %{"on" => true})
           |> response(403)

    refute Tickets.get!(ctx.ticket.id).workflow_edits
  end

  test "a job's token is refused even when it was given write", ctx do
    [job | _] = Forge.Jobs.for_ticket(ctx.ticket.id)

    {:ok, secret, row} =
      Tokens.issue(ctx.project, job_id: job.id, ref: "refs/heads/" <> ctx.ticket.branch)

    # Past the changeset, which refuses a job's token that opens the API: straight in the table.
    {1, _} =
      Repo.update_all(from(t in Token, where: t.id == ^row.id),
        set: [areas: Forge.Tokens.Areas.all(:write)]
      )

    assert ctx.conn
           |> as(secret)
           |> post(ticket_url(ctx.project, ctx.ticket) <> "/workflow-edits", %{"on" => true})
           |> response(403)

    refute Tickets.get!(ctx.ticket.id).workflow_edits
  end

  test "a ticket is admitted with it on when a person asks, and off otherwise", ctx do
    url = "/api/v1/projects/#{ctx.project.name}/tickets"

    assert %{"workflow_edits" => true} =
             ctx.conn
             |> post(url, %{"title" => "On", "on_hold" => true, "workflow_edits" => true})
             |> json_response(201)

    assert %{"workflow_edits" => false} =
             ctx.conn
             |> post(url, %{"title" => "Off", "on_hold" => true, "workflow_edits" => "maybe"})
             |> json_response(201)
  end

  test "a project's token cannot admit a ticket with it on", ctx do
    {:ok, secret, _row} = Tokens.issue(ctx.project, name: "ci", git: :reader, api: :write)

    conn =
      ctx.conn
      |> as(secret)
      |> post("/api/v1/projects/#{ctx.project.name}/tickets", %{
        "title" => "On",
        "on_hold" => true,
        "workflow_edits" => true
      })

    assert conn.status in [401, 403, 404]
    assert Enum.all?(Tickets.list(ctx.project), &(not &1.workflow_edits))
  end
end
