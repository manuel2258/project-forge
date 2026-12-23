defmodule ForgeWeb.OwnWorkflowLiveTest do
  @moduledoc """
  What a person sees of a ticket that may change its own workflow (`docs/design/own-workflow.md`,
  `docs/design/ui.md` § The details, § Creating things): the switch in the details and on the form,
  *own workflow* leading the subline of a ticket pinned from its own branch, the pin's commit and
  where it was read from, and the notice of a change that was refused.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.GitFixtures
  import Phoenix.LiveViewTest

  alias Forge.{Engine, Events, Projects, Repo, Tickets}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "own-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Own it"}, {:user, user.id})
    %{project: project, ticket: ticket}
  end

  defp page(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  defp pinned_from_branch!(ticket),
    do:
      ticket
      |> Ecto.Changeset.change(workflow_from: :branch, baseline_secrets: [])
      |> Repo.update!()

  describe "the switch in the details" do
    test "is off on a new ticket, says what it would do, and one tap turns it on and off", ctx do
      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      assert has_element?(view, ~s(#workflow-edits[role="switch"][aria-checked="false"]))
      assert has_element?(view, "#workflow-edits-line", "When on, what its jobs and chats change")
      assert has_element?(view, "#workflow-edits-line", ctx.ticket.branch)

      view |> element("#workflow-edits") |> render_click()

      assert Tickets.get!(ctx.ticket.id).workflow_edits
      assert has_element?(view, ~s(#workflow-edits[aria-checked="true"]))
      assert has_element?(view, "#workflow-edits-line", "applies before its next step")
      refute has_element?(view, "#workflow-edits-line", "waits for a person")

      view |> element("#workflow-edits") |> render_click()

      refute Tickets.get!(ctx.ticket.id).workflow_edits

      assert [%{payload: %{"on" => false}}, %{payload: %{"on" => true}}] =
               ctx.ticket.id
               |> Events.for_ticket()
               |> Enum.filter(&(&1.type == "ticket.workflow_edits"))
               |> Enum.sort_by(& &1.seq, :desc)
    end

    test "says, while the pin is read from the branch, that the merge waits for a person", ctx do
      {:ok, on} = set_switch(ctx, true)
      pinned_from_branch!(on)

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      assert has_element?(view, "#workflow-edits-line", "Merging into the default branch waits")
    end

    test "off on a pin from the branch says the merge still waits and nothing is applied", ctx do
      pinned_from_branch!(ctx.ticket)

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      assert has_element?(view, "#workflow-edits-line", "no longer applied")
      assert has_element?(view, "#workflow-edits-line", "until the ticket is re-pinned")
    end

    test "is not a button on a ticket that is over, which only says what it was", ctx do
      {:ok, _cancelled} = Engine.cancel(ctx.ticket, ctx.user.id)

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      refute has_element?(view, "#workflow-edits")
      assert has_element?(view, "#workflow-edits-state", "could not change its workflow")
    end
  end

  describe "a ticket pinned from its own branch" do
    test "leads the subline with own workflow, and the workflow fact says where it was read",
         ctx do
      pinned_from_branch!(ctx.ticket)

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      assert has_element?(view, "#top-bar .subline-lead", "own workflow")
      assert has_element?(view, "#workflow-from", "from #{ctx.ticket.branch}")
    end

    test "any other ticket says neither", ctx do
      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      refute has_element?(view, ".subline-lead")
      refute has_element?(view, "#workflow-from")
    end
  end

  describe "a change that was refused" do
    test "is shown with its commit, its reason cut and the whole behind a tap", ctx do
      why = String.duplicate("a long reason ", 40)

      facts = %{
        "commit" => String.duplicate("c", 40),
        "code" => "invalid",
        "why" => why,
        "secret" => nil,
        "stays_on" => ctx.ticket.workflow_commit
      }

      {:ok, _stuck} =
        Engine.stick(
          ctx.ticket,
          "its workflow change was not applied",
          {:workflow_refused, facts}
        )

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      assert has_element?(view, "#workflow-refused", String.slice(facts["commit"], 0, 12))
      assert has_element?(view, "#workflow-refused-why", "a long reason")
      assert has_element?(view, "#workflow-refused-whole summary")

      assert has_element?(
               view,
               "#workflow-refused",
               String.slice(ctx.ticket.workflow_commit, 0, 12)
             )
    end

    # The edge of the cut: 300 characters are shown whole, 301 are cut and the rest is a tap away.
    test "a reason of 300 characters is shown whole", ctx do
      view = refused_view(ctx, String.duplicate("w", 300))

      refute has_element?(view, "#workflow-refused-whole")
      refute view |> element("#workflow-refused-why") |> render() =~ "…"
    end

    test "a reason of 301 characters is cut, and the whole is a tap away", ctx do
      view = refused_view(ctx, String.duplicate("w", 301))

      assert has_element?(view, "#workflow-refused-whole summary")
      assert view |> element("#workflow-refused-why") |> render() =~ "…"
      refute view |> element("#workflow-refused-why") |> render() =~ String.duplicate("w", 301)
    end

    defp refused_view(ctx, why) do
      facts = %{
        "commit" => String.duplicate("c", 40),
        "code" => "invalid",
        "why" => why,
        "stays_on" => ctx.ticket.workflow_commit
      }

      {:ok, _stuck} = Engine.stick(ctx.ticket, "refused", {:workflow_refused, facts})
      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket))
      view
    end

    test "a reason is text, never markup", ctx do
      facts = %{
        "commit" => String.duplicate("c", 40),
        "code" => "invalid",
        "why" => "<script>alert(1)</script>",
        "stays_on" => ctx.ticket.workflow_commit
      }

      {:ok, _stuck} = Engine.stick(ctx.ticket, "refused", {:workflow_refused, facts})

      {:ok, view, html} = live(ctx.conn, page(ctx.project, ctx.ticket))

      refute html =~ "<script>alert(1)</script>"
      assert has_element?(view, "#workflow-refused-why", "<script>")
    end

    test "a ticket stopped on one draws no notice of the default branch having moved on", ctx do
      ticket = on!(ctx)
      # With the switch on the pin is compared with the ticket's own branch, not the default's.
      commit_to(Projects.repo_path(ctx.project), ticket.branch, %{
        ".forge/agents/implement.md" => "Different.\n"
      })

      assert Tickets.drift(Tickets.get!(ticket.id), ctx.project)

      facts = %{
        "commit" => String.duplicate("c", 40),
        "why" => "no",
        "stays_on" => ticket.workflow_commit
      }

      {:ok, _stuck} = Engine.stick(ticket, "refused", {:workflow_refused, facts})

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ticket))

      assert has_element?(view, "#workflow-refused")
      refute has_element?(view, "#pin-drift")
    end
  end

  describe "a push that was refused" do
    test "is said on the job's page: the paths, at most thirty, then how many more", ctx do
      [job | _] = Forge.Jobs.for_ticket(ctx.ticket.id)
      paths = for i <- 1..30, do: ".forge/commands/c#{i}.sh"

      {:ok, _event} =
        Events.append("job.push_refused", {:job, job.id}, %{
          ticket_id: ctx.ticket.id,
          job_id: job.id,
          payload: %{"ref" => "refs/heads/#{ctx.ticket.branch}", "paths" => paths, "count" => 35}
        })

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket) <> "/jobs/#{job.id}")

      assert has_element?(view, "#push-refused li", ".forge/commands/c1.sh")
      assert has_element?(view, "#push-refused-more", "and 5 more")
      assert view |> element("#push-refused") |> render() =~ "work was lost"
    end

    test "names the thirtieth path and no thirty-first, each cut at 120 characters", ctx do
      [job | _] = Forge.Jobs.for_ticket(ctx.ticket.id)
      paths = for i <- 1..31, do: ".forge/commands/c#{i}.sh"
      long = ".forge/" <> String.duplicate("x", 200)

      {:ok, _event} =
        Events.append("job.push_refused", {:job, job.id}, %{
          ticket_id: ctx.ticket.id,
          job_id: job.id,
          payload: %{
            "ref" => "refs/heads/#{ctx.ticket.branch}",
            "paths" => [long | paths],
            "count" => 32
          }
        })

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket) <> "/jobs/#{job.id}")

      assert has_element?(view, "#push-refused li", ".forge/commands/c29.sh")
      refute has_element?(view, "#push-refused li", ".forge/commands/c30.sh")
      assert has_element?(view, "#push-refused-more", "and 2 more")

      html = view |> element("#push-refused") |> render()
      assert html =~ String.slice(long, 0, 120)
      refute html =~ String.slice(long, 0, 121)
    end

    test "is not said of a job whose push was not refused", ctx do
      [job | _] = Forge.Jobs.for_ticket(ctx.ticket.id)

      {:ok, view, _html} = live(ctx.conn, page(ctx.project, ctx.ticket) <> "/jobs/#{job.id}")

      refute has_element?(view, "#push-refused")
    end
  end

  describe "the ticket form" do
    test "admits a ticket with the switch on when it is on, and off when it is not", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/tickets/new?project=#{ctx.project.name}")

      assert has_element?(view, ~s(#ticket-workflow-edits[role="switch"]))
      refute has_element?(view, "#ticket-workflow-edits[checked]")

      assert has_element?(view, "#ticket-workflow-edits-hint", "before the ticket's next step")
      assert has_element?(view, "#ticket-workflow-edits-hint", "waits for a person")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#ticket-form", %{
                 "ticket" => %{
                   "project" => ctx.project.name,
                   "title" => "Switched on",
                   "workflow_edits" => "true"
                 }
               })
               |> render_submit(%{"on_hold" => "false"})

      [on, _first] = Enum.sort_by(Tickets.list(ctx.project), & &1.number, :desc)
      assert to == "/tickets/#{ctx.project.name}/#{on.number}"
      assert on.workflow_edits
    end

    test "a form submitted without it leaves it off", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/tickets/new?project=#{ctx.project.name}")

      assert {:error, {:live_redirect, _to}} =
               view
               |> form("#ticket-form", %{
                 "ticket" => %{"project" => ctx.project.name, "title" => "Plain"}
               })
               |> render_submit(%{"on_hold" => "false"})

      assert Enum.all?(Tickets.list(ctx.project), &(not &1.workflow_edits))
    end
  end

  defp on!(ctx) do
    {:ok, on} = set_switch(ctx, true)
    on
  end

  defp set_switch(ctx, on?), do: Forge.Operator.set_workflow_edits(ctx.ticket, ctx.user, on?)
end
