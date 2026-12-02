defmodule ForgeWeb.UserTokensLiveTest do
  @moduledoc """
  The viewer's own tokens on You (`docs/design/ui.md` § You › Tokens, `docs/design/tokens.md`):
  issued, listed and revoked by their owner alone — **not by a node admin**, not by anyone who
  knows an id — in the same form, rows and band project settings draws.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.AccountsFixtures
  import Ecto.Query, only: [from: 2]
  import Forge.GitFixtures

  alias Forge.Git.{Token, Tokens}
  alias Forge.{Operator, Projects, Repo, Tickets}
  alias ForgeWeb.TokenParams

  setup :register_and_log_in_user

  setup %{user: user} do
    %{project: project!(user, "alpha"), other: project!(user, "beta")}
  end

  defp project!(user, name) do
    {:ok, project} =
      Projects.register(
        %{name: "#{name}-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    project
  end

  @defaults %{"name" => "ci", "git" => "reader"}

  defp page(ctx, query \\ "?issue=token"), do: live(ctx.conn, "/users/settings" <> query)

  defp issue(view, params),
    do: view |> form("#token-form", %{"token" => Map.merge(@defaults, params)}) |> render_submit()

  defp nonce(view) do
    [_, nonce] = Regex.run(~r/name="token\[nonce\]" value="([^"]+)"/, render(view))
    nonce
  end

  defp mine(user), do: Tokens.list(user)

  describe "the section" do
    test "with no token says what one is for, and offers to issue one", ctx do
      {:ok, view, _html} = page(ctx, "")

      assert has_element?(view, "#tokens-section", "act as you")
      assert has_element?(view, ~s(#tokens-section a[href="/users/settings?issue=token"]))
      refute has_element?(view, "#tokens")
      refute has_element?(view, "#token-form")
    end

    test "lists only your own, in the form's words, and never anyone else's", ctx do
      %{user: user, project: project} = ctx
      stranger = user_fixture()
      stranger_project = project!(stranger, "theirs")

      {:ok, _s, _mine} =
        Tokens.issue(user,
          name: "my-reader",
          reach: :every_project,
          areas: %{documents: :read, tickets: :write},
          git: :reader,
          days: 30,
          issued_by_id: user.id
        )

      {:ok, _s, _theirs} =
        Tokens.issue(stranger, name: "their-secret-name", areas: %{tickets: :read}, days: 30)

      {:ok, _s, _project_token} =
        Tokens.issue(project, name: "project-owned", areas: %{tickets: :read}, git: :none)

      {:ok, _s, _other_project_token} =
        Tokens.issue(stranger_project, name: "their-project-token", api: :read)

      {:ok, view, html} = page(ctx, "")

      assert has_element?(view, "#tokens .settings-name", "my-reader")
      assert html =~ "Write: tickets · Read: documents · Git: read every branch"
      assert html =~ "every project"
      assert html =~ "issued by you"
      assert html =~ "never used"
      refute html =~ "their-secret-name"
      refute html =~ "project-owned"
      refute html =~ "their-project-token"
    end

    test "a node admin sees none of another's", ctx do
      %{user: user} = ctx
      {:ok, _s, _token} = Tokens.issue(user, name: "private", git: :reader, days: 5)

      admin = node_admin_fixture()
      {:ok, view, html} = live(log_in_user(build_conn(), admin), "/users/settings")

      refute html =~ "private"
      assert has_element?(view, "#tokens-section .settings-count", "0 live")
    end

    test "requires a logged-in person" do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} =
               live(build_conn(), "/users/settings?issue=token")
    end
  end

  describe "the form" do
    test "a fresh one grants nothing, and offers a reach and Register projects", ctx do
      {:ok, view, _html} = page(ctx)

      assert has_element?(
               view,
               ~s(#token-form input[name="token[reach]"][value=every_project][checked])
             )

      assert has_element?(view, ~s(#token-form input[name="token[git]"][value=none][checked]))
      assert has_element?(view, ~s(#token-form input[name="token[register]"][type=checkbox]))
      refute has_element?(view, ~s(#token-form input[name="token[register]"][checked]))

      for area <- ~w(tickets decisions documents pages builds milestones schedules) do
        assert has_element?(
                 view,
                 ~s(#token-form input[name="token[areas][#{area}]"][value=none][checked])
               )
      end

      assert has_element?(view, ~s(#token-form input[name="token[expiry]"][value=days][checked]))
      assert has_element?(view, ~s(#token-form input#token-days[type=number][value="7"]))
      assert has_element?(view, ~s(label[for=token-git-admin]), "push any open ticket's branch")
    end

    test "chosen projects offer your projects, and Register projects goes", ctx do
      %{project: project, other: other} = ctx
      {:ok, view, _html} = page(ctx)

      view |> form("#token-form", %{"token" => %{"reach" => "projects"}}) |> render_change()

      assert has_element?(
               view,
               ~s(#token-form input[name="token[projects][]"][value="#{project.id}"])
             )

      assert has_element?(
               view,
               ~s(#token-form input[name="token[projects][]"][value="#{other.id}"])
             )

      refute has_element?(view, ~s(#token-form input[name="token[register]"]))
    end

    test "the default branch's row says it applies only where you are an administrator", ctx do
      {:ok, view, _html} = page(ctx)

      refute has_element?(view, ~s(label[for=token-git-admin]), "you are an administrator")
      view |> form("#token-form", %{"token" => %{"git" => "admin"}}) |> render_change()
      assert has_element?(view, ~s(label[for=token-git-admin]), "you are an administrator")
    end

    test "a half-filled form comes back after a reconnect", ctx do
      {:ok, view, _html} = page(ctx)

      view
      |> element("#token-form")
      |> render_change(%{
        "token" => %{
          "name" => "half",
          "reach" => "projects",
          "areas" => %{"documents" => "read"},
          "git" => "developer"
        }
      })

      assert has_element?(view, ~s(#token-form input[name="token[name]"][value=half]))

      assert has_element?(
               view,
               ~s(#token-form input[name="token[reach]"][value=projects][checked])
             )

      assert has_element?(
               view,
               ~s(#token-form input[name="token[areas][documents]"][value=read][checked])
             )

      assert has_element?(
               view,
               ~s(#token-form input[name="token[git]"][value=developer][checked])
             )
    end
  end

  describe "issuing" do
    test "a token for every project is yours, shows its secret once, and works", ctx do
      %{user: user} = ctx
      {:ok, view, _html} = page(ctx)

      html =
        issue(view, %{
          "name" => "ci-reader",
          "git" => "none",
          "areas" => %{"tickets" => "read", "documents" => "read"}
        })

      assert [token] = mine(user)
      assert token.owner_id == user.id
      assert token.reach == :every_project
      assert token.areas.tickets == :read
      assert token.areas.documents == :read
      assert token.areas.pages == :none
      assert token.issued_by_id == user.id
      assert is_nil(token.project_id)
      refute token.register_projects

      assert has_element?(view, "#issued h2", "ci-reader")
      assert has_element?(view, "#issued", "Read: tickets, documents, until")
      assert html =~ ~s(id="issued-curl")
      assert html =~ ~s(id="issued-mcp")
      refute html =~ ~s(id="issued-url")
      # The form's place is the band's: no form, and the way back to the list is the dismiss.
      refute has_element?(view, "#token-form")

      text = html |> LazyHTML.from_document() |> LazyHTML.text()
      assert [_, secret] = Regex.run(~r|Bearer ([A-Za-z0-9_-]{40,})|, text)
      assert {:ok, %{id: id}} = Tokens.authenticate(secret, :api)
      assert id == token.id

      refute view |> element("#issued button", "I have copied it") |> render_click() =~ secret
      refute render(view) =~ secret
      assert has_element?(view, "#token-#{token.id}")
    end

    test "git on a person's token gives a pattern to put the project's name in", ctx do
      {:ok, view, _html} = page(ctx)

      html = issue(view, %{"name" => "cloner", "git" => "reader"})

      assert html =~ ~s(id="issued-url")
      refute html =~ ~s(id="issued-curl")
      assert has_element?(view, "#issued-url-note", "name of the project in place of")
      text = html |> LazyHTML.from_document() |> LazyHTML.text()
      assert text =~ ~r|forge:[A-Za-z0-9_-]+@[^\s]*/git/PROJECT.git|
    end

    test "chosen projects, among the ones you are in", ctx do
      %{user: user, project: project} = ctx
      {:ok, view, _html} = page(ctx)

      view |> form("#token-form", %{"token" => %{"reach" => "projects"}}) |> render_change()

      view
      |> form("#token-form", %{
        "token" => %{
          "name" => "one",
          "reach" => "projects",
          "projects" => [project.id],
          "git" => "reader"
        }
      })
      |> render_submit()

      assert [token] = mine(user)
      assert token.reach == :projects
      assert [%{project_id: project_id}] = Repo.preload(token, :chosen_projects).chosen_projects
      assert project_id == project.id
    end

    test "Register projects is offered with every project, and kept", ctx do
      %{user: user} = ctx
      {:ok, view, _html} = page(ctx)

      issue(view, %{"name" => "registrar", "git" => "none", "register" => "true"})

      assert [token] = mine(user)
      assert token.register_projects
      assert token.reach == :every_project
    end

    test "one ticket's branch picks among the open tickets of your projects", ctx do
      %{user: user, project: project, other: other} = ctx
      {:ok, one} = Tickets.admit(project, %{title: "First"}, {:user, user.id})
      {:ok, two} = Tickets.admit(other, %{title: "Second"}, {:user, user.id})

      {:ok, view, _html} = page(ctx)
      view |> form("#token-form", %{"token" => %{"git" => "branch"}}) |> render_change()

      assert has_element?(view, ~s(#token-form option[value="#{one.id}"]), project.name)
      assert has_element?(view, ~s(#token-form option[value="#{two.id}"]), other.name)

      issue(view, %{"name" => "branch", "git" => "branch", "ticket" => two.id})

      assert [token] = mine(user)
      assert token.git_access == :branch
      assert token.ticket_id == two.id
      assert token.ref == "refs/heads/" <> two.branch
      assert has_element?(view, "#issued", "write ##{two.number}'s branch in #{other.name}")
    end

    test "a token that allows nothing is refused, whatever else was chosen", ctx do
      {:ok, view, _html} = page(ctx)

      assert issue(view, %{"name" => "nothing", "git" => "none"}) =~ "allows nothing"
      assert mine(ctx.user) == []
      assert has_element?(view, "#token-error")
      assert has_element?(view, ~s(#token-form input[name="token[name]"][value=nothing]))
    end

    test "a name is required and at most sixty characters, and markup is drawn as text", ctx do
      {:ok, view, _html} = page(ctx)

      assert issue(view, %{"name" => " "}) =~ "Give the token a name"

      html =
        render_submit(view, "issue", %{
          "token" =>
            Map.put(@defaults, "name", String.duplicate("n", 61)) |> Map.put("nonce", nonce(view))
        })

      assert html =~ "A name is at most 60 characters."
      assert mine(ctx.user) == []

      issue(view, %{"name" => "<b onload=x>bold</b>"})
      view |> element("#issued button", "I have copied it") |> render_click()
      html = render(view)
      refute html =~ "<b onload"
      assert html =~ "&lt;b onload=x&gt;"
    end

    test "never is offered in warning, and makes a token with no end", ctx do
      {:ok, view, _html} = page(ctx)

      view |> form("#token-form", %{"token" => %{"expiry" => "never"}}) |> render_change()
      assert has_element?(view, "#token-never.settings-warning")

      view
      |> form("#token-form", %{"token" => %{"name" => "forever", "git" => "reader"}})
      |> render_submit()

      assert [token] = mine(ctx.user)
      assert is_nil(token.expires_at)

      view |> element("#issued button", "I have copied it") |> render_click()

      assert has_element?(
               view,
               "#token-#{token.id} .tok-expiry.settings-warning",
               "never expires"
             )
    end

    test "a second submit of the same form makes one token", ctx do
      {:ok, view, _html} = page(ctx)
      params = @defaults |> TokenParams.draw() |> Map.put("nonce", nonce(view))

      render_submit(view, "issue", %{"token" => params})
      render_submit(view, "issue", %{"token" => params})

      assert [_one] = mine(ctx.user)
    end

    test "a project that is not yours, a reach no form offers and a forged key are refused",
         ctx do
      %{project: project} = ctx
      stranger_project = project!(user_fixture(), "theirs")
      {:ok, view, _html} = page(ctx)
      nonce = nonce(view)

      for params <- [
            %{"reach" => "projects", "projects" => [project.id, stranger_project.id]},
            %{"reach" => "projects", "projects" => []},
            %{"reach" => "tickets"},
            %{"tickets" => [project.id]},
            %{"owner_id" => "someone"}
          ] do
        params = @defaults |> Map.merge(params) |> Map.put("nonce", nonce)
        render_submit(view, "issue", %{"token" => params})
      end

      assert mine(ctx.user) == []
    end
  end

  describe "rows" do
    test "a project you have left is drawn without its name, and counts for nothing", ctx do
      %{user: user, project: project, other: other} = ctx

      {:ok, _s, token} =
        Tokens.issue(user,
          name: "chosen",
          reach: :projects,
          projects: [project.id, other.id],
          areas: %{tickets: :read},
          days: 20
        )

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^other.id and m.user_id == ^user.id
      )

      {:ok, view, html} = page(ctx, "")

      assert has_element?(view, "#token-#{token.id} .tok-reach", project.name)
      assert has_element?(view, "#token-#{token.id} .tok-reach", "a project you are no longer in")
      refute html =~ other.name
    end

    test "a token whose every chosen project is gone says it reaches nothing", ctx do
      %{user: user, other: other} = ctx

      {:ok, _s, token} =
        Tokens.issue(user,
          name: "orphaned",
          reach: :projects,
          projects: [other.id],
          areas: %{tickets: :read},
          days: 20
        )

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^other.id and m.user_id == ^user.id
      )

      {:ok, view, html} = page(ctx, "")

      assert has_element?(view, "#token-#{token.id} .tok-reach", "reaches nothing")
      refute html =~ other.name
    end

    test "a ticket token made in code says its tickets", ctx do
      %{user: user, project: project} = ctx
      {:ok, ticket} = Tickets.admit(project, %{title: "Persist"}, {:user, user.id})

      {:ok, _s, token} =
        Tokens.issue(user,
          name: "agent",
          reach: :tickets,
          tickets: [ticket.id],
          areas: %{pages: :write},
          days: 3
        )

      {:ok, view, _html} = page(ctx, "")

      assert has_element?(
               view,
               "#token-#{token.id} .tok-reach",
               "##{ticket.number} in #{project.name}"
             )
    end

    test "forty chosen projects and a 60-character name are drawn whole", ctx do
      %{user: user} = ctx
      many = for i <- 1..40, do: project!(user, "many#{i}")
      name = "<i>" <> String.duplicate("x", 53) <> "</i>"
      assert String.length(name) == 60

      {:ok, _s, token} =
        Tokens.issue(user,
          name: name,
          reach: :projects,
          projects: Enum.map(many, & &1.id),
          areas: %{tickets: :read},
          days: 20
        )

      {:ok, view, html} = page(ctx, "")

      assert has_element?(view, "#token-#{token.id} .settings-name", name)
      refute html =~ "<i>xxx"
      assert has_element?(view, "#token-#{token.id} .tok-reach", List.last(many).name)
      assert has_element?(view, "#token-#{token.id} .tok-reach", hd(many).name)
    end

    test "one made on the host says so, and a converted one is drawn like a new one", ctx do
      %{user: user} = ctx
      secret = api_token_fixture(user, "from-the-host")
      {:ok, _} = Tokens.authenticate(secret, :api)

      {:ok, view, html} = page(ctx, "")

      assert html =~ "from-the-host"
      assert html =~ "issued on the host"
      assert html =~ "never expires"
      assert html =~ "Register projects"
      assert has_element?(view, "#tokens .tok-expiry.settings-warning", "never expires")
    end

    test "revoked and expired rows are folded, and stay", ctx do
      %{user: user} = ctx
      {:ok, _s, live} = Tokens.issue(user, name: "live-one", git: :reader, days: 5)
      {:ok, _s, gone} = Tokens.issue(user, name: "gone-one", git: :reader, days: 5)
      {:ok, _} = Tokens.revoke(gone.id)

      {:ok, view, _html} = page(ctx, "")

      assert has_element?(view, "#token-#{live.id}")
      refute has_element?(view, "#token-#{gone.id}")
      view |> element("button", "Show expired and revoked · 1") |> render_click()
      assert has_element?(view, "#token-#{gone.id}.settings-spent", "revoked just now")
    end
  end

  describe "revoking" do
    test "revokes your own, keeping the row", ctx do
      %{user: user} = ctx
      {:ok, secret, token} = Tokens.issue(user, name: "mine", git: :reader, days: 5)
      {:ok, view, _html} = page(ctx, "")

      view |> element(~s(button[phx-value-id="#{token.id}"])) |> render_click()

      assert %Token{revoked_at: %DateTime{}} = Repo.get(Token, token.id)
      assert :error = Tokens.authenticate(secret, :api)
      refute has_element?(view, "#token-#{token.id}")
    end

    test "another person's token cannot be revoked by an id sent by hand", ctx do
      %{user: user} = ctx

      {:ok, theirs_secret, theirs} =
        Tokens.issue(user_fixture(), name: "theirs", git: :reader, days: 5)

      {:ok, _s, project_owned} = Tokens.issue(ctx.project, name: "pt", git: :reader, days: 5)
      {:ok, view, _html} = page(ctx, "")

      render_hook(view, "revoke", %{"id" => theirs.id})
      render_hook(view, "revoke", %{"id" => project_owned.id})

      assert is_nil(Repo.get(Token, theirs.id).revoked_at)
      assert is_nil(Repo.get(Token, project_owned.id).revoked_at)
      assert {:ok, _} = Tokens.authenticate(theirs_secret, :api)

      assert {:error, :not_found} = Operator.revoke_own_token(user, theirs.id)
    end

    test "a node admin cannot revoke another's either", ctx do
      %{user: user} = ctx
      {:ok, _s, token} = Tokens.issue(user, name: "mine", git: :reader, days: 5)

      admin = node_admin_fixture()
      {:ok, view, _html} = live(log_in_user(build_conn(), admin), "/users/settings")

      render_hook(view, "revoke", %{"id" => token.id})

      assert is_nil(Repo.get(Token, token.id).revoked_at)
    end
  end
end
