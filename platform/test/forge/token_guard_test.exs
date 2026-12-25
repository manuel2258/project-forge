defmodule Forge.TokenGuardTest do
  @moduledoc """
  The one guard at the operation (`docs/design/tokens.md` § The one guard): every guarded
  `Forge.Operator` function asks for its area, then the token's reach, then the capability of the
  owner — for a person's token the person's own — and records a person's act as the person via the
  token.
  """

  use Forge.DataCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Artifacts, Attachments, Events, Operator, Pages, Repo, Tickets}
  alias Forge.Attachments.Batch
  alias Forge.Git.Tokens
  alias Forge.Tickets.Takeover
  alias Forge.Tokens.{Areas, Guard}

  setup do
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    project = project!()
    {:ok, ticket} = Tickets.admit(project, %{title: "T"}, :system)
    admin = member_fixture(project, :admin)
    member = member_fixture(project, :member)

    %{project: project, ticket: ticket, admin: admin, member: member}
  end

  defp project! do
    {:ok, project} =
      register_owned!(%{
        name: "tg-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    project
  end

  # A person's token holding `areas` (a map of area to level), reaching every project.
  defp person_token!(user, areas, opts \\ []) do
    {:ok, _secret, token} =
      Tokens.issue(user, Keyword.merge([name: "t", git: :none, areas: areas], opts))

    token
  end

  defp project_token!(project, areas) do
    {:ok, _secret, token} = Tokens.issue(project, name: "p", git: :none, areas: areas)
    token
  end

  # Everything the areas offer, but `need`.
  defp all_but({area, _level}) do
    all = Map.from_struct(Areas.all(:write))
    Map.put(all, area, if(area == :decisions, do: :none, else: :read))
  end

  defp only({area, level}), do: %{area => level}

  # Past the guard the stand-in arguments of these calls may fail in the operation's own ways, and
  # what is asked here is only whether the guard let them through.
  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  defp forbidden?({:error, {:forbidden, _need}}), do: true
  defp forbidden?(_other), do: false

  defp calls(%{project: project, ticket: ticket}) do
    id = Ecto.UUID.generate()
    [job | _] = Forge.Jobs.for_ticket(ticket.id)
    proposal = proposal_fixture(%{job: job, file: "p.md", title: "P"})
    tickets_write = {:tickets, :write}

    [
      {"hold", tickets_write, &Operator.hold(ticket, &1)},
      {"release", tickets_write, &Operator.release(ticket, &1)},
      {"stop_now", tickets_write, &Operator.stop_now(ticket, &1)},
      {"retry", tickets_write, &Operator.retry(ticket, &1)},
      {"extend", tickets_write, &Operator.extend(ticket, &1, id, %{})},
      {"cancel", tickets_write, &Operator.cancel(ticket, &1)},
      {"restore", tickets_write, &Operator.restore(ticket, &1)},
      {"unpack", tickets_write, &Operator.unpack(ticket, &1)},
      {"retitle", tickets_write, &Operator.retitle(ticket, &1, "New")},
      {"set_milestone", tickets_write, &Operator.set_milestone(ticket, &1, nil)},
      {"move_ticket", tickets_write, &Operator.move_ticket(ticket, &1, :top)},
      {"set_priority", tickets_write, &Operator.set_priority(ticket, &1, "high")},
      {"add_dependency", tickets_write, &Operator.add_dependency(ticket, &1, 9_999)},
      {"remove_dependency", tickets_write, &Operator.remove_dependency(ticket, &1, 9_999)},
      {"take_over", tickets_write, &Operator.take_over(ticket, &1)},
      {"hand_back", tickets_write, &Operator.hand_back(ticket, &1)},
      {"keep_work", tickets_write, &Operator.keep_work(ticket, &1, id)},
      {"admit", tickets_write, &Operator.admit(project, &1, %{title: "x", on_hold: true})},
      {"accept_proposal", tickets_write,
       &Operator.accept_proposal(proposal.id, &1, nil, nil, on_hold: true)},
      {"decline_proposal", tickets_write, &Operator.decline_proposal(proposal.id, &1)},
      {"answer", {:decisions, :write}, &Operator.answer(ticket, &1, "k", %{choice: "a"})},
      {"answer_all", {:decisions, :write}, &Operator.answer_all(ticket, &1, id, %{"k" => %{}})},
      {"decide", {:decisions, :write}, &Operator.decide(ticket, &1, :approved, nil)},
      {"transition", {:decisions, :write}, &Operator.transition(ticket, &1, "nowhere")},
      {"edit", {:documents, :write}, &Operator.edit(ticket, &1, "plan.md", "x")},
      {"clear_warm_build", {:builds, :write}, &Operator.clear_warm_build(ticket, &1)},
      {"create_milestone", {:milestones, :write},
       &Operator.create_milestone(project, &1, %{name: "m"})},
      {"update_milestone", {:milestones, :write},
       &Operator.update_milestone(project, &1, id, %{name: "n"})},
      {"set_current_milestone", {:milestones, :write},
       &Operator.set_current_milestone(project, &1, nil)},
      {"close_milestone", {:milestones, :write}, &Operator.close_milestone(project, &1, id)},
      {"reopen_milestone", {:milestones, :write}, &Operator.reopen_milestone(project, &1, id)},
      {"move_milestone", {:milestones, :write}, &Operator.move_milestone(project, &1, id, :top)},
      {"dismiss_schedule", {:schedules, :write},
       &Operator.dismiss_schedule(project, &1, nil, "weekly")}
    ]
  end

  describe "every guarded operation names its area" do
    test "a token holding everything but the need is told what it lacks, and exactly the need passes",
         %{admin: admin} = ctx do
      project = ctx.project

      for {label, need, call} <- calls(ctx) do
        lacking = [
          {"a person's", person_token!(admin, all_but(need))},
          {"a project's", project_token!(project, all_but(need))}
        ]

        for {whose, token} <- lacking do
          assert {:error, {:forbidden, ^need}} = call.(token), "#{whose} token, #{label}"
        end

        holding = [
          {"a person's", person_token!(admin, only(need))},
          {"a project's", project_token!(project, only(need))}
        ]

        for {whose, token} <- holding do
          refute forbidden?(outcome(fn -> call.(token) end)), "#{whose} token, #{label}"
        end
      end
    end

    test "the area is asked before the reach: a token without it learns nothing of what exists",
         %{admin: admin} do
      elsewhere = project!()
      {:ok, theirs} = Tickets.admit(elsewhere, %{title: "Theirs"}, :system)
      read_only = person_token!(admin, %{tickets: :read})

      assert {:error, {:forbidden, {:tickets, :write}}} = Operator.hold(theirs, read_only)
      assert {:error, {:forbidden, {:tickets, :write}}} = Operator.hold(theirs, read_only)
    end

    test "a token that holds the area but not the ticket is told it does not exist", %{
      admin: admin
    } do
      elsewhere = project!()
      {:ok, theirs} = Tickets.admit(elsewhere, %{title: "Theirs"}, :system)
      write = person_token!(admin, Map.from_struct(Areas.all(:write)))

      assert {:error, :not_found} = Operator.hold(theirs, write)
      assert {:error, :not_found} = Operator.admit(elsewhere, write, %{title: "x", on_hold: true})
      assert {:error, :not_found} = Operator.create_milestone(elsewhere, write, %{name: "m"})
    end
  end

  describe "the guard asked directly" do
    test "a project's token holds :use and never :manage, whatever its areas", ctx do
      %{project: project} = ctx
      token = project_token!(project, Map.from_struct(Areas.all(:write)))

      assert :ok = Guard.permit(token, project, {:tickets, :write}, :use)
      assert {:error, :forbidden} = Guard.permit(token, project, {:tickets, :write}, :manage)
    end

    # A job's token with a grant is its granter's own role, never more: a member lends `:use`,
    # and `:manage` is an admin's.
    test "a granted job's token holds the granter's role in the project, no more", ctx do
      %{project: project, ticket: ticket, admin: admin, member: member} = ctx

      running = %{status: :running, started_at: DateTime.utc_now(:second)}

      job =
        %{ticket: ticket, attempt: 7}
        |> job_fixture()
        |> Forge.Jobs.Job.progress_changeset(running)
        |> Repo.update!()

      {:ok, _secret, row} = Tokens.issue_for_job(job, ticket, project)
      areas = Areas.build(%{tickets: :write})

      grant = fn who ->
        {:ok, _grant, nil, _replaced} =
          Forge.Grants.grant(job, who, %{
            reach: :project,
            projects: [],
            areas: areas,
            git: :none,
            git_ticket_id: nil
          })

        Forge.Grants.load(Repo.get!(Forge.Git.Token, row.id))
      end

      lent_by_member = grant.(member)
      assert :ok = Guard.permit(lent_by_member, project, {:tickets, :write}, :use)
      need = {:tickets, :write}
      assert {:error, :forbidden} = Guard.permit(lent_by_member, project, need, :manage)

      lent_by_admin = grant.(admin)
      assert :ok = Guard.permit(lent_by_admin, project, {:tickets, :write}, :manage)
    end

    test "a ticket token stops reaching its ticket when the person leaves the ticket's project",
         ctx do
      %{ticket: ticket, admin: admin, project: project} = ctx
      token = person_token!(admin, %{tickets: :write}, reach: :tickets, tickets: [ticket.id])

      assert Guard.ticket?(token, ticket)

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^project.id and m.user_id == ^admin.id
      )

      refute Guard.ticket?(token, ticket)
    end

    test "a person who is suspended, or was never approved, reaches no project", ctx do
      %{admin: admin, project: project} = ctx
      token = person_token!(admin, %{tickets: :read})

      assert [%{id: id}] = Guard.projects(token)
      assert id == project.id

      suspended =
        Repo.update!(Ecto.Changeset.change(admin, suspended_at: DateTime.utc_now(:second)))

      assert Guard.projects(token) == []

      Repo.update!(Ecto.Changeset.change(suspended, suspended_at: nil, approved_at: nil))
      assert Guard.projects(token) == []
    end
  end

  describe "a hand-back that moves the ticket" do
    # `Engine.hand_back/3` continues from `to` with `choose/3` — the call a transition makes, which
    # approves the documents of the edge or jumps. Tickets *write* is not that.
    test "needs Decisions write as well as Tickets write, and resting where it is does not",
         %{admin: admin, project: project, ticket: ticket} do
      for token <- [
            person_token!(admin, %{tickets: :write}),
            project_token!(project, %{tickets: :write})
          ] do
        {:ok, taken} = Operator.take_over(Tickets.get!(ticket.id), token)

        assert {:error, {:forbidden, {:decisions, :write}}} =
                 Operator.hand_back(taken, token, to: "planning")

        # Asked before the note and the step are read: a bad note does not hide the refusal.
        assert {:error, {:forbidden, {:decisions, :write}}} =
                 Operator.hand_back(taken, token, to: "planning", note: "a\0b")

        # Refused before anything was closed: the ticket is still taken over.
        assert Tickets.get!(ticket.id).takeover_id == taken.takeover_id

        # Under the lock too: a stale copy that says the ticket rests in `to` does not slip past.
        stale = %{taken | state: "planning"}

        assert {:error, {:forbidden, {:decisions, :write}}} =
                 Operator.hand_back(stale, token, to: "planning")

        assert {:ok, back} = Operator.hand_back(taken, token)
        assert back.takeover_id == nil
      end
    end

    test "passes with Decisions write too", %{admin: admin, ticket: ticket} do
      token = person_token!(admin, %{tickets: :write, decisions: :write})
      {:ok, taken} = Operator.take_over(Tickets.get!(ticket.id), token)

      refute forbidden?(outcome(fn -> Operator.hand_back(taken, token, to: "planning") end))
    end
  end

  describe "files" do
    test "files riding on an act need Documents write, whatever the act's own area", ctx do
      %{project: project, admin: admin} = ctx
      batch = %Batch{uploads: [%{id: Ecto.UUID.generate(), name: "a.png"}]}
      attrs = %{title: "x", on_hold: true, attachments: batch}

      for token <- [
            person_token!(admin, %{tickets: :write}),
            project_token!(project, %{tickets: :write})
          ] do
        assert {:error, {:forbidden, {:documents, :write}}} =
                 Operator.admit(project, token, attrs)

        # The same act with no files is Tickets write alone.
        assert {:ok, _ticket} = Operator.admit(project, token, %{title: "x", on_hold: true})
      end

      with_files = person_token!(admin, %{tickets: :write, documents: :write})
      refute forbidden?(outcome(fn -> Operator.admit(project, with_files, attrs) end))
    end
  end

  describe "reach" do
    test "a project the person left is refused as one that does not exist", ctx do
      %{ticket: ticket, project: project} = ctx
      user = member_fixture(project, :member)
      token = person_token!(user, Map.from_struct(Areas.all(:write)))

      refute match?({:error, :not_found}, outcome(fn -> Operator.hold(ticket, token) end))

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^project.id and m.user_id == ^user.id
      )

      assert {:error, :not_found} = Operator.hold(ticket, token)
    end

    test "chosen projects reach those and no other project the person is in", ctx do
      %{ticket: ticket, project: project} = ctx
      other = project!()
      {:ok, theirs} = Tickets.admit(other, %{title: "Other"}, :system)
      user = member_fixture(project, :admin)
      join!(other, user, :admin)

      token =
        person_token!(user, Map.from_struct(Areas.all(:write)),
          reach: :projects,
          projects: [other.id]
        )

      assert {:error, :not_found} = Operator.retitle(ticket, token, "x")
      assert {:ok, _} = Operator.retitle(theirs, token, "x")
    end

    test "a suspended person's token reaches nothing", ctx do
      %{ticket: ticket, admin: admin} = ctx
      token = person_token!(admin, Map.from_struct(Areas.all(:write)))
      Repo.update!(Ecto.Changeset.change(admin, suspended_at: DateTime.utc_now(:second)))

      assert {:error, :not_found} = Operator.hold(ticket, token)
    end

    test "a ticket token reaches its tickets, not the others, and nothing project-wide", ctx do
      %{ticket: ticket, project: project, admin: admin} = ctx
      {:ok, other} = Tickets.admit(project, %{title: "Other"}, :system)
      all = Map.from_struct(Areas.all(:write))

      {:ok, _secret, projects_token} =
        Tokens.issue(project,
          name: "p",
          git: :none,
          areas: all,
          reach: :tickets,
          tickets: [ticket.id]
        )

      for token <- [
            person_token!(admin, all, reach: :tickets, tickets: [ticket.id]),
            projects_token
          ] do
        refute match?(
                 {:error, :not_found},
                 outcome(fn -> Operator.retitle(ticket, token, "mine") end)
               )

        assert {:error, :not_found} = Operator.retitle(other, token, "not mine")
        assert {:error, :not_found} = Operator.admit(project, token, %{title: "x", on_hold: true})
        assert {:error, :not_found} = Operator.create_milestone(project, token, %{name: "m"})
        assert {:error, :not_found} = Operator.dismiss_schedule(project, token, nil, "weekly")
      end
    end

    test "a done ticket stays reachable by a ticket token naming it, and what it refuses is refused",
         ctx do
      %{ticket: ticket, admin: admin} = ctx
      Repo.update!(Ecto.Changeset.change(ticket, status: :done))

      token =
        person_token!(admin, Map.from_struct(Areas.all(:write)),
          reach: :tickets,
          tickets: [ticket.id]
        )

      result = outcome(fn -> Operator.hold(ticket, token) end)
      refute match?({:error, :not_found}, result)
      refute forbidden?(result)
    end
  end

  describe "never more than the owner" do
    test "a member's token with every area still cannot switch a schedule; an admin's passes the guard",
         ctx do
      %{project: project, admin: admin, member: member} = ctx
      all = Map.from_struct(Areas.all(:write))

      assert {:error, :forbidden} =
               Operator.switch_schedule_on(project, person_token!(member, all), nil, "weekly")

      assert {:error, :forbidden} =
               Operator.switch_schedule_off(project, person_token!(member, all), nil, "weekly")

      for fun <- [&Operator.switch_schedule_on/4, &Operator.switch_schedule_off/4] do
        result = fun.(project, person_token!(admin, all), nil, "weekly")
        refute match?({:error, :forbidden}, result)
        refute forbidden?(result)
      end

      # No area, no switch, even for an admin.
      assert {:error, {:forbidden, {:schedules, :write}}} =
               Operator.switch_schedule_on(
                 project,
                 person_token!(admin, %{schedules: :read}),
                 nil,
                 "weekly"
               )
    end

    test "a project's token never gets manage: no schedule switch, no withdrawal, no registration",
         ctx do
      %{project: project, ticket: ticket} = ctx
      token = project_token!(project, Map.from_struct(Areas.all(:write)))

      assert {:error, :forbidden} = Operator.switch_schedule_on(project, token, nil, "weekly")
      assert {:error, :forbidden} = Operator.switch_schedule_off(project, token, nil, "weekly")
      assert {:error, :forbidden} = Operator.withdraw(ticket, token, "a.png", :all, nil)

      assert {:error, {:forbidden, :register_projects}} =
               Operator.register_project(
                 token,
                 "reg-#{System.unique_integer([:positive])}",
                 "main"
               )
    end

    test "Register projects is a person's token that holds it", ctx do
      %{admin: admin} = ctx
      name = "reg-#{System.unique_integer([:positive])}"

      without = person_token!(admin, %{tickets: :read})

      assert {:error, {:forbidden, :register_projects}} =
               Operator.register_project(without, name, "main")

      with_it = person_token!(admin, %{tickets: :read}, register_projects: true)
      assert {:ok, %{name: ^name}} = Operator.register_project(with_it, name, "main")
      assert Forge.Projects.role(Forge.Projects.by_name(name), admin) == :admin
    end

    test "withdrawing needs Documents write and is the person's rule: the attacher's or an admin's",
         ctx do
      %{project: project, ticket: ticket, admin: admin, member: member} = ctx
      pool = {:ticket, ticket.id}
      other_member = member_fixture(project, :member)

      path = Path.join(tmp_dir("src"), "a")
      File.write!(path, "bytes")
      {:ok, upload} = Attachments.stage(project, member, {:file, path}, "a.png")

      {:ok, _} =
        Attachments.claim(
          pool,
          member,
          %Batch{uploads: [%{id: upload.id, name: "a.png"}]},
          :note,
          :added
        )

      no_area = person_token!(member, %{tickets: :write})

      assert {:error, {:forbidden, {:documents, :write}}} =
               Operator.withdraw(ticket, no_area, "a.png", :all, nil)

      strangers = person_token!(other_member, %{documents: :write})
      assert {:error, :forbidden} = Operator.withdraw(ticket, strangers, "a.png", :all, nil)

      attacher = person_token!(member, %{documents: :write}, name: "ci-reader")
      assert {:ok, [row]} = Operator.withdraw(ticket, attacher, "a.png", :all, "mistake")

      assert row.withdrawn_by == %{
               "kind" => "user",
               "id" => member.id,
               "via" => %{"id" => attacher.id, "name" => "ci-reader"}
             }

      assert row.withdrawn_user_id == member.id

      assert %{actor: %{"via" => %{"name" => "ci-reader"}}} =
               ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "attachment.withdrawn"))

      # An admin's token may withdraw what another attached.
      {:ok, upload} = Attachments.stage(project, member, {:file, path}, "b.png")

      {:ok, _} =
        Attachments.claim(
          pool,
          member,
          %Batch{uploads: [%{id: upload.id, name: "b.png"}]},
          :note,
          :added
        )

      admins = person_token!(admin, %{documents: :write})
      assert {:ok, [_]} = Operator.withdraw(ticket, admins, "b.png", :all, nil)
    end
  end

  describe "who did it" do
    test "an answer through a person's token is the person's, with the token beside", ctx do
      %{ticket: ticket, admin: admin} = ctx

      {:ok, _} =
        Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{
          content:
            "```question\nkey: k\ntext: ok?\noptions: [{label: a, detail: b}]\nblocking: false\nassumption: a\n```\n"
        })

      token = person_token!(admin, %{decisions: :write}, name: "ci-reader")
      assert {:ok, _} = Operator.answer(ticket, token, "k", %{choice: "a"})

      assert [answer] = Repo.all(Forge.Artifacts.Answer)
      assert answer.user_id == admin.id
      assert answer.via_token_id == token.id
      assert is_nil(answer.token_id)

      assert %{actor: %{"kind" => "user", "id" => id, "via" => via}} =
               ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "question.answered"))

      assert id == admin.id
      assert via == %{"id" => token.id, "name" => "ci-reader"}
    end

    test "a person's own answer says nothing of a token", ctx do
      %{ticket: ticket, admin: admin} = ctx

      {:ok, _} =
        Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{
          content:
            "```question\nkey: k\ntext: ok?\noptions: [{label: a, detail: b}]\nblocking: false\nassumption: a\n```\n"
        })

      assert {:ok, _} = Operator.answer(ticket, admin, "k", %{choice: "a"})
      assert [%{via_token_id: nil}] = Repo.all(Forge.Artifacts.Answer)

      assert %{actor: actor} =
               ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "question.answered"))

      refute Map.has_key?(actor, "via")
    end

    test "a document written through a person's token has the person via the token as its author",
         ctx do
      %{ticket: ticket, admin: admin} = ctx
      token = person_token!(admin, %{documents: :write}, name: "ci-reader")

      assert {:ok, _} = Operator.edit(ticket, token, "notes.md", "hello")

      assert %{author: %{"kind" => "user", "id" => id, "via" => %{"name" => "ci-reader"}}} =
               Artifacts.latest(ticket.id, "notes.md")

      assert id == admin.id
    end

    test "a take-over through a person's token holds it as the person via the token", ctx do
      %{ticket: ticket, admin: admin} = ctx
      token = person_token!(admin, %{tickets: :write}, name: "my-pc")

      assert {:ok, _} = Operator.take_over(ticket, token, via: :mcp)

      takeover = Takeover |> Repo.get_by!(ticket_id: ticket.id) |> Repo.preload(:via_token)
      assert takeover.user_id == admin.id
      assert takeover.via_token_id == token.id
      assert is_nil(takeover.token_id)
      assert takeover.via == "mcp"
      assert Takeover.taker(takeover) == {:user, admin.id, {:via, token.id, "my-pc"}}

      assert %{actor: %{"kind" => "user", "via" => %{"name" => "my-pc"}}} =
               ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "ticket.taken_over"))
    end

    test "an act through a person's token with no door named came in by the API", ctx do
      %{ticket: ticket, admin: admin} = ctx
      token = person_token!(admin, %{tickets: :write})
      assert {:ok, _} = Operator.take_over(ticket, token)
      assert %Takeover{via: "api"} = Repo.get_by!(Takeover, ticket_id: ticket.id)
    end

    test "a page key written through a person's token is the person's, with no counter", ctx do
      %{ticket: ticket, admin: admin} = ctx
      {:ok, page} = Pages.ensure({:ticket, ticket.id}, "form")
      token = person_token!(admin, %{pages: :write}, name: "ci-reader")

      assert {:ok, entry} = Operator.write_page(page, token, "a", {:set, 1})
      assert entry.user_id == admin.id
      assert entry.via_token_id == token.id
      assert is_nil(entry.token_id)

      # A project's token still names the counter it expects.
      project_token = project_token!(ctx.project, %{pages: :write})

      assert {:error, :counter_required} =
               Operator.write_page(page, project_token, "b", {:set, 1})

      assert {:ok, %{token_id: id}} =
               Operator.write_page(page, project_token, "b", {:set, 1}, counter: nil)

      assert id == project_token.id
    end

    test "a project's token is still recorded as the API with its name", ctx do
      %{ticket: ticket, project: project} = ctx
      token = project_token!(project, %{tickets: :write})
      assert {:ok, _} = Operator.hold(ticket, token)

      assert %{actor: %{"kind" => "api", "name" => "p"}} =
               ticket.id |> Events.for_ticket() |> Enum.find(&(&1.type == "ticket.held"))
    end
  end
end
