defmodule Forge.GrantsTest do
  @moduledoc """
  A job's access (`docs/design/tokens.md` § A job's access): the request it writes, the grant a
  person lends it, and what ends either. The rules this holds: a request is never cut, a grant is
  one at a time and never past its granter, a grant made while a request is open decides it, and a
  job that is no longer live holds neither. Who may press the button is `Forge.Operator`'s
  (`Forge.AccessOperatorTest`); what the guard makes of a grant is `Forge.Tokens.GuardGrantTest`.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.{Events, Grants, Repo}
  alias Forge.Grants.{Grant, Request}
  alias Forge.Jobs.Job
  alias Forge.Tokens.Areas

  setup do
    project = project_fixture()
    ticket = ticket_fixture(%{project: project})
    admin = member_fixture(project, :admin)
    member = member_fixture(project, :member)
    job = running!(job_fixture(%{ticket: ticket}))
    %{project: project, ticket: ticket, admin: admin, member: member, job: job}
  end

  defp running!(job) do
    job
    |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
    |> Repo.update!()
  end

  defp params(attrs \\ %{}) do
    Map.merge(
      %{reach: :project, projects: [], areas: Areas.build(%{}), git: :none, git_ticket_id: nil},
      attrs
    )
  end

  defp types(ticket), do: ticket.id |> Events.for_ticket() |> Enum.map(& &1.type)

  describe "request/2" do
    test "records what the agent wrote, as written, and says so in an event", ctx do
      assert {:ok, %Request{} = request, nil} =
               Grants.request(ctx.job, %{
                 "reason" => "  I need the sibling's notes.  ",
                 "projects" => ["elsewhere"],
                 "areas" => %{"documents" => "read"},
                 "git" => "reader"
               })

      assert %{
               reason: "I need the sibling's notes.",
               reach: :projects,
               projects: ["elsewhere"],
               git_access: :reader,
               status: :open
             } = request

      assert request.areas == %{"documents" => "read"}
      assert "access.requested" in types(ctx.ticket)
      assert Grants.open_request(ctx.job).id == request.id
    end

    test "asking again replaces the open request, and there is one open", ctx do
      {:ok, first, nil} = Grants.request(ctx.job, %{"reason" => "one"})
      {:ok, second, replaced} = Grants.request(ctx.job, %{"reason" => "two"})

      assert replaced.id == first.id
      assert Repo.get!(Request, first.id).status == :replaced
      assert Grants.open_request(ctx.job).id == second.id
    end

    test "a reason is required and is never cut to fit", ctx do
      for reason <- [nil, "", "   ", 7] do
        assert {:error, {:bad_request, _words}} = Grants.request(ctx.job, %{"reason" => reason})
      end

      long = String.duplicate("x", Grants.limits().reason + 1)
      assert {:error, {:bad_request, words}} = Grants.request(ctx.job, %{"reason" => long})
      assert words =~ "#{Grants.limits().reason}"

      exact = String.duplicate("x", Grants.limits().reason)
      assert {:ok, %Request{reason: ^exact}, nil} = Grants.request(ctx.job, %{"reason" => exact})
      refute Enum.any?(types(ctx.ticket), &(&1 == "access.refused"))
    end

    test "names, areas and levels outside what the form offers are refused, not dropped", ctx do
      bad = [
        %{"projects" => String.duplicate("p", 101) |> List.wrap()},
        %{"projects" => Enum.map(1..21, &"p#{&1}")},
        %{"tickets" => Enum.map(1..51, &"p##{&1}")},
        %{"areas" => %{"nothing" => "read"}},
        %{"areas" => %{"tickets" => "all"}},
        %{"areas" => %{"decisions" => "read"}},
        %{"git" => "root"},
        %{"reach" => "galaxy"},
        %{"reach" => "projects"},
        %{"reach" => "tickets"}
      ]

      for extra <- bad do
        assert {:error, {:bad_request, _}} =
                 Grants.request(ctx.job, Map.put(extra, "reason", "why")),
               inspect(extra)
      end

      assert Grants.open_request(ctx.job) == nil
    end

    test "a job that is not live holds no request: pending, finished, a command", ctx do
      pending = job_fixture(%{ticket: ctx.ticket, attempt: 2})
      assert {:error, :not_live} = Grants.request(pending, %{"reason" => "x"})

      finished =
        ctx.job
        |> Job.progress_changeset(%{status: :finished, outcome: :converged})
        |> Repo.update!()

      assert {:error, :not_live} = Grants.request(finished, %{"reason" => "x"})

      command = job_fixture(%{ticket: ctx.ticket, kind: :command, attempt: 3})
      refute Grants.live?(command)
    end
  end

  describe "grant/4" do
    test "an unasked grant is in force, says who and how, and is an event", ctx do
      areas = Areas.build(%{documents: :write})

      assert {:ok, %Grant{} = grant, nil, nil} =
               Grants.grant(ctx.job, ctx.member, params(%{areas: areas}))

      assert %{how: :unasked, granter_id: granter, reach: :project, git_access: :none} = grant
      assert granter == ctx.member.id
      assert grant.areas.documents == :write
      assert Grants.in_force(ctx.job).id == grant.id
      assert "access.granted" in types(ctx.ticket)
    end

    test "a grant made while a request is open decides it: as asked, or changed", ctx do
      {:ok, request, nil} =
        Grants.request(ctx.job, %{"reason" => "write docs", "areas" => %{"documents" => "write"}})

      as_asked = params(%{areas: Areas.build(%{documents: :write})})
      assert {:ok, %{how: :as_asked}, decided, nil} = Grants.grant(ctx.job, ctx.member, as_asked)
      assert decided.id == request.id and decided.status == :granted
      assert decided.decided_by_id == ctx.member.id
      assert Grants.open_request(ctx.job) == nil

      {:ok, _again, nil} =
        Grants.request(ctx.job, %{"reason" => "again", "areas" => %{"documents" => "write"}})

      narrower = params(%{areas: Areas.build(%{documents: :read})})

      assert {:ok, %{how: :changed}, %{status: :granted}, %Grant{}} =
               Grants.grant(ctx.job, ctx.member, narrower)
    end

    test "a grant replaces the one in force, which ends as replaced; one is in force", ctx do
      {:ok, first, nil, nil} = Grants.grant(ctx.job, ctx.member, params())

      {:ok, second, nil, replaced} =
        Grants.grant(ctx.job, ctx.admin, params(%{areas: Areas.build(%{tickets: :write})}))

      assert replaced.id == first.id
      assert %{end_reason: :replaced, ended_by_id: ended_by} = Repo.get!(Grant, first.id)
      assert ended_by == ctx.admin.id
      assert Grants.in_force(ctx.job).id == second.id
      assert Repo.aggregate(from(g in Grant, where: is_nil(g.ended_at)), :count) == 1
    end

    test "the sheet's request must still be open: a second grant of it grants once", ctx do
      {:ok, request, nil} = Grants.request(ctx.job, %{"reason" => "x"})

      assert {:ok, _grant, _request, nil} =
               Grants.grant(ctx.job, ctx.member, params(), request_id: request.id)

      assert {:error, :decided} =
               Grants.grant(ctx.job, ctx.admin, params(), request_id: request.id)

      assert Repo.aggregate(Grant, :count) == 1
    end

    test "a sheet opened on a request the job has since replaced decides nothing", ctx do
      {:ok, old, nil} = Grants.request(ctx.job, %{"reason" => "first"})
      {:ok, newer, %{id: replaced_id}} = Grants.request(ctx.job, %{"reason" => "second"})
      assert replaced_id == old.id

      assert {:error, :decided} = Grants.grant(ctx.job, ctx.member, params(), request_id: old.id)
      assert {:error, :decided} = Grants.refuse(ctx.job, ctx.member, old.id, nil)
      assert Grants.open_request(ctx.job).id == newer.id
      assert Repo.aggregate(Grant, :count) == 0
    end

    test "a person grants no more than themselves: another's project, admin without being one",
         ctx do
      other = project_fixture()

      assert {:error, {:not_grantable, [_ | _]}} =
               Grants.grant(
                 ctx.job,
                 ctx.member,
                 params(%{reach: :projects, projects: [other.id]})
               )

      assert {:error, {:not_grantable, [words]}} =
               Grants.grant(ctx.job, ctx.member, params(%{git: :admin}))

      assert words =~ "admin"

      assert {:ok, %{git_access: :admin}, nil, nil} =
               Grants.grant(ctx.job, ctx.admin, params(%{git: :admin}))

      assert Repo.aggregate(Grant, :count) == 1
    end

    # A person in another project only: the job's own project is not theirs to lend.
    test "the job's own project is lent only by a person who is in it", ctx do
      elsewhere = member_fixture(project_fixture(), :admin)

      assert {:error, {:not_grantable, [words]}} = Grants.grant(ctx.job, elsewhere, params())
      assert words =~ "you are not in it"
      assert Grants.in_force(ctx.job) == nil
      assert {:ok, _grant, nil, nil} = Grants.grant(ctx.job, ctx.member, params())
    end

    test "a branch grant names a ticket of a project it reaches", ctx do
      stranger_ticket = ticket_fixture()

      for id <- [nil, stranger_ticket.id] do
        assert {:error, {:not_grantable, [_]}} =
                 Grants.grant(ctx.job, ctx.member, params(%{git: :branch, git_ticket_id: id}))
      end

      assert {:ok, %{git_ticket_id: id}, nil, nil} =
               Grants.grant(
                 ctx.job,
                 ctx.member,
                 params(%{git: :branch, git_ticket_id: ctx.ticket.id})
               )

      assert id == ctx.ticket.id
    end

    test "projects are the ones the granter is in, and every project is theirs only", ctx do
      mine = project_fixture()
      join!(mine, ctx.member, :member)

      assert {:ok, grant, nil, nil} =
               Grants.grant(
                 ctx.job,
                 ctx.member,
                 params(%{reach: :projects, projects: [mine.id]})
               )

      assert [%{id: id}] = Grants.projects(Grants.in_force(ctx.job))
      assert id == mine.id and grant.reach == :projects

      assert {:error, {:not_grantable, _}} =
               Grants.grant(ctx.job, ctx.member, params(%{reach: :projects, projects: []}))

      assert {:ok, %{reach: :every_project}, nil, _} =
               Grants.grant(ctx.job, ctx.member, params(%{reach: :every_project}))
    end

    test "nobody grants to a job that is not live, or as an account that is not active", ctx do
      pending = job_fixture(%{ticket: ctx.ticket, attempt: 2})
      assert {:error, :not_live} = Grants.grant(pending, ctx.member, params())

      suspended =
        ctx.member
        |> Ecto.Changeset.change(suspended_at: DateTime.utc_now(:second))
        |> Repo.update!()

      assert {:error, {:not_grantable, [words]}} = Grants.grant(ctx.job, suspended, params())
      assert words =~ "not active"
      assert Grants.in_force(ctx.job) == nil
    end

    test "no event, row or word of a grant carries a secret", ctx do
      {:ok, _grant, nil, nil} = Grants.grant(ctx.job, ctx.member, params())

      dump =
        (Events.for_ticket(ctx.ticket.id) |> inspect()) <>
          inspect(Repo.all(Grant)) <> inspect(Repo.all(Request))

      refute dump =~ "token_hash"
      refute dump =~ "secret"
    end
  end

  describe "refuse/4" do
    test "decides the request with a comment, and the job holds what it held", ctx do
      {:ok, before, nil, nil} = Grants.grant(ctx.job, ctx.admin, params())
      {:ok, request, nil} = Grants.request(ctx.job, %{"reason" => "more"})

      assert {:ok, %Request{status: :refused, comment: "not this"}} =
               Grants.refuse(ctx.job, ctx.member, request.id, "  not this  ")

      assert Grants.open_request(ctx.job) == nil
      assert Grants.in_force(ctx.job).id == before.id
      assert "access.refused" in types(ctx.ticket)
    end

    test "a request decided already, or one that is not the open one, is refused", ctx do
      {:ok, request, nil} = Grants.request(ctx.job, %{"reason" => "more"})
      {:ok, _} = Grants.refuse(ctx.job, ctx.member, request.id, nil)

      assert {:error, :decided} = Grants.refuse(ctx.job, ctx.admin, request.id, nil)
      assert {:error, :decided} = Grants.refuse(ctx.job, ctx.admin, Ecto.UUID.generate(), nil)
    end

    test "a comment over the limit is refused and never cut", ctx do
      {:ok, request, nil} = Grants.request(ctx.job, %{"reason" => "more"})
      long = String.duplicate("c", Grants.limits().comment + 1)

      assert {:error, {:bad_request, _}} = Grants.refuse(ctx.job, ctx.member, request.id, long)
      assert Grants.open_request(ctx.job).id == request.id
    end
  end

  describe "withdraw/2 and the end of a job" do
    test "a withdrawal ends the grant at once, once", ctx do
      {:ok, grant, nil, nil} = Grants.grant(ctx.job, ctx.member, params())

      assert {:ok, %Grant{id: id}} = Grants.withdraw(ctx.job, ctx.admin)
      assert id == grant.id
      assert %{end_reason: :withdrawn, ended_by_id: by} = Repo.get!(Grant, grant.id)
      assert by == ctx.admin.id
      assert Grants.in_force(ctx.job) == nil
      assert {:error, :not_found} = Grants.withdraw(ctx.job, ctx.admin)
      assert "access.withdrawn" in types(ctx.ticket)
    end

    # A button drawn for one grant ends that one: if another person has replaced it meanwhile, the
    # press ends nothing rather than the replacement.
    test "a withdrawal of a grant that was replaced ends nothing", ctx do
      {:ok, old, nil, nil} = Grants.grant(ctx.job, ctx.member, params())
      {:ok, newer, nil, %{id: replaced}} = Grants.grant(ctx.job, ctx.admin, params())
      assert replaced == old.id

      assert {:error, :not_found} = Grants.withdraw(ctx.job, ctx.admin, old.id)
      assert Grants.in_force(ctx.job).id == newer.id

      assert {:ok, %Grant{id: id}} = Grants.withdraw(ctx.job, ctx.admin, newer.id)
      assert id == newer.id
      assert Grants.in_force(ctx.job) == nil
    end

    # **The rule this holds: liveness is read from the job**, so no path that ends a job has to
    # remember to end its grant. Mutate `live?/1` to ignore `:finished` and this fails.
    test "a grant and a request end with the job without anything writing them", ctx do
      {:ok, _grant, nil, nil} = Grants.grant(ctx.job, ctx.member, params())
      {:ok, _request, nil} = Grants.request(ctx.job, %{"reason" => "more"})

      finished =
        ctx.job
        |> Job.progress_changeset(%{status: :finished, outcome: :converged})
        |> Repo.update!()

      assert Grants.in_force(finished) == nil
      assert Grants.open_request(finished) == nil
      assert Repo.aggregate(from(g in Grant, where: is_nil(g.ended_at)), :count) == 1
    end

    test "closing a job's request in a multi marks it replaced, and only an open one", ctx do
      {:ok, request, nil} = Grants.request(ctx.job, %{"reason" => "more"})

      assert {:ok, %{closed: 1}} =
               Ecto.Multi.new() |> Grants.close_request(:closed, ctx.job.id) |> Repo.transaction()

      assert Repo.get!(Request, request.id).status == :replaced

      assert {:ok, %{closed: 0}} =
               Ecto.Multi.new() |> Grants.close_request(:closed, ctx.job.id) |> Repo.transaction()
    end
  end

  describe "visible_job/3" do
    test "is the agent job or conversation of a project the person is in, and nothing else",
         ctx do
      assert %Job{id: id} = Grants.visible_job(ctx.job.id, ctx.member)
      assert id == ctx.job.id

      outsider = Forge.AccountsFixtures.user_fixture()
      assert Grants.visible_job(ctx.job.id, outsider) == nil
      assert Grants.visible_job(Ecto.UUID.generate(), ctx.member) == nil
      assert Grants.visible_job("not-a-uuid", ctx.member) == nil
      assert Grants.visible_job(nil, ctx.member) == nil

      command = job_fixture(%{ticket: ctx.ticket, kind: :command, attempt: 4})
      assert Grants.visible_job(command.id, ctx.member) == nil
    end

    # So that a person who has left the project can still end what they lent
    # (`Operator.withdraw_access/2`).
    test "is also the job of the person whose grant is in force, to withdraw it, and only while it is",
         ctx do
      outsider = Forge.AccountsFixtures.user_fixture()
      {:ok, _grant, nil, nil} = Grants.grant(ctx.job, ctx.member, params())

      Repo.delete_all(
        from m in Forge.Projects.Member,
          where: m.project_id == ^ctx.project.id and m.user_id == ^ctx.member.id
      )

      # **For the press that withdraws, and no other**: a former member who opened the grant sheet
      # through the same widening would read what the job asked and for which project.
      assert Grants.visible_job(ctx.job.id, ctx.member) == nil
      assert %Job{} = Grants.visible_job(ctx.job.id, ctx.member, withdrawing: true)
      assert Grants.visible_job(ctx.job.id, outsider, withdrawing: true) == nil

      {:ok, _ended} = Grants.withdraw(ctx.job, ctx.admin)
      assert Grants.visible_job(ctx.job.id, ctx.member, withdrawing: true) == nil
    end
  end

  describe "as_asked?/2" do
    test "a request for tickets is never granted as asked: the sheet offers projects only", ctx do
      {:ok, request, nil} =
        Grants.request(ctx.job, %{"reason" => "x", "tickets" => ["#{ctx.project.name}#1"]})

      refute Grants.as_asked?(request, params())
    end
  end
end
