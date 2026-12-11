defmodule ForgeWeb.JobAccessTest do
  @moduledoc """
  What a job's own token opens at forge's doors (`docs/design/tokens.md` § A job's access): its own
  project, read only, until a person lends it more; what a grant lends is checked on every use
  against the person who made it; and a job that has ended, or a command, opens nothing.

  The rules are `Forge.Tokens.Guard`'s and `Forge.Grants`'s; this is the test that they hold at the
  door, through the MCP endpoint a job is handed and the JSON API beside it, as the real token is
  presented. A failure here with the unit tests green means a door that does not ask the guard.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures
  import Ecto.Query, only: [from: 2]

  alias Forge.{Engine, Events, FakeWorker, Grants, Jobs, Operator, Projects, Repo, Tickets}
  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas

  setup %{conn: conn} do
    {:ok, project} =
      register_owned!(%{
        name: "acc-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    funded!(project)

    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    data_dir = tmp_dir("data")
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    member = member_fixture(project, :member)
    admin = member_fixture(project, :admin)
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, admin.id})
    [job] = Jobs.for_ticket(ticket.id)
    FakeWorker.assign(job, FakeWorker.connect())
    job = Jobs.get!(job.id)
    {:ok, secret, row} = Tokens.issue_for_job(job, ticket, project)

    %{
      conn: put_req_header(conn, "content-type", "application/json"),
      project: project,
      ticket: ticket,
      job: job,
      secret: secret,
      row: row,
      member: member,
      admin: admin
    }
  end

  defp as(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)

  defp rpc(conn, secret, method, params \\ %{}) do
    conn
    |> as(secret)
    |> post(
      "/mcp",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> json_response(200)
  end

  defp tool(conn, secret, name, args) do
    assert %{"result" => %{"isError" => error?, "structuredContent" => data}} =
             rpc(conn, secret, "tools/call", %{"name" => name, "arguments" => args})

    if error?, do: {:error, data}, else: {:ok, data}
  end

  defp grant!(job, user, attrs) do
    params =
      Map.merge(
        %{reach: :project, projects: [], areas: Areas.build(%{}), git: :none, git_ticket_id: nil},
        attrs
      )

    {:ok, _grant} = Operator.grant_access(job, user, params)
  end

  defp args(ctx), do: %{"project" => ctx.project.name, "number" => ctx.ticket.number}

  describe "before anyone grants anything" do
    test "it reads its own project and no other", ctx do
      other = project_fixture()
      ticket_fixture(%{project: other})

      assert {:ok, %{"tickets" => [%{"number" => number}]}} =
               tool(ctx.conn, ctx.secret, "list_tickets", %{})

      assert number == ctx.ticket.number

      assert {:ok, %{"ticket" => %{"number" => ^number}}} =
               tool(ctx.conn, ctx.secret, "get_ticket", args(ctx))

      assert {:error, %{"status" => 404}} =
               tool(ctx.conn, ctx.secret, "get_ticket", %{"project" => other.name, "number" => 1})
    end

    test "it writes nothing: a write tool names the area it lacks, and nothing changes", ctx do
      assert {:error, %{"status" => 403}} = tool(ctx.conn, ctx.secret, "hold", args(ctx))
      assert {:error, %{"status" => 403}} = tool(ctx.conn, ctx.secret, "cancel", args(ctx))
      refute Tickets.get!(ctx.ticket.id).held_at
    end

    test "it is offered the reading tools and the one that asks for more", ctx do
      assert %{"result" => %{"tools" => tools}} = rpc(ctx.conn, ctx.secret, "tools/list")
      names = Enum.map(tools, & &1["name"])

      assert "request_access" in names and "read_document" in names
      assert "search_documents" in names and "list_jobs" in names
      refute "hold" in names
      refute "write_document" in names
    end

    test "the JSON API takes it for reading and refuses it a write", ctx do
      path = "/api/v1/tickets/#{ctx.project.name}/#{ctx.ticket.number}"
      assert ctx.conn |> as(ctx.secret) |> get(path) |> json_response(200)
      assert ctx.conn |> as(ctx.secret) |> post(path <> "/hold") |> json_response(403)
    end

    test "a token of nothing, a revoked one and a command's open nothing", ctx do
      assert ctx.conn |> as("nonsense") |> get("/api/v1/tickets") |> json_response(401)

      command = job_fixture(%{ticket: ctx.ticket, kind: :command, attempt: 9})
      {:ok, command_secret, _row} = Tokens.issue_for_job(command, ctx.ticket, ctx.project)
      assert ctx.conn |> as(command_secret) |> get("/api/v1/tickets") |> json_response(401)

      assert ctx.conn |> as(command_secret) |> post("/mcp", "{}") |> json_response(401)

      Tokens.revoke_for_job(ctx.job.id)
      assert ctx.conn |> as(ctx.secret) |> get("/api/v1/tickets") |> json_response(401)
    end
  end

  describe "asking" do
    test "request_access records the request and ends the run: the job parks", ctx do
      assert {:ok, %{"requested" => true, "request_id" => id}} =
               tool(ctx.conn, ctx.secret, "request_access", %{
                 "reason" => "I need the docs of the sibling project",
                 "areas" => %{"documents" => "read"}
               })

      assert %{id: ^id, status: :open} = Grants.open_request(ctx.job)
      job_id = ctx.job.id
      assert_received {:cancel, ^job_id, :access_requested}
    end

    test "an over-long reason is refused whole, and nothing is recorded", ctx do
      long = String.duplicate("x", Grants.limits().reason + 1)

      assert {:error, %{"status" => 400}} =
               tool(ctx.conn, ctx.secret, "request_access", %{"reason" => long})

      assert Grants.open_request(ctx.job) == nil
    end

    test "a person's token has no such tool and is refused it", ctx do
      {:ok, person, _row} = Tokens.issue(ctx.project, name: "p", git: :reader, api: :write)

      assert %{"result" => %{"tools" => tools}} = rpc(ctx.conn, person, "tools/list")
      refute "request_access" in Enum.map(tools, & &1["name"])

      assert {:error, %{"status" => 403}} =
               tool(ctx.conn, person, "request_access", %{"reason" => "x"})
    end
  end

  describe "after a person grants" do
    test "the write is allowed, and recorded as the granter via the job", ctx do
      grant!(ctx.job, ctx.member, %{areas: Areas.build(%{tickets: :write})})

      assert {:ok, _held} = tool(ctx.conn, ctx.secret, "hold", args(ctx))
      assert Tickets.get!(ctx.ticket.id).held_at

      event = ctx.ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "ticket.held"))
      assert %{"kind" => "user", "id" => id, "via" => %{"job_id" => job_id}} = event.actor
      assert id == ctx.member.id and job_id == ctx.job.id
    end

    # **The mutation that matters**: read the grant once, when the token is made, instead of on every
    # use. The write after the withdrawal would then still go through.
    test "a withdrawal takes it away at once, for the next use", ctx do
      grant!(ctx.job, ctx.member, %{areas: Areas.build(%{tickets: :write})})
      assert {:ok, _} = tool(ctx.conn, ctx.secret, "hold", args(ctx))

      {:ok, _} = Operator.withdraw_access(ctx.job, ctx.member)

      assert {:error, %{"status" => 403}} = tool(ctx.conn, ctx.secret, "release", args(ctx))
      assert Tickets.get!(ctx.ticket.id).held_at
    end

    test "it is never more than the granter: one who is removed takes the job's reach with them",
         ctx do
      grant!(ctx.job, ctx.member, %{areas: Areas.build(%{tickets: :write})})
      assert {:ok, %{"tickets" => [_]}} = tool(ctx.conn, ctx.secret, "list_tickets", %{})

      Repo.delete_all(from(m in Projects.Member, where: m.user_id == ^ctx.member.id))

      assert {:ok, %{"tickets" => []}} = tool(ctx.conn, ctx.secret, "list_tickets", %{})
      assert {:error, %{"status" => 404}} = tool(ctx.conn, ctx.secret, "hold", args(ctx))
      refute Tickets.get!(ctx.ticket.id).held_at
    end

    test "a granter who is suspended takes it away the same way", ctx do
      grant!(ctx.job, ctx.member, %{areas: Areas.build(%{tickets: :write})})

      ctx.member
      |> Ecto.Changeset.change(suspended_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert {:ok, %{"tickets" => []}} = tool(ctx.conn, ctx.secret, "list_tickets", %{})
    end

    test "a grant that names a project reaches it, as the granter does", ctx do
      other = project_fixture()
      ticket_fixture(%{project: other})
      join!(other, ctx.member, :member)

      grant!(ctx.job, ctx.member, %{reach: :projects, projects: [other.id]})

      assert {:ok, %{"tickets" => [%{"number" => 1}]}} =
               tool(ctx.conn, ctx.secret, "list_tickets", %{"project" => other.name})

      # The grant replaces the default: the job's own project is not in it, and says nothing of it.
      assert {:error, %{"status" => 404}} =
               tool(ctx.conn, ctx.secret, "list_tickets", %{"project" => ctx.project.name})

      assert {:ok, %{"tickets" => [_only_theirs]}} =
               tool(ctx.conn, ctx.secret, "list_tickets", %{})
    end
  end

  describe "when the job ends" do
    test "the token opens nothing, and its grant does not outlive it", ctx do
      grant!(ctx.job, ctx.member, %{areas: Areas.build(%{tickets: :write})})
      {:ok, _cancelled} = Engine.cancel(Tickets.get!(ctx.ticket.id), ctx.admin.id)

      assert ctx.conn |> as(ctx.secret) |> get("/api/v1/tickets") |> json_response(401)
      assert Grants.in_force(Jobs.get!(ctx.job.id)) == nil
    end
  end

  describe "what it reads is recorded" do
    test "opening a document records one read per version, and a second open does not", ctx do
      artifact = artifact_fixture(%{ticket: ctx.ticket, name: "refinement.md"})
      version_fixture(%{artifact: artifact, content: "# Notes\n"})
      reads = fn -> Jobs.Reads.count(ctx.job.id) end

      call = fn ->
        tool(ctx.conn, ctx.secret, "read_document", Map.put(args(ctx), "name", "refinement.md"))
      end

      assert {:ok, %{"content" => "# Notes\n"}} = call.()
      assert reads.() == 1
      assert {:ok, _} = call.()
      assert reads.() == 1

      version_fixture(%{artifact: artifact, version: 2, content: "# More notes\n"})
      assert {:ok, %{"content" => "# More notes\n"}} = call.()
      assert reads.() == 2
    end
  end
end
