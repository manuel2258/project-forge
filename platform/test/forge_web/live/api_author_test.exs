defmodule ForgeWeb.ApiAuthorTest do
  @moduledoc """
  Everywhere an author is drawn, `API` reads as itself: with the token's name, after the token is
  revoked, and without any page looking up a user that does not exist. `docs/design/api-and-ui.md`
  § JSON API.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.AccountsFixtures, only: [api_token_fixture: 2]

  import Phoenix.LiveViewTest
  import Forge.GitFixtures
  import Forge.MergeFixtures

  alias Forge.{Artifacts, Jobs, Operator, Projects, Repo}
  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "au-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    {:ok, _secret, token} =
      Tokens.issue(project, name: "release-bot", git: :reader, api: :write, issued_by_id: user.id)

    %{project: project, token: token}
  end

  defp written_through_the_api(project, token) do
    {:ok, ticket} = Operator.admit(project, token, %{title: "By API", on_hold: false})

    {:ok, _} =
      Operator.edit(ticket, token, "plan.md", """
      # Plan

      ```question
      key: naming
      text: What is the table called?
      options: [{label: scores, detail: About scores}]
      blocking: false
      assumption: scores
      ```
      """)

    {:ok, _} = Operator.answer(ticket, token, "naming", %{choice: "scores"})

    changeset!(
      ticket,
      commit_file_on_branch(project, ticket.branch, "score.ex", "def persist, do: :ok")
    )

    ticket
  end

  test "the ticket's Docs and Changes draw an API author, revoked or not, and the queue still loads",
       ctx do
    %{conn: conn, project: project, token: token} = ctx
    ticket = written_through_the_api(project, token)

    for _revoked <- [false, true] do
      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=docs")
      assert has_element?(view, "#docs", "API · release-bot")

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=changes&sub=files")

      assert has_element?(view, "#changes-answers", "API · release-bot")

      assert {:ok, _view, _queue} = live(conn, ~p"/")

      {:ok, _} = Tokens.revoke(token.id)
    end
  end

  test "an answer and a version written through the API say API in the API's own payload", ctx do
    %{conn: conn, project: project, token: token} = ctx
    ticket = written_through_the_api(project, token)

    assert %{author: %{"kind" => "api", "name" => "release-bot"}} =
             Artifacts.latest(ticket.id, "plan.md")

    secret = api_token_fixture(ctx.user, "test")

    body =
      conn
      |> put_req_header("authorization", "Bearer " <> secret)
      |> get("/api/v1/tickets/#{project.name}/#{ticket.number}/review")
      |> json_response(200)

    assert [%{"author" => %{"kind" => "api", "id" => id, "name" => "release-bot"}}] =
             body["answers"]

    assert id == token.id
  end

  # A person's token acts as the person, and every page that draws who did it says so: their address,
  # then *via token <name>* (`docs/design/tokens.md` § Who did it). A project's token stays *API · name*.
  describe "a person's token" do
    setup %{user: user} do
      {:ok, _secret, token} =
        Tokens.issue(user,
          name: "ci-reader",
          reach: :every_project,
          areas: Areas.all(:write),
          git: :none,
          issued_by_id: user.id
        )

      %{personal: token}
    end

    test "is drawn via the token in Docs, Changes and Activity, and not as the API", ctx do
      %{conn: conn, project: project, personal: personal, user: user} = ctx
      ticket = written_through_the_api(project, personal)

      {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=docs")
      assert has_element?(view, "#docs", "via token ci-reader")
      refute has_element?(view, "#docs", "API · ci-reader")

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=changes&sub=files")

      assert has_element?(view, "#changes-answers", "via token ci-reader")
      refute has_element?(view, "#changes-answers", "API · ci-reader")

      # Activity's *On the ticket* lists the events it says in words; an admission is not one of
      # them, a hold is.
      {:ok, _held} = Operator.hold(ticket, personal)

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=activity")

      assert render(view) =~ "#{user.email} · via token ci-reader"
    end

    test "is drawn via the token on the job page's extensions", ctx do
      %{conn: conn, project: project, personal: personal, user: user} = ctx
      {:ok, ticket} = Operator.admit(project, personal, %{title: "By token", on_hold: false})
      [job | _] = Jobs.for_ticket(ticket.id)

      extension =
        %Forge.Jobs.Extension{}
        |> Forge.Jobs.Extension.changeset(%{
          job_id: job.id,
          ticket_id: ticket.id,
          user_id: user.id,
          via_token_id: personal.id,
          tokens: 1_000_000,
          timeout_ms: 600_000
        })
        |> Repo.insert!()

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}")

      assert has_element?(
               view,
               "#extension-#{extension.id}",
               "#{user.email} · via token ci-reader"
             )
    end
  end
end
