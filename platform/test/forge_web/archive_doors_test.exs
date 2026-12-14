defmodule ForgeWeb.ArchiveDoorsTest do
  @moduledoc """
  What forge's doors say of a ticket's files once the archive has taken them, and the call that
  brings them back (`docs/design/storage.md` § Retention and archiving, `docs/design/api-and-ui.md`):
  a packed file is a 409 and a removed one a 410 — in the API's shape, through MCP's `read_document`,
  and each in words that name the unpack — and `POST /api/v1/tickets/:project/:number/unpack`, with
  its MCP twin `unpack_ticket`, is guarded as restoring a ticket is: Tickets *write*, a job's own
  token refused until a person lends it more, and a person's act recorded as the person via the
  token. The session's and a page's doors are `ArtifactControllerTest`'s and
  `PageFileControllerTest`'s.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures, only: [api_token_fixture: 2]
  import Forge.ArchivedFixtures, only: [take!: 3]
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Archiving, Engine, Events, FakeWorker, Jobs, Operator, Repo, Storage, Tickets}
  alias Forge.Archiving.Run
  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas

  @text String.duplicate("a transcript line\n", 200)

  setup %{conn: conn} do
    {:ok, project} =
      register_owned!(%{
        name: "arc-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    funded!(project)

    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, tmp_dir("data")))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    admin = member_fixture(project, :admin)
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, admin.id})
    [job] = Jobs.for_ticket(ticket.id)
    FakeWorker.assign(job, FakeWorker.connect())
    job = Jobs.get!(job.id)

    {:ok, write, _row} = Tokens.issue(project, name: "agent", git: :developer, api: :write)
    {:ok, read, _row} = Tokens.issue(project, name: "looker", git: :reader, api: :read)
    {:ok, job_secret, _row} = Tokens.issue_for_job(job, ticket, project)

    %{
      conn: put_req_header(conn, "content-type", "application/json"),
      project: project,
      ticket: ticket,
      job: job,
      admin: admin,
      write: write,
      read: read,
      job_secret: job_secret
    }
  end

  defp as(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)

  defp base(ctx), do: "/api/v1/tickets/#{ctx.project.name}/#{ctx.ticket.number}"
  defp args(ctx), do: %{"project" => ctx.project.name, "number" => ctx.ticket.number}

  defp tool(conn, secret, name, args) do
    answered =
      conn
      |> as(secret)
      |> post(
        "/mcp",
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => args}
        })
      )
      |> json_response(200)

    assert %{"result" => %{"isError" => error?, "structuredContent" => data}} = answered
    if error?, do: {:error, data}, else: {:ok, data}
  end

  # A blob on the ticket: the bytes in the store under its first job's key, and the version that
  # names them. The key.
  defp blob(ctx, name, bytes) do
    [job | _] = Jobs.for_ticket(ctx.ticket.id)
    key = Storage.Key.job(job.id, name)
    {:ok, info} = Storage.put(key, bytes)
    artifact = artifact_fixture(%{ticket: ctx.ticket, name: name, kind: :blob})

    version_fixture(%{
      artifact: artifact,
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    })

    key
  end

  defp get_raw(ctx, secret, name),
    do: ctx.conn |> as(secret) |> get(base(ctx) <> "/artifacts/#{name}/1/raw")

  # The ticket cancelled thirty-one days ago, its jobs over, and a real run of the archive: what a
  # packed file is in production, rather than a row beside a missing file.
  defp archived!(ctx) do
    long_ago = DateTime.utc_now(:second) |> DateTime.add(-31 * 86_400)
    {:ok, cancelled} = Engine.cancel(ctx.ticket, ctx.admin.id)
    cancelled |> Ecto.Changeset.change(closed_at: long_ago) |> Repo.update!()

    for job <- Jobs.for_ticket(ctx.ticket.id) do
      job |> Ecto.Changeset.change(finished_at: long_ago) |> Repo.update!()
    end

    assert %{"archived" => 1} = Run.run(DateTime.utc_now())
    assert Archiving.packed?({:ticket, ctx.ticket.id})
  end

  describe "a file the archive took, through the API" do
    test "packed is a 409 that names the unpack, in the API's shape", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      take!(ctx.ticket, key, :packed)

      assert %{"error" => %{"reason" => "packed", "detail" => detail}} =
               json_response(get_raw(ctx, ctx.write, "transcript.jsonl"), 409)

      assert detail =~ "archived on 2026-12-01"
      assert detail =~ "POST /api/v1/tickets/:project/:number/unpack"
      assert detail =~ "unpack_ticket"
      refute detail =~ key
    end

    test "removed is a 410 that does not offer an unpack: there is nothing to unpack", ctx do
      key = blob(ctx, "build.zip", <<80, 75, 3, 4>>)
      take!(ctx.ticket, key, :removed)

      assert %{"error" => %{"reason" => "removed", "detail" => detail}} =
               json_response(get_raw(ctx, ctx.write, "build.zip"), 410)

      assert detail =~ "removed when its ticket was archived on 2026-12-01"
      refute detail =~ "unpack"
    end

    test "a file only missing from the store is still a 404, not a packed one", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      :ok = Storage.delete(key)

      assert %{"error" => %{"reason" => "not_found"}} =
               json_response(get_raw(ctx, ctx.write, "transcript.jsonl"), 404)
    end

    test "a command's log the archive took is the same 409", ctx do
      command = job_fixture(%{ticket: ctx.ticket, kind: :command, attempt: 9})
      key = Storage.Key.job(command.id, "log")
      {:ok, _info} = Storage.put(key, "one\ntwo\n")

      command
      |> Jobs.Job.progress_changeset(%{status: :finished, outcome: :converged})
      |> Repo.update!()

      {:ok, _event} =
        Events.append("job.finished", :system, %{
          ticket_id: ctx.ticket.id,
          job_id: command.id,
          payload: %{"log" => key}
        })

      take!(ctx.ticket, key, :packed)

      assert %{"error" => %{"reason" => "packed"}} =
               ctx.conn
               |> as(ctx.write)
               |> get(base(ctx) <> "/jobs/#{command.id}/log")
               |> json_response(409)
    end
  end

  describe "a file the archive took, through MCP" do
    test "read_document answers 409 and 410 with the same words, and never as not found", ctx do
      packed = blob(ctx, "transcript.jsonl", @text)
      removed = blob(ctx, "build.zip", <<80, 75, 3, 4>>)
      take!(ctx.ticket, packed, :packed)
      take!(ctx.ticket, removed, :removed)

      assert {:error, %{"status" => 409, "error" => %{"reason" => "packed", "detail" => words}}} =
               tool(
                 ctx.conn,
                 ctx.write,
                 "read_document",
                 Map.put(args(ctx), "name", "transcript.jsonl")
               )

      assert words =~ "unpack_ticket"

      assert {:error, %{"status" => 410, "error" => %{"reason" => "removed"}}} =
               tool(ctx.conn, ctx.write, "read_document", Map.put(args(ctx), "name", "build.zip"))
    end
  end

  describe "unpacking" do
    test "a ticket nothing was packed of says so, over the API and over MCP", ctx do
      assert %{"error" => %{"reason" => "not_archived"}} =
               ctx.conn |> as(ctx.write) |> post(base(ctx) <> "/unpack") |> json_response(409)

      assert {:error, %{"status" => 409, "error" => %{"reason" => "not_archived"}}} =
               tool(ctx.conn, ctx.write, "unpack_ticket", args(ctx))
    end

    test "a pack that cannot be trusted unpacks nothing and names no store key", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      archived!(ctx)

      Repo.update_all(from(e in Forge.Archiving.Entry, where: e.key == ^key),
        set: [content_hash: "sha256:" <> String.duplicate("2", 64)]
      )

      body = ctx.conn |> as(ctx.write) |> post(base(ctx) <> "/unpack") |> json_response(500)
      assert %{"error" => %{"reason" => "unreadable_pack"}} = body
      refute inspect(body) =~ key

      assert {:error, %{"status" => 500, "error" => %{"reason" => "unreadable_pack"}}} =
               tool(ctx.conn, ctx.write, "unpack_ticket", args(ctx))

      assert {:error, {:packed, _at}} = Storage.get(key)
    end

    test "a packed ticket gets its files back, readable for seven days", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      archived!(ctx)
      assert {:error, {:packed, _at}} = Storage.get(key)
      assert response(get_raw(ctx, ctx.write, "transcript.jsonl"), 409)

      assert %{"restored" => 1, "bytes" => bytes, "until" => until} =
               ctx.conn |> as(ctx.write) |> post(base(ctx) <> "/unpack") |> json_response(200)

      assert bytes == byte_size(@text)
      {:ok, until, 0} = DateTime.from_iso8601(until)
      assert_in_delta DateTime.diff(until, DateTime.utc_now()), 7 * 86_400, 60

      assert response(get_raw(ctx, ctx.write, "transcript.jsonl"), 200) == @text
    end

    test "MCP's unpack_ticket is the same call: the same answer, the files back", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      archived!(ctx)

      assert {:ok, %{"restored" => 1, "bytes" => bytes, "until" => _until}} =
               tool(ctx.conn, ctx.write, "unpack_ticket", args(ctx))

      assert bytes == byte_size(@text)
      assert {:ok, @text} = Storage.get(key)
    end

    test "a token with Tickets read only is refused and nothing is put back", ctx do
      key = blob(ctx, "transcript.jsonl", @text)
      archived!(ctx)

      assert %{"error" => %{"reason" => "forbidden"}} =
               ctx.conn |> as(ctx.read) |> post(base(ctx) <> "/unpack") |> json_response(403)

      assert {:error, %{"status" => 403}} = tool(ctx.conn, ctx.read, "unpack_ticket", args(ctx))
      assert {:error, {:packed, _at}} = Storage.get(key)
    end

    test "a person's token unpacks, and the ticket says the person via the token", ctx do
      blob(ctx, "transcript.jsonl", @text)
      archived!(ctx)
      secret = api_token_fixture(ctx.admin, "ci")

      assert ctx.conn |> as(secret) |> post(base(ctx) <> "/unpack") |> json_response(200)

      assert %{actor: %{"kind" => "user", "id" => id, "via" => %{"name" => "ci"}}} =
               Enum.find(Events.for_ticket(ctx.ticket.id), &(&1.type == "ticket.unpacked"))

      assert id == ctx.admin.id
    end
  end

  describe "a job's own token" do
    # **Another ticket's** files: a ticket is archived only when no job of it is live, so the job
    # whose token is used here belongs to a ticket still open, and unpacks a neighbour's.
    setup ctx do
      {:ok, other} = Tickets.admit(ctx.project, %{title: "Another"}, {:user, ctx.admin.id})
      theirs = %{ctx | ticket: other}
      blob(theirs, "transcript.jsonl", @text)
      archived!(theirs)
      %{ticket: other}
    end

    test "is read only, so it cannot unpack and is not offered the tool", ctx do
      assert ctx.conn |> as(ctx.job_secret) |> post(base(ctx) <> "/unpack") |> json_response(403)

      assert {:error, %{"status" => 403}} =
               tool(ctx.conn, ctx.job_secret, "unpack_ticket", args(ctx))

      assert Archiving.packed?({:ticket, ctx.ticket.id})

      assert %{"result" => %{"tools" => tools}} =
               ctx.conn
               |> as(ctx.job_secret)
               |> post(
                 "/mcp",
                 Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
               )
               |> json_response(200)

      refute "unpack_ticket" in Enum.map(tools, & &1["name"])
    end

    test "unpacks once a person has lent it Tickets write, recorded as them via the job", ctx do
      params = %{
        reach: :project,
        projects: [],
        areas: Areas.build(%{tickets: :write}),
        git: :none,
        git_ticket_id: nil
      }

      {:ok, _grant} = Operator.grant_access(ctx.job, ctx.admin, params)

      assert {:ok, %{"restored" => 1}} =
               tool(ctx.conn, ctx.job_secret, "unpack_ticket", args(ctx))

      job_id = ctx.job.id

      assert %{actor: %{"id" => id, "via" => %{"job_id" => ^job_id}}} =
               Enum.find(Events.for_ticket(ctx.ticket.id), &(&1.type == "ticket.unpacked"))

      assert id == ctx.admin.id

      # A grant is the granter's authority and no more: it ends with them.
      Repo.delete_all(from(m in Forge.Projects.Member, where: m.user_id == ^ctx.admin.id))

      assert {:error, %{"status" => 404}} =
               tool(ctx.conn, ctx.job_secret, "unpack_ticket", args(ctx))
    end
  end
end
