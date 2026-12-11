defmodule ForgeWeb.AccessLiveTest do
  @moduledoc """
  Access on the screens (`docs/design/ui.md` § Access): the queue's item for a request, the grant
  sheet that decides it, the job page's Access section and a conversation's details and Talk card.

  What these hold, each by the press that would break it: a person decides only a job of a project
  they are in; a second Grant of one sheet grants once; the agent's reason is text and never
  markup; a refusal sends the word typed with it; and a withdrawal is offered to the granter and
  an admin and no one else.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Forge.{Events, Grants, Queue, Repo}
  alias Forge.Grants.{Grant, Request}
  alias Forge.Jobs.Job

  setup :register_and_log_in_user

  setup %{user: user} do
    project = project_fixture()
    join!(project, user, :member)
    ticket = ticket_fixture(%{project: project})
    job = running!(job_fixture(%{ticket: ticket}))
    %{project: project, ticket: ticket, job: job}
  end

  defp running!(job) do
    job
    |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
    |> Repo.update!()
  end

  defp ask!(job, attrs \\ %{}) do
    {:ok, request, nil} =
      Grants.request(job, Map.merge(%{"reason" => "I need the sibling's notes."}, attrs))

    request
  end

  defp job_path(ctx), do: ~p"/tickets/#{ctx.project.name}/#{ctx.ticket.number}/jobs/#{ctx.job.id}"

  defp access_items(user), do: Enum.filter(Queue.items(user), &(&1.kind == :access))

  defp event_types(ticket), do: ticket.id |> Events.for_ticket() |> Enum.map(& &1.type)

  describe "the queue's item" do
    test "draws the request: the reason as text, what it asks for, and the way to decide it",
         %{conn: conn, job: job} do
      ask!(job, %{
        "reason" => "<script>alert(1)</script> and <b>bold</b>",
        "areas" => %{"documents" => "write"},
        "git" => "reader"
      })

      {:ok, view, html} = live(conn, ~p"/")

      refute html =~ "<script>alert"
      assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert has_element?(view, "#queue-access-card-asks", "Write: documents")
      assert has_element?(view, "#queue-access-card-asks", "Git: read every branch")
      assert has_element?(view, "#queue-access-card-holds", "reads")
      assert has_element?(view, "#access-review", "Review and grant")
      assert has_element?(view, "#access-refuse")
      assert has_element?(view, "#access-word")
    end

    test "only a live job of one of the person's projects is an item", ctx do
      ask!(ctx.job)
      assert [%{kind: :access}] = access_items(ctx.user)

      other = project_fixture()
      other_job = running!(job_fixture(%{ticket: ticket_fixture(%{project: other})}))
      ask!(other_job)
      assert [_just_mine] = access_items(ctx.user)

      ctx.job
      |> Job.progress_changeset(%{status: :finished, outcome: :converged})
      |> Repo.update!()

      assert [] = access_items(ctx.user)
    end

    test "Review and grant opens the sheet on what the job asked, and Grant decides it",
         %{conn: conn, job: job, user: user} = ctx do
      request = ask!(job, %{"areas" => %{"documents" => "write"}})
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#access-review") |> render_click()
      assert has_element?(view, "#grant-sheet")
      assert has_element?(view, "#grant-asked")

      assert has_element?(
               view,
               "#grant-area-documents-level input[type=radio][value=write][checked]"
             )

      view
      |> form("#grant-form", %{"grant" => %{"areas" => %{"documents" => "read"}}})
      |> render_submit()

      refute has_element?(view, "#grant-sheet")
      assert %Grant{how: :changed, granter_id: granter} = Grants.in_force(job)
      assert granter == user.id
      assert Repo.get!(Request, request.id).status == :granted
      assert access_items(user) == []
      assert "access.granted" in event_types(ctx.ticket)
    end

    # **The mutation that matters**: spend the nonce only after the grant is made. A second Grant of
    # the sheet, sent as a double tap sends it, then grants twice.
    test "a second Grant of the same sheet grants once", %{conn: conn, job: job} do
      ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#access-review") |> render_click()

      params = %{
        "nonce" => nonce(view),
        "job" => job.id,
        "reach" => "project",
        "git" => "none",
        "areas" => %{"documents" => "read"}
      }

      render_submit(view, "grant:submit", %{"grant" => params})
      render_submit(view, "grant:submit", %{"grant" => params})

      assert Repo.aggregate(Grant, :count) == 1
    end

    test "a choice the page did not offer is refused in the sheet and grants nothing",
         %{conn: conn, job: job} do
      ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#access-review") |> render_click()

      render_submit(view, "grant:submit", %{
        "grant" => %{
          "nonce" => nonce(view),
          "reach" => "projects",
          "projects" => [Ecto.UUID.generate()],
          "git" => "none",
          "areas" => %{}
        }
      })

      assert has_element?(view, "#grant-error", "your own projects")
      assert has_element?(view, "#grant-sheet")
      assert Repo.aggregate(Grant, :count) == 0
    end

    test "Refuse sends the word typed, and the request is decided",
         %{conn: conn, job: job, user: user} = ctx do
      request = ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")

      view |> form("#access-word-form", %{"comment" => "Not this one"}) |> render_change()
      view |> form("#access-word-form") |> render_submit()

      assert %Request{status: :refused, comment: "Not this one"} = Repo.get!(Request, request.id)
      assert access_items(user) == []
      assert "access.refused" in event_types(ctx.ticket)
    end

    test "a press naming a job of a project the person is not in does nothing and says so",
         %{conn: conn} do
      other = project_fixture()
      stranger_job = running!(job_fixture(%{ticket: ticket_fixture(%{project: other})}))
      ask!(stranger_job)

      {:ok, view, _html} = live(conn, ~p"/")
      render_click(view, "grant:open", %{"job" => stranger_job.id, "from" => "request"})

      refute has_element?(view, "#grant-sheet")
      assert Grants.in_force(stranger_job) == nil

      render_click(view, "access:withdraw", %{"job" => stranger_job.id})
      render_click(view, "access:refuse", %{"job" => stranger_job.id, "request" => "x"})
      assert Grants.open_request(stranger_job).status == :open
    end
  end

  describe "the sheet's own events" do
    test "the form keeps what was typed, Close folds the sheet, and a reconnect opens it again",
         %{conn: conn, job: job} do
      ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#access-review") |> render_click()
      nonce = nonce(view)

      render_change(view, "grant:change", %{
        "grant" => %{"job" => job.id, "nonce" => nonce, "reach" => "project", "git" => "reader"}
      })

      assert has_element?(view, "#grant-form input[name='grant[git]'][value='reader'][checked]")
      assert nonce(view) == nonce

      render_click(view, "grant:close", %{})
      refute has_element?(view, "#grant-sheet")

      # A reconnect replays the form's change into a page that mounted with the sheet folded.
      render_change(view, "grant:change", %{
        "grant" => %{
          "job" => job.id,
          "nonce" => "kept-nonce",
          "reach" => "project",
          "git" => "none"
        }
      })

      assert has_element?(view, "#grant-sheet")
      assert nonce(view) == "kept-nonce"
    end

    test "a change naming a job the person cannot see opens nothing; an unknown event is ignored",
         %{conn: conn} do
      stranger = running!(job_fixture(%{ticket: ticket_fixture(%{project: project_fixture()})}))
      ask!(stranger)
      {:ok, view, _html} = live(conn, ~p"/")

      render_change(view, "grant:change", %{"grant" => %{"job" => stranger.id, "nonce" => "n"}})
      render_click(view, "access:nothing", %{})

      refute has_element?(view, "#grant-sheet")
    end

    # The item is stale: somebody else refused the request after the queue drew it (`Grants.refuse/4`
    # is below the operation that tells every page, so this page still holds the item). A sheet
    # opened on no request would grant *unasked*, over what that person decided.
    test "Review and grant on a request decided meanwhile opens no sheet and grants nothing",
         %{conn: conn, job: job, user: user} do
      request = ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#access-review")

      assert {:ok, _request} = Grants.refuse(job, user, request.id, "not now")
      render_click(view, "grant:open", %{"job" => job.id, "from" => "request"})

      refute has_element?(view, "#grant-sheet")
      assert render(view) =~ "decided this request first"
      assert Repo.aggregate(Grant, :count) == 0
    end

    # **A reconnect is the other way to a sheet over a request that is no longer open**: the form
    # names the request it was drawn for, and a sheet rebuilt from whatever is open now would carry
    # none, and grant *unasked* over what somebody else decided.
    test "a reconnect for a request decided meanwhile opens no sheet and grants nothing",
         %{conn: conn, job: job, user: user} do
      request = ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")
      assert {:ok, _request} = Grants.refuse(job, user, request.id, "not now")

      render_change(view, "grant:change", %{
        "grant" => %{
          "job" => job.id,
          "request" => request.id,
          "nonce" => "kept-nonce",
          "reach" => "project",
          "git" => "reader"
        }
      })

      refute has_element?(view, "#grant-sheet")
      assert render(view) =~ "decided this request first"
      assert Repo.aggregate(Grant, :count) == 0
    end

    test "a reconnect restores the sheet over the request its form names, and no other",
         %{conn: conn, job: job} do
      request = ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")

      change = fn named ->
        render_change(view, "grant:change", %{
          "grant" => %{
            "job" => job.id,
            "request" => named,
            "nonce" => "kept-nonce",
            "reach" => "project",
            "git" => "none"
          }
        })
      end

      change.(request.id)
      assert has_element?(view, "#grant-asked")

      # The request was replaced by a newer one: the form names one that is no longer the open one.
      render_click(view, "grant:close", %{})
      {:ok, newer, %Request{}} = Grants.request(job, %{"reason" => "Something else."})
      assert newer.id != request.id
      change.(request.id)
      refute has_element?(view, "#grant-sheet")
      change.(newer.id)
      assert has_element?(view, "#grant-asked")

      # A sheet drawn for no request stays unasked when one has been asked since.
      render_click(view, "grant:close", %{})
      change.("")
      assert has_element?(view, "#grant-sheet")
      refute has_element?(view, "#grant-asked")
    end

    test "a person who left the project can still withdraw the grant they lent",
         %{conn: conn, job: job, user: user, project: project} do
      {:ok, _grant, nil, nil} = Grants.grant(job, user, grant_params())
      {:ok, view, _html} = live(conn, ~p"/")

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^project.id and m.user_id == ^user.id
      )

      render_click(view, "access:withdraw", %{"job" => job.id})
      assert Grants.in_force(job) == nil
    end

    # The widening that lets a granter who left the project take a grant back is for that press alone.
    test "a person who left the project, holding its grant, still cannot open the sheet",
         %{conn: conn, job: job, user: user, project: project} do
      {:ok, _grant, nil, nil} = Grants.grant(job, user, grant_params())
      ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^project.id and m.user_id == ^user.id
      )

      render_click(view, "grant:open", %{"job" => job.id, "from" => "request"})
      render_click(view, "grant:open", %{"job" => job.id})
      render_change(view, "grant:change", %{"grant" => %{"job" => job.id, "nonce" => "n"}})

      refute has_element?(view, "#grant-sheet")
    end

    test "a request decided already, and a job holding no grant, are said so and change nothing",
         %{conn: conn, job: job} do
      request = ask!(job)
      {:ok, view, _html} = live(conn, ~p"/")

      render_click(view, "access:withdraw", %{"job" => job.id})
      assert Grants.open_request(job).id == request.id

      render_click(view, "access:refuse", %{"job" => job.id, "request" => Ecto.UUID.generate()})
      assert has_element?(view, "#queue-access-error", "decided")
      assert Grants.open_request(job).id == request.id
    end
  end

  describe "the job page's Access section" do
    test "says what the job holds before a grant, and offers Grant access", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, job_path(ctx))

      assert has_element?(view, "#job-access-reach", ctx.project.name)
      assert has_element?(view, "#job-access-none")
      assert has_element?(view, "#job-access-grant", "Grant access")
      refute has_element?(view, "#job-access-withdraw")
    end

    test "a grant made here is drawn with who and how, and its granter may withdraw it",
         %{conn: conn, user: user, job: job} = ctx do
      {:ok, view, _html} = live(conn, job_path(ctx))
      view |> element("#job-access-grant") |> render_click()

      view
      |> form("#grant-form", %{"grant" => %{"areas" => %{"documents" => "write"}}})
      |> render_submit()

      assert has_element?(view, "#job-access-by", user.email)
      assert has_element?(view, "#job-access-may", "Write: documents")
      assert has_element?(view, "#job-access-recorded")
      assert has_element?(view, "#job-access-grant", "Change it")
      assert has_element?(view, "#job-access-withdraw")

      view |> element("#job-access-withdraw") |> render_click()

      assert Grants.in_force(job) == nil
      assert has_element?(view, "#job-access-none")
    end

    # **The nonce is what makes a double tap grant once** when no request is open to be decided
    # (a request's id is a second guard on the queue's sheet): spent by the first Grant, so that the
    # second, which would replace the first with a second row, is a press on nothing.
    test "a second Grant of an unasked sheet grants once", %{conn: conn, job: job} = ctx do
      {:ok, view, _html} = live(conn, job_path(ctx))
      view |> element("#job-access-grant") |> render_click()

      params = %{
        "nonce" => nonce(view),
        "job" => job.id,
        "reach" => "project",
        "git" => "none",
        "areas" => %{"documents" => "read"}
      }

      render_submit(view, "grant:submit", %{"grant" => params})
      render_submit(view, "grant:submit", %{"grant" => params})

      assert Repo.aggregate(Grant, :count) == 1
    end

    test "another member who did not grant it is not offered Withdraw, and cannot",
         %{conn: conn, job: job} = ctx do
      granter = member_fixture(ctx.project, :member)
      {:ok, _grant, nil, nil} = Grants.grant(job, granter, grant_params())

      {:ok, view, _html} = live(conn, job_path(ctx))
      assert has_element?(view, "#job-access-by", granter.email)
      refute has_element?(view, "#job-access-withdraw")

      render_click(view, "access:withdraw", %{"job" => job.id})
      assert Grants.in_force(job)
      assert has_element?(view, "#job-access-error")
    end

    test "an admin is offered Withdraw for a grant that is not theirs",
         %{conn: conn, user: user, job: job} = ctx do
      Repo.update_all(from(m in Forge.Projects.Member, where: m.user_id == ^user.id),
        set: [role: :admin]
      )

      granter = member_fixture(ctx.project, :member)
      {:ok, _grant, nil, nil} = Grants.grant(job, granter, grant_params())

      {:ok, view, _html} = live(conn, job_path(ctx))
      assert has_element?(view, "#job-access-withdraw")
    end

    test "a request waiting is drawn, and the job says it waits for access",
         %{conn: conn} = ctx do
      ask!(ctx.job)

      ctx.job
      |> Job.progress_changeset(%{status: :waiting})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, job_path(ctx))
      assert has_element?(view, "#job-access-request")
      assert has_element?(view, "#job-access-review", "Review and grant")
      assert has_element?(view, "#job-wait", "waiting for access")
    end

    test "a finished job has no section: its grant ended with it",
         %{conn: conn, job: job} = ctx do
      {:ok, _grant, nil, nil} = Grants.grant(job, ctx.user, grant_params())

      job
      |> Job.progress_changeset(%{status: :finished, outcome: :converged})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, job_path(ctx))
      refute has_element?(view, "#job-access")
    end
  end

  describe "a conversation" do
    setup %{project: project} do
      chat =
        chat_fixture(%{project: project})
        |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
        |> Repo.update!()

      %{chat: chat_started!(chat)}
    end

    test "its details hold the Access section, and Talk the card of a request",
         %{conn: conn, chat: chat} do
      ask!(chat, %{"reason" => "Read <i>this</i> please"})
      {:ok, view, html} = live(conn, ~p"/chats/#{chat.id}")

      assert has_element?(view, "#chat-access")
      assert has_element?(view, "#talk-access")
      assert has_element?(view, "#talk-access-card-asks")
      assert html =~ "Read &lt;i&gt;this&lt;/i&gt; please"
      assert has_element?(view, "#talk-access-review")
      assert has_element?(view, "#talk-access-refuse")
    end

    test "Review and grant from Talk decides it, and the chat is told as the person's message",
         %{conn: conn, chat: chat, user: user} do
      request = ask!(chat)
      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

      view |> element("#talk-access-review") |> render_click()
      assert has_element?(view, "#grant-sheet")
      view |> form("#grant-form") |> render_submit()

      assert Repo.get!(Request, request.id).status == :granted
      refute has_element?(view, "#talk-access")

      assert [%{payload: %{"text" => told}, actor: actor}] =
               Events.for_job_types(chat.id, ["chat.message"])

      assert told =~ "[Access] #{user.email} granted your request"
      assert actor["id"] == user.id
    end

    test "Refuse from Talk refuses it", %{conn: conn, chat: chat} do
      request = ask!(chat)
      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

      view |> element("#talk-access-refuse") |> render_click()

      assert Repo.get!(Request, request.id).status == :refused
      refute has_element?(view, "#talk-access")
    end
  end

  defp nonce(view) do
    view |> element("#grant-form input[name='grant[nonce]']") |> render() |> attr("value")
  end

  defp attr(html, name) do
    [value] = Regex.run(~r/#{name}="([^"]*)"/, html, capture: :all_but_first)
    value
  end

  defp grant_params do
    %{
      reach: :project,
      projects: [],
      areas: Forge.Tokens.Areas.build(%{documents: :write}),
      git: :none,
      git_ticket_id: nil
    }
  end
end
