defmodule ForgeWeb.Api.TokenAreasTest do
  @moduledoc """
  What a token needs at every `/api/v1` route and what it reaches (`docs/design/tokens.md`): each
  entry of `ForgeWeb.TokenRoutes` driven against a token missing exactly its need, a token holding
  exactly it, and a token of each reach. The table is written by hand in `test/support`, so a route
  whose plug asks for the wrong area is a failing request here and not a line in two places that
  agree.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.GitFixtures

  alias Forge.{Accounts, Projects, Tickets}
  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas

  @labels %{
    tickets: "tickets",
    decisions: "decisions",
    documents: "documents",
    pages: "pages",
    builds: "build copies",
    milestones: "milestones",
    schedules: "schedules"
  }

  setup %{conn: conn} do
    owner = user_fixture()
    {:ok, a} = Projects.register(%{name: "aa-#{n()}", repo_path: seeded_repo()}, owner)
    {:ok, b} = Projects.register(%{name: "bb-#{n()}", repo_path: seeded_repo()}, owner)
    {:ok, a1} = Tickets.admit(a, %{title: "First of A"}, {:user, owner.id})
    {:ok, a2} = Tickets.admit(a, %{title: "Second of A"}, {:user, owner.id})
    {:ok, b1} = Tickets.admit(b, %{title: "First of B"}, {:user, owner.id})

    %{conn: conn, owner: owner, a: a, b: b, a1: a1, a2: a2, b1: b1}
  end

  defp n, do: System.unique_integer([:positive])

  defp as(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)

  defp person!(user, opts) do
    {:ok, secret, row} = Tokens.issue(user, Keyword.merge([name: "t#{n()}", git: :reader], opts))
    {secret, row}
  end

  defp project_token!(project, opts) do
    {:ok, secret, row} =
      Tokens.issue(project, Keyword.merge([name: "p#{n()}", git: :reader], opts))

    {secret, row}
  end

  defp everything, do: Areas.all(:write)

  defp fill(path, project, ticket) do
    path
    |> String.replace(":project", project.name)
    |> String.replace(":number", to_string(ticket.number))
    |> String.replace(":name", "doc.md")
    |> String.replace(":version_id", Ecto.UUID.generate())
    |> String.replace(":version", "1")
    |> String.replace(":id", Ecto.UUID.generate())
    |> String.replace(":job_id", Ecto.UUID.generate())
    |> String.replace(":file", "shot.png")
    |> String.replace(":key", "k")
  end

  # What the request answered, or `:crashed` when the action itself raised (an action that matches
  # on a body this request does not send): either way the guard in front of it had let it through,
  # which is what the tests that use this ask.
  defp answer(conn, verb, url) do
    Phoenix.ConnTest.dispatch(conn, ForgeWeb.Endpoint, verb, url, %{})
  rescue
    _raised -> :crashed
  end

  defp refused_for_need?(%Plug.Conn{status: 403, resp_body: body}), do: body =~ ~s("need")
  defp refused_for_need?(_answer), do: false

  defp words({area, level}), do: "#{Map.fetch!(@labels, area)}: #{level}"
  defp words(:register_projects), do: "register projects"

  # Everything but `need`: the area one level lower (write to read, Decisions to none), or none.
  defp all_but({area, :write}) do
    lower = if area == :decisions, do: :none, else: :read
    {Map.put(Map.from_struct(everything()), area, lower), true}
  end

  defp all_but({area, :read}), do: {Map.put(Map.from_struct(everything()), area, :none), true}
  defp all_but(:register_projects), do: {Map.from_struct(everything()), false}

  defp only(:register_projects), do: {Map.from_struct(Areas.none()), true}
  defp only({area, level}), do: {Map.put(Map.from_struct(Areas.none()), area, level), false}

  describe "a token without the area" do
    test "is refused every route with 403 naming it, for a real ticket and for a missing one",
         ctx do
      %{conn: conn, owner: owner, a: a, a1: a1} = ctx

      for {{verb, path}, %{need: need}} <- ForgeWeb.TokenRoutes.all(), need != :baseline do
        {areas, register?} = all_but(need)
        {secret, _} = person!(owner, areas: areas, register_projects: register?)

        for target <- [a1, %{number: 424_242}] do
          response = conn |> as(secret) |> answer(verb, fill(path, a, target))

          assert %Plug.Conn{status: 403} = response, "#{verb} #{path}"

          assert %{"error" => %{"reason" => "forbidden", "need" => need_words}} =
                   Phoenix.json_library().decode!(response.resp_body)

          assert need_words == words(need), "#{verb} #{path}"
        end
      end
    end

    test "holding exactly the need, a route is not refused for it", ctx do
      %{conn: conn, owner: owner, a: a, a1: a1} = ctx

      for {{verb, path}, %{need: need}} <- ForgeWeb.TokenRoutes.all(), need != :baseline do
        {areas, register?} = only(need)
        {secret, _} = person!(owner, areas: areas, register_projects: register?)
        response = conn |> as(secret) |> answer(verb, fill(path, a, a1))

        refute refused_for_need?(response), "#{verb} #{path}"
      end
    end

    test "write includes read", ctx do
      %{conn: conn, owner: owner, a: a, a1: a1} = ctx
      {secret, _} = person!(owner, areas: %{tickets: :write})

      assert conn
             |> as(secret)
             |> get("/api/v1/tickets/#{a.name}/#{a1.number}")
             |> json_response(200)
    end
  end

  describe "the baseline" do
    test "a project's token that only has git reads who it is, its project and its tickets",
         ctx do
      %{conn: conn, a: a, a1: a1} = ctx
      {secret, _} = project_token!(a, git: :reader)

      assert %{"token" => %{"git" => "reader", "areas" => areas}} =
               conn |> as(secret) |> get("/api/v1/me") |> json_response(200)

      assert Enum.all?(areas, fn {_area, level} -> level == "none" end)
      assert map_size(areas) == 7

      assert %{"projects" => [%{"name" => name}]} =
               conn |> as(secret) |> get("/api/v1/projects") |> json_response(200)

      assert name == a.name
      assert conn |> as(secret) |> get("/api/v1/projects/#{a.name}") |> json_response(200)

      assert %{"tickets" => tickets} =
               conn |> as(secret) |> get("/api/v1/tickets") |> json_response(200)

      assert length(tickets) == 2

      # Number, title, type, step and status, and nothing a ticket read would add.
      assert Enum.all?(tickets, fn ticket ->
               ticket |> Map.keys() |> Enum.sort() ==
                 ~w(number project ref state status ticket_type title)
             end)

      assert %{"error" => %{"need" => "tickets: read"}} =
               conn
               |> as(secret)
               |> get("/api/v1/tickets/#{a.name}/#{a1.number}")
               |> json_response(403)
    end

    test "a person's token that only has git lists the projects they are in", ctx do
      %{conn: conn, owner: owner, a: a, b: b} = ctx
      {secret, _} = person!(owner, areas: %{}, git: :reader)

      assert %{"projects" => projects} =
               conn |> as(secret) |> get("/api/v1/projects") |> json_response(200)

      assert projects |> Enum.map(& &1["name"]) |> Enum.sort() == Enum.sort([a.name, b.name])
    end
  end

  describe "a person's routes" do
    test "are refused to a project's token whatever it holds", ctx do
      %{conn: conn, a: a, a1: a1} = ctx
      {secret, _} = project_token!(a, api: :write)

      for {{verb, path}, %{person: true}} <- ForgeWeb.TokenRoutes.all() do
        response = conn |> as(secret) |> answer(verb, fill(path, a, a1))

        assert %Plug.Conn{status: 403} = response, "#{verb} #{path}"
        assert response.resp_body =~ "person's", "#{verb} #{path}"
      end
    end

    test "Register projects is for a token that reaches every project", ctx do
      %{owner: owner, a: a} = ctx

      assert {:error, _} =
               Tokens.issue(owner,
                 name: "x",
                 reach: :projects,
                 projects: [a.id],
                 areas: %{tickets: :read},
                 register_projects: true
               )

      assert {:error, _} =
               Tokens.issue(a, name: "x", api: :read, register_projects: true)
    end
  end

  # Outside the reach is the answer of a thing that does not exist: the same status and body as
  # the same route on a project that is not there, for every kind of reach.
  describe "outside the reach" do
    defp same_as_missing(conn, secret, project, ticket, label) do
      # A project's token is refused a person's route outright (above), whatever it names.
      for {{verb, path}, %{need: need} = route} <- ForgeWeb.TokenRoutes.all(),
          need not in [:baseline, :register_projects],
          not (label == "project token" and route[:person]),
          String.contains?(path, ":project") do
        out = conn |> as(secret) |> answer(verb, fill(path, project, ticket))

        gone =
          conn
          |> as(secret)
          |> answer(verb, fill(path, %{name: "nowhere-#{n()}"}, %{number: 424_242}))

        assert %Plug.Conn{status: 404} = out, "#{label}: #{verb} #{path}"
        assert gone.status == 404, "#{label}: #{verb} #{path}"
        assert quiet(out) == quiet(gone), "#{label}: #{verb} #{path}"
      end
    end

    defp quiet(%Plug.Conn{resp_body: body}) do
      body
      |> Phoenix.json_library().decode!()
      |> update_in(["error"], &Map.put(&1, "detail", nil))
    end

    test "another project's token finds nothing of this one", ctx do
      %{conn: conn, a: a, b: b, b1: b1} = ctx
      {secret, _} = project_token!(a, api: :write)

      same_as_missing(conn, secret, b, b1, "project token")
    end

    test "a person's token for chosen projects finds nothing of the others", ctx do
      %{conn: conn, owner: owner, a: a, b: b, b1: b1} = ctx

      {secret, _} =
        person!(owner, reach: :projects, projects: [a.id], areas: Map.from_struct(everything()))

      same_as_missing(conn, secret, b, b1, "chosen projects")
    end

    test "a person's token for every project loses a project they leave, at once", ctx do
      %{conn: conn, owner: owner, a: a, b: b, b1: b1} = ctx
      other = user_fixture()
      {:ok, _} = Projects.put_member(a, other, :member, owner)
      {:ok, _} = Projects.put_member(b, other, :member, owner)
      {secret, _} = person!(other, areas: Map.from_struct(everything()))

      assert conn
             |> as(secret)
             |> get("/api/v1/tickets/#{b.name}/#{b1.number}")
             |> json_response(200)

      :ok = Projects.remove_member(b, other, owner)

      same_as_missing(conn, secret, b, b1, "left")

      assert %{"projects" => [%{"name" => name}]} =
               conn |> as(secret) |> get("/api/v1/projects") |> json_response(200)

      assert name == a.name
    end

    test "a person's token finds nothing of a project they were never in", ctx do
      %{conn: conn, a: a, a1: a1} = ctx
      stranger = user_fixture()
      {secret, _} = person!(stranger, areas: Map.from_struct(everything()))

      same_as_missing(conn, secret, a, a1, "stranger")
    end

    test "a ticket token reaches its tickets and not their project's other tickets", ctx do
      %{conn: conn, owner: owner, a: a, a1: a1, a2: a2} = ctx

      {secret, _} =
        person!(owner,
          reach: :tickets,
          tickets: [a1.id],
          areas: Map.from_struct(everything())
        )

      assert %{"ticket" => %{"number" => number}} =
               conn
               |> as(secret)
               |> get("/api/v1/tickets/#{a.name}/#{a1.number}")
               |> json_response(200)

      assert number == a1.number

      # The ticket's project's other ticket and everything about the project as a whole are
      # answered as if they were not there.
      same_as_missing(conn, secret, a, a2, "ticket token, other ticket")

      for {{verb, path}, %{whole_project: true}} <- ForgeWeb.TokenRoutes.all(),
          String.contains?(path, ":project") do
        out = conn |> as(secret) |> answer(verb, fill(path, a, a1))
        assert %Plug.Conn{status: 404} = out, "#{verb} #{path}"
      end
    end

    test "lists leave out what is out of reach", ctx do
      %{conn: conn, owner: owner, a: a, b: b, a1: a1} = ctx

      {chosen, _} =
        person!(owner,
          reach: :projects,
          projects: [a.id],
          areas: Map.from_struct(everything())
        )

      assert %{"projects" => [%{"name" => name}]} =
               conn |> as(chosen) |> get("/api/v1/projects") |> json_response(200)

      assert name == a.name

      assert %{"tickets" => tickets} =
               conn |> as(chosen) |> get("/api/v1/tickets") |> json_response(200)

      assert tickets |> Enum.map(& &1["project"]) |> Enum.uniq() == [a.name]
      refute b.name in Enum.map(tickets, & &1["project"])

      {one, _} =
        person!(owner, reach: :tickets, tickets: [a1.id], areas: Map.from_struct(everything()))

      assert %{"tickets" => [%{"number" => number}]} =
               conn |> as(one) |> get("/api/v1/tickets") |> json_response(200)

      assert number == a1.number

      # Even the baseline list, for a token without Tickets read.
      {bare, _} = person!(owner, reach: :tickets, tickets: [a1.id], areas: %{})

      assert %{"tickets" => [%{"number" => ^number}]} =
               conn |> as(bare) |> get("/api/v1/tickets") |> json_response(200)
    end
  end

  describe "who the token is" do
    test "/me gives a person's token in the terms it was issued in", ctx do
      %{conn: conn, owner: owner, a: a, b: b} = ctx
      other = user_fixture()
      {:ok, _} = Projects.put_member(a, other, :member, owner)
      {:ok, _} = Projects.put_member(b, other, :member, owner)

      {secret, row} =
        person!(other,
          reach: :projects,
          projects: [a.id, b.id],
          areas: %{tickets: :write, documents: :read},
          git: :developer
        )

      :ok = Projects.remove_member(b, other, owner)

      assert %{
               "id" => id,
               "email" => email,
               "node_admin" => false,
               "token" => %{
                 "id" => token_id,
                 "owner" => %{"kind" => "person", "id" => owner_id},
                 "reach" => %{"kind" => "projects", "projects" => [name]},
                 "areas" => %{"tickets" => "write", "documents" => "read", "pages" => "none"},
                 "register_projects" => false,
                 "git" => "developer",
                 "expires_at" => _
               }
             } = conn |> as(secret) |> get("/api/v1/me") |> json_response(200)

      assert id == other.id and owner_id == other.id and email == other.email
      assert token_id == row.id
      # The project they left is not named: it counts for nothing.
      assert name == a.name
    end

    test "/me gives a ticket token's tickets and a converted token's whole reach", ctx do
      %{conn: conn, owner: owner, a: a, a1: a1} = ctx

      {secret, _} = person!(owner, reach: :tickets, tickets: [a1.id], areas: %{tickets: :read})

      assert %{"token" => %{"reach" => %{"kind" => "tickets", "tickets" => tickets}}} =
               conn |> as(secret) |> get("/api/v1/me") |> json_response(200)

      assert tickets == ["#{a.name}##{a1.number}"]

      host = api_token_fixture(owner, "from the host")

      assert %{
               "token" => %{
                 "reach" => %{"kind" => "every_project"},
                 "register_projects" => true,
                 "git" => "none",
                 "expires_at" => nil,
                 "areas" => areas
               }
             } = conn |> as(host) |> get("/api/v1/me") |> json_response(200)

      assert areas |> Map.values() |> Enum.uniq() == ["write"]
    end

    test "a suspended person's tokens are refused at once, with the same 401", ctx do
      %{conn: conn, owner: owner} = ctx
      {secret, _} = person!(owner, areas: %{tickets: :read})
      assert conn |> as(secret) |> get("/api/v1/me") |> json_response(200)

      {:ok, _} = Accounts.suspend_user(owner, node_admin_fixture())

      unknown = conn |> as("nonsense") |> get("/api/v1/me") |> json_response(401)
      assert conn |> as(secret) |> get("/api/v1/me") |> json_response(401) == unknown
    end
  end

  describe "the queue" do
    defp assumption!(project, user, title) do
      {:ok, ticket} = Tickets.admit(project, %{title: title}, {:user, user.id})

      {:ok, _version} =
        Forge.Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{
          content: """
          ---
          outcome: done
          ---
          # Plan

          ```question
          key: naming
          text: What is the table called?
          options: [{label: scores, detail: About scores}]
          blocking: false
          assumption: scores
          ```
          """
        })

      ticket
    end

    test "holds only the items of what the token reaches, and no conversation", ctx do
      %{conn: conn, owner: owner, a: a, b: b} = ctx
      in_a = assumption!(a, owner, "Asks in A")
      _in_b = assumption!(b, owner, "Asks in B")

      {:ok, chat} = Forge.Conversations.open(a, "which?")
      Forge.ForgeFixtures.chat_started!(chat)

      :ok =
        Forge.Jobs.record_harness_event(chat.id, %{
          type: "job.harness.text",
          payload: %{
            text:
              "```question\nkey: backend\ntext: Which backend?\noptions:\n" <>
                "  - {label: Postgres, detail: Where the data is., recommended: true}\n```\n"
          }
        })

      {:ok, _chat} =
        Forge.Conversations.record_turn(chat, %{
          "turn" => 1,
          "harness" => %{
            "turns" => 1,
            "usage" => 2_000,
            "cost_usd" => 0.01,
            "subtype" => "success"
          }
        })

      # What the person's own queue holds: both assumptions and the conversation.
      assert length(Forge.Queue.items(owner)) == 3

      {every, _} = person!(owner, areas: %{tickets: :read})

      assert %{"items" => items} = conn |> as(every) |> get("/api/v1/queue") |> json_response(200)
      assert length(items) == 2
      refute Enum.any?(items, &(&1["kind"] == "chat"))

      {chosen, _} = person!(owner, reach: :projects, projects: [a.id], areas: %{tickets: :read})

      assert %{"items" => [%{"ticket" => ticket, "project" => project}]} =
               conn |> as(chosen) |> get("/api/v1/queue") |> json_response(200)

      assert {project, ticket} == {a.name, "#{a.name}##{in_a.number}"}
    end
  end

  describe "handing back to another step" do
    # The hand-back continues from `to` as a transition does; Tickets *write* alone may hand back to
    # where the ticket rests, and not to anywhere else.
    test "needs Decisions write beside Tickets write, over the API", ctx do
      %{conn: conn, owner: owner, a: a, a1: a1} = ctx
      {secret, _} = person!(owner, areas: %{tickets: :write})
      url = "/api/v1/tickets/#{a.name}/#{a1.number}"

      assert conn |> as(secret) |> post(url <> "/take-over", %{}) |> json_response(200)

      assert %{"error" => %{"need" => "decisions: write"}} =
               conn
               |> as(secret)
               |> post(url <> "/hand-back", %{"to" => "planning"})
               |> json_response(403)

      assert conn |> as(secret) |> post(url <> "/hand-back", %{}) |> json_response(200)
    end
  end

  describe "moving a ticket before another" do
    test "a ticket token's `before` outside its tickets answers as one that does not exist",
         ctx do
      %{conn: conn, owner: owner, a: a, a1: a1, a2: a2} = ctx

      {secret, _} =
        person!(owner, reach: :tickets, tickets: [a1.id], areas: %{tickets: :write})

      url = "/api/v1/tickets/#{a.name}/#{a1.number}/move"
      hidden = conn |> as(secret) |> post(url, %{"before" => a2.number})
      absent = conn |> as(secret) |> post(url, %{"before" => 424_242})

      assert hidden.status == absent.status
      assert hidden.status in 400..499
      assert hidden.resp_body == absent.resp_body

      # A whole-project token may order against it.
      {whole, _} = person!(owner, areas: %{tickets: :write})
      assert conn |> as(whole) |> post(url, %{"before" => a2.number}) |> json_response(200)
    end
  end

  describe "an action no plug has a need for" do
    test "is refused", %{conn: conn, owner: owner} do
      {secret, _} = person!(owner, areas: Map.from_struct(everything()))

      scope = Forge.Accounts.Scope.for_token(Tokens.authenticate(secret, :api) |> elem(1))

      conn =
        conn
        |> Plug.Conn.assign(:current_scope, scope)
        |> Plug.Conn.put_private(:phoenix_action, :unlisted)

      conn =
        ForgeWeb.Plugs.ApiAccess.call(
          conn,
          ForgeWeb.Plugs.ApiAccess.init(needs: %{listed: :baseline})
        )

      assert conn.halted
      assert conn.status == 403
    end
  end
end
