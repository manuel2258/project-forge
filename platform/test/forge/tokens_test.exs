defmodule Forge.TokensTest do
  @moduledoc """
  The one kind of token below the web layer (`docs/design/tokens.md`): what may be issued, who it
  is, what each door authenticates, what a person may see and revoke of theirs, and who a token's
  acts are written as. The guard's own rules (areas and reach) are `Forge.TokenGuardTest`'s.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Access, Accounts, Actor, Events, Operator, Proposals, Repo, Tickets}
  alias Forge.Accounts.Scope
  alias Forge.Git.{Token, Tokens}
  alias Forge.Tokens.Areas

  defp project! do
    {:ok, project} =
      register_owned!(%{
        name: "pt-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    project
  end

  defp issue!(project, opts \\ []) do
    {:ok, secret, token} =
      Tokens.issue(project, Keyword.merge([name: "ci", git: :reader, api: :read], opts))

    {secret, token}
  end

  # A person's token: `user` is a member of each of `projects`.
  defp person!(user, opts \\ []) do
    {:ok, secret, token} =
      Tokens.issue(user, Keyword.merge([name: "mine", git: :reader, api: :read], opts))

    {secret, token}
  end

  defp expire!(token),
    do:
      Repo.update!(
        Ecto.Changeset.change(token, expires_at: DateTime.add(DateTime.utc_now(:second), -5))
      )

  describe "what may be issued" do
    test "a hand-minted token needs a name of at most sixty characters" do
      project = project!()

      assert {:error, cs} = Tokens.issue(project, git: :reader)
      assert %{name: _} = Map.new(cs.errors)

      assert {:error, cs} = Tokens.issue(project, name: String.duplicate("n", 61), git: :reader)
      assert %{name: _} = Map.new(cs.errors)

      assert {:ok, _secret, _token} =
               Tokens.issue(project, name: String.duplicate("n", 60), git: :reader)
    end

    test "a token that allows nothing is refused with a reason, the baseline not counting" do
      assert {:error, cs} = Tokens.issue(project!(), name: "x", git: :none, api: :none)
      assert {"allows nothing: choose an area, git access or both", _} = cs.errors[:git_access]

      assert {:error, cs} = Tokens.issue(user_fixture(), name: "x", git: :none)
      assert cs.errors[:git_access]

      assert {:ok, _secret, _token} =
               Tokens.issue(user_fixture(), name: "x", git: :none, areas: %{pages: :read})
    end

    test "minutes are a job's: a person's token cannot be longer, or shorter, than days allow" do
      project = project!()
      year = 365 * 24 * 60

      assert {:ok, _secret, token} =
               Tokens.issue(project, name: "x", git: :reader, ttl_minutes: year)

      assert_in_delta DateTime.diff(token.expires_at, DateTime.utc_now()), year * 60, 5

      for minutes <- [year + 1, 100_000_000, 0, -5] do
        assert {:error, {:bad_days, 365}} =
                 Tokens.issue(project, name: "x", git: :reader, ttl_minutes: minutes)
      end

      assert {:error, {:bad_days, 365}} =
               Tokens.issue(project, name: "x", git: :reader, ttl_minutes: 5, days: 5)

      # A job's is the engine's and is not held to a year.
      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      assert {:ok, _secret, _token} =
               Tokens.issue(project, job_id: job.id, git: :reader, ttl_minutes: year + 60)
    end

    test "the lifetime is days, from one to a year, or never, for either owner" do
      project = project!()
      user = user_fixture()

      for owner <- [project, user] do
        issue = &Tokens.issue(owner, name: "x", git: :reader, days: &1)

        assert {:error, {:bad_days, 365}} = issue.(0)
        assert {:error, {:bad_days, 365}} = issue.(366)
        assert {:error, {:bad_days, 365}} = issue.(-1)
        assert {:ok, _secret, t1} = issue.(1)
        assert {:ok, _secret, t365} = issue.(365)
        assert {:ok, secret, never} = issue.(:never)

        assert_in_delta DateTime.diff(t1.expires_at, DateTime.utc_now()), 86_400, 5
        assert_in_delta DateTime.diff(t365.expires_at, DateTime.utc_now()), 365 * 86_400, 5
        assert never.expires_at == nil
        assert Tokens.live?(never, DateTime.add(DateTime.utc_now(), 3650 * 86_400))
        assert {:ok, _token} = Tokens.authenticate(secret, :api)
      end
    end

    test "a ticket token is issued read git or none, never more, for a person or a project" do
      project = project!()
      user = member_fixture(project, :admin)
      one = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})

      for git <- [:developer, :admin, :branch], owner <- [user, project] do
        assert {:error, %Ecto.Changeset{errors: errors}} =
                 Tokens.issue(owner,
                   name: "agent",
                   reach: :tickets,
                   tickets: [one.id],
                   git: git,
                   ref: "refs/heads/ticket/1"
                 )

        assert Keyword.has_key?(errors, :git_access), "#{git}"
      end

      assert {:ok, _secret, _token} =
               Tokens.issue(user, name: "agent", reach: :tickets, tickets: [one.id], git: :reader)
    end

    test "only a branch token names a ref, and a branch token must" do
      project = project!()
      assert {:error, cs} = Tokens.issue(project, name: "x", git: :branch)
      assert cs.errors[:ref]

      assert {:error, cs} =
               Tokens.issue(project, name: "x", git: :developer, ref: "refs/heads/ticket/1")

      assert cs.errors[:ref]
    end

    test "a job's token is a reader or one branch, and never opens the API" do
      project = project!()
      ticket = ticket_fixture(%{project: project})
      job = job_fixture(%{ticket: ticket})

      for git <- [:developer, :admin, :none] do
        assert {:error, cs} = Tokens.issue(project, job_id: job.id, git: git)
        assert cs.errors[:git_access]
      end

      assert {:error, cs} = Tokens.issue(project, job_id: job.id, git: :reader, api: :write)
      assert cs.errors[:areas]
      assert {:ok, _secret, _token} = Tokens.issue(project, job_id: job.id, git: :reader)
    end

    test "a job's token is issued reader or branch, with no area and an expiry" do
      project = project!()
      ticket = ticket_fixture(%{project: project})
      agent = job_fixture(%{ticket: ticket})
      {:ok, secret, token} = Tokens.issue_for_job(agent, ticket, project)
      assert %{git_access: :branch, owner_id: nil} = token
      assert Areas.empty?(token.areas)
      assert token.expires_at

      # A job's token opens the API and MCP now, as a reader of its own project (`docs/design/tokens.md`
      # § A job's access): the areas of its row stay empty and are not what is read.
      assert {:ok, %{id: id}} = Tokens.authenticate(secret, :api)
      assert id == token.id
    end

    test "a person's token names only projects the person is a member of" do
      user = user_fixture()
      mine = project!()
      other = project!()
      join!(mine, user, :member)

      assert {:error, :project_not_yours} =
               Tokens.issue(user, name: "x", git: :reader, reach: :projects, projects: [other.id])

      assert {:error, :project_not_yours} =
               Tokens.issue(user,
                 name: "x",
                 git: :reader,
                 reach: :projects,
                 projects: [mine.id, other.id]
               )

      assert {:error, :no_chosen_projects} =
               Tokens.issue(user, name: "x", git: :reader, reach: :projects, projects: [])

      assert {:ok, _secret, token} =
               Tokens.issue(user, name: "x", git: :reader, reach: :projects, projects: [mine.id])

      assert token.reach == :projects

      assert [mine.id] ==
               Enum.map(
                 Tokens.list(user) |> hd() |> Map.fetch!(:chosen_projects),
                 & &1.project_id
               )
    end

    test "Register projects is only for a person's token that reaches every project" do
      user = user_fixture()
      mine = project!()
      join!(mine, user, :member)

      assert {:ok, _secret, token} =
               Tokens.issue(user, name: "x", git: :none, register_projects: true)

      assert token.register_projects

      assert {:error, cs} =
               Tokens.issue(user,
                 name: "x",
                 git: :reader,
                 reach: :projects,
                 projects: [mine.id],
                 register_projects: true
               )

      assert cs.errors[:register_projects]
    end

    test "an owner's reach fits the owner" do
      project = project!()
      user = user_fixture()

      assert {:error, cs} = Tokens.issue(project, name: "x", git: :reader, reach: :every_project)
      assert cs.errors[:reach]
      assert {:error, cs} = Tokens.issue(user, name: "x", git: :reader, reach: :project)
      assert cs.errors[:reach]
    end

    test "ticket reach is bounded to the owner's projects" do
      user = user_fixture()
      mine = project!()
      other = project!()
      join!(mine, user, :member)
      theirs = ticket_fixture(%{project: other})
      ours = ticket_fixture(%{project: mine})

      assert {:error, :ticket_not_yours} =
               Tokens.issue(user, name: "x", git: :reader, reach: :tickets, tickets: [theirs.id])

      assert {:error, :ticket_not_yours} =
               Tokens.issue(user,
                 name: "x",
                 git: :reader,
                 reach: :tickets,
                 tickets: [ours.id, theirs.id]
               )

      assert {:ok, _secret, token} =
               Tokens.issue(user, name: "x", git: :reader, reach: :tickets, tickets: [ours.id])

      assert Forge.Tokens.Guard.chosen_ticket_ids(token) == [ours.id]

      # A project's own ticket token names its own tickets and nobody else's.
      assert {:error, :ticket_not_yours} =
               Tokens.issue(mine, name: "x", git: :reader, reach: :tickets, tickets: [theirs.id])

      assert {:ok, _secret, _token} =
               Tokens.issue(mine, name: "x", git: :reader, reach: :tickets, tickets: [ours.id])
    end
  end

  describe "authenticate/2" do
    test "an unknown, expired, revoked, command job's or suspended-owner secret is the same :error" do
      project = project!()
      user = member_fixture(project, :member)

      {unknown, _row} = {Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false), nil}
      {expired, expired_row} = person!(user)
      {revoked, revoked_row} = person!(user)
      suspended_user = member_fixture(project, :member)
      {suspended, _row} = person!(suspended_user)
      {garbage, _row} = {"not base64 !!", nil}
      {:ok, _} = Tokens.revoke(revoked_row.id)
      expire!(expired_row)

      # A command has no MCP and no door but git: its token is refused at both of these.
      job = job_fixture(%{ticket: ticket_fixture(%{project: project}), kind: :command})
      {:ok, jobs, _row} = Tokens.issue(project, job_id: job.id, git: :reader)

      Repo.update!(Ecto.Changeset.change(suspended_user, suspended_at: DateTime.utc_now(:second)))

      for secret <- [unknown, expired, revoked, jobs, suspended, garbage, nil],
          door <- [:api, :mcp] do
        assert :error == Tokens.authenticate(secret, door), "#{inspect(secret)} at #{door}"
      end
    end

    test "a live token authenticates at both doors, with its owner and what it names loaded" do
      project = project!()
      user = member_fixture(project, :member)

      {secret, row} =
        person!(user, reach: :projects, projects: [project.id], api: :write)

      for door <- [:api, :mcp] do
        assert {:ok, token} = Tokens.authenticate(secret, door)
        assert token.id == row.id
        assert token.owner.id == user.id
        assert [%{project_id: project_id}] = token.chosen_projects
        assert project_id == project.id
      end

      {project_secret, _row} = issue!(project, api: :write)
      assert {:ok, %{owner_id: nil}} = Tokens.authenticate(project_secret, :api)
    end

    test "an account that is not approved has no token that works" do
      user = user_fixture()
      {secret, _row} = person!(user)
      assert {:ok, _token} = Tokens.authenticate(secret, :api)

      Repo.update!(Ecto.Changeset.change(user, approved_at: nil))
      assert :error = Tokens.authenticate(secret, :api)
    end
  end

  describe "list/1, revoke and who may see what" do
    test "a person's list is their own tokens, never a project's, and a project's never theirs" do
      project = project!()
      user = member_fixture(project, :admin)
      stranger = user_fixture()
      {_, mine} = person!(user, name: "mine")
      {_, theirs} = person!(stranger, name: "theirs")
      {_, projects} = issue!(project, name: "project's")

      assert [mine.id] == Enum.map(Tokens.list(user), & &1.id)
      assert [theirs.id] == Enum.map(Tokens.list(stranger), & &1.id)
      assert [projects.id] == Enum.map(Tokens.list(project), & &1.id)
    end

    test "revoking is among the person's own: another's id is not found and nothing is revoked" do
      user = user_fixture()
      stranger = user_fixture()
      {_, mine} = person!(user)
      {_, theirs} = person!(stranger)

      assert {:error, :not_found} = Operator.revoke_own_token(user, theirs.id)
      assert Repo.get!(Token, theirs.id).revoked_at == nil

      assert {:ok, revoked} = Operator.revoke_own_token(user, mine.id)
      assert revoked.revoked_at
      # The row stays: it is the author of what it wrote.
      assert Repo.get!(Token, mine.id)
      assert [%{revoked_at: %DateTime{}}] = Tokens.list(user)
    end

    test "a project's token is not a person's to revoke, and a project admin's revoke is the project's" do
      project = project!()
      admin = member_fixture(project, :admin)
      {_, pt} = issue!(project)
      {_, mine} = person!(admin)

      assert {:error, :not_found} = Operator.revoke_own_token(admin, pt.id)
      assert {:error, :not_found} = Operator.revoke_token(project, admin, mine.id)
      assert Repo.get!(Token, pt.id).revoked_at == nil
      assert Repo.get!(Token, mine.id).revoked_at == nil
    end

    test "revoke refuses a job's token" do
      project = project!()
      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})
      {:ok, _secret, row} = Tokens.issue(project, job_id: job.id, git: :reader)
      assert {:error, :held_by_job} = Tokens.revoke(row.id)
      assert [] = Tokens.list(project)
    end

    test "issuing your own records the issuer and logs areas, reach and expiry, never the secret" do
      user = user_fixture()
      mine = project!()
      join!(mine, user, :member)

      assert {:ok, secret, token} =
               Operator.issue_own_token(user,
                 name: "ci-reader",
                 git: :reader,
                 areas: %{documents: :read, tickets: :write},
                 reach: :projects,
                 projects: [mine.id],
                 days: 30,
                 job_id: Ecto.UUID.generate()
               )

      assert token.issued_by_id == user.id
      assert token.owner_id == user.id
      assert is_nil(token.job_id)

      [issued] =
        Repo.all(
          from e in Events.Event,
            where: e.type == "token.issued" and fragment("?->>'id'", e.actor) == ^user.id
        )

      assert issued.payload["token_id"] == token.id

      assert %{
               "name" => "ci-reader",
               "reach" => "projects",
               "git" => "reader",
               "areas" => %{"documents" => "read", "tickets" => "write", "pages" => "none"},
               "projects" => [project_id]
             } = issued.payload

      assert project_id == mine.id
      assert issued.payload["expires_at"]
      refute inspect(issued) =~ secret

      assert {:ok, _} = Operator.revoke_own_token(user, token.id)
      assert Repo.exists?(from e in Events.Event, where: e.type == "token.revoked")
    end

    test "a person who is not active issues none" do
      user = user_fixture()
      user = Repo.update!(Ecto.Changeset.change(user, suspended_at: DateTime.utc_now(:second)))
      assert {:error, :forbidden} = Operator.issue_own_token(user, name: "x", git: :reader)
    end
  end

  describe "a password change" do
    test "revokes every token the person owns, keeps the rows, and leaves other people's" do
      user = user_fixture()
      stranger = user_fixture()
      {mine, row} = person!(user)
      {theirs, _row} = person!(stranger)

      assert {:ok, _} = Accounts.update_user_password(user, %{password: "new valid password"})

      assert :error = Tokens.authenticate(mine, :api)
      assert %{revoked_at: %DateTime{}} = Repo.get!(Token, row.id)
      assert {:ok, _token} = Tokens.authenticate(theirs, :api)
    end
  end

  describe "allowed_refs/2" do
    test "branch, developer and admin each reach exactly their own" do
      project = project!()
      open = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      stuck = ticket_fixture(%{project: project, number: 2, branch: "ticket/2"})
      done = ticket_fixture(%{project: project, number: 3, branch: "ticket/3"})
      cancelled = ticket_fixture(%{project: project, number: 4, branch: "ticket/4"})
      Repo.update!(Ecto.Changeset.change(stuck, status: :stuck))
      Repo.update!(Ecto.Changeset.change(done, status: :done))
      Repo.update!(Ecto.Changeset.change(cancelled, status: :cancelled))

      {_, reader} = issue!(project, git: :reader)
      {_, none} = issue!(project, git: :none)
      {_, branch} = issue!(project, git: :branch, ref: "refs/heads/ticket/3")
      {_, developer} = issue!(project, git: :developer)
      {_, admin} = issue!(project, git: :admin)

      assert Tokens.allowed_refs(reader, project) == []
      assert Tokens.allowed_refs(none, project) == []
      assert Tokens.allowed_refs(branch, project) == ["refs/heads/ticket/3"]

      assert Tokens.allowed_refs(developer, project) == [
               "refs/heads/ticket/1",
               "refs/heads/ticket/2"
             ]

      assert Tokens.allowed_refs(admin, project) ==
               ["refs/heads/ticket/1", "refs/heads/ticket/2", "refs/heads/main"]

      assert open.status == :active
    end

    test "another project's tickets are not in the list" do
      project = project!()
      ticket_fixture(%{project: project_fixture(), number: 1, branch: "ticket/1"})
      {_, developer} = issue!(project, git: :developer)
      assert Tokens.allowed_refs(developer, project) == []
    end

    test "a person's admin may move the default branch only where they are a project admin" do
      user = user_fixture()
      admin_of = project!()
      member_of = project!()
      join!(admin_of, user, :admin)
      join!(member_of, user, :member)
      ticket_fixture(%{project: admin_of, number: 1, branch: "ticket/1"})
      ticket_fixture(%{project: member_of, number: 1, branch: "ticket/1"})

      {_, token} = person!(user, git: :admin, name: "all")

      assert Tokens.allowed_refs(token, admin_of) == ["refs/heads/ticket/1", "refs/heads/main"]
      assert Tokens.allowed_refs(token, member_of) == ["refs/heads/ticket/1"]
    end

    test "a person's one-branch token is a reader in every other project" do
      user = user_fixture()
      here = project!()
      there = project!()
      join!(here, user, :member)
      join!(there, user, :member)
      ticket = ticket_fixture(%{project: here, number: 5, branch: "ticket/5"})

      {_, token} =
        person!(user, git: :branch, ref: "refs/heads/ticket/5", ticket_id: ticket.id)

      assert Tokens.allowed_refs(token, here) == ["refs/heads/ticket/5"]
      assert Tokens.allowed_refs(token, there) == []
    end

    test "a ticket token never writes: its git is read-only, and a row past the changeset is capped" do
      project = project!()
      user = member_fixture(project, :admin)
      one = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})

      {_, token} = person!(user, git: :reader, reach: :tickets, tickets: [one.id])
      assert Tokens.allowed_refs(token, project) == []

      # What `Forge.Git.Token`'s changeset refuses to issue, forced into a struct: the guard caps it.
      for git <- [:developer, :admin, :branch] do
        forced = %{token | git_access: git, ref: "refs/heads/ticket/1"}
        assert Forge.Tokens.Guard.git_access(forced, project) == :reader, "#{git}"
        assert Tokens.allowed_refs(forced, project) == [], "#{git}"
      end

      assert Forge.Tokens.Guard.git_access(%{token | git_access: :none}, project) == :none
    end
  end

  describe "the doors" do
    test "a git-only token and an area-only token both authenticate; only git clones" do
      project = project!()
      {api_only, _} = issue!(project, git: :none, api: :read)
      {git_only, _} = issue!(project, git: :reader, api: :none)

      assert :error = Tokens.authorise(api_only, project, :read)
      assert {:ok, _} = Tokens.authenticate(api_only, :api)
      assert {:ok, _} = Tokens.authorise(git_only, project, :read)
      # The baseline is every token's: who it is, the projects it reaches.
      assert {:ok, _} = Tokens.authenticate(git_only, :api)
    end

    test "a reader may not write, a developer may" do
      project = project!()
      {reader, _} = issue!(project, git: :reader)
      {developer, _} = issue!(project, git: :developer)

      assert :error = Tokens.authorise(reader, project, :write)
      assert {:ok, _} = Tokens.authorise(developer, project, :write)
    end

    test "revoked and expired are refused at every door" do
      project = project!()
      {revoked, row} = issue!(project, git: :reader, api: :read)
      {expired, expired_row} = issue!(project, git: :reader, api: :read)
      {:ok, _} = Tokens.revoke(row.id)
      expire!(expired_row)

      for secret <- [revoked, expired] do
        assert :error = Tokens.authorise(secret, project, :read)
        assert :error = Tokens.authenticate(secret, :api)
        assert :error = Tokens.authenticate(secret, :mcp)
      end
    end

    test "a token for one project is nothing at another's git" do
      {secret, _} = issue!(project!(), git: :reader)
      assert :error = Tokens.authorise(secret, project!(), :read)
    end

    test "a person's token is git only in projects they are in now, and only while active" do
      user = user_fixture()
      here = project!()
      left = project!()
      join!(here, user, :member)
      join!(left, user, :member)
      {secret, _} = person!(user, git: :reader)

      assert {:ok, _} = Tokens.authorise(secret, here, :read)
      assert {:ok, _} = Tokens.authorise(secret, left, :read)

      Repo.delete_all(
        from m in Forge.Projects.Member, where: m.project_id == ^left.id and m.user_id == ^user.id
      )

      assert {:ok, _} = Tokens.authorise(secret, here, :read)
      assert :error = Tokens.authorise(secret, left, :read)

      Repo.update!(Ecto.Changeset.change(user, suspended_at: DateTime.utc_now(:second)))
      assert :error = Tokens.authorise(secret, here, :read)
    end
  end

  describe "sweep/0" do
    test "deletes a job's long-expired token and keeps a person's, which is an audit record" do
      project = project!()
      ticket = ticket_fixture(%{project: project})
      job = job_fixture(%{ticket: ticket})
      {:ok, _secret, jobs} = Tokens.issue(project, job_id: job.id, git: :reader)
      {_, mine} = issue!(project)
      old = DateTime.add(DateTime.utc_now(:second), -3 * 86_400)
      for t <- [jobs, mine], do: Repo.update!(Ecto.Changeset.change(t, expires_at: old))

      assert Tokens.sweep() >= 1
      refute Repo.get(Token, jobs.id)
      assert Repo.get(Token, mine.id)
    end

    test "never deletes a token that never expires" do
      {_, never} = issue!(project!(), days: :never)
      Tokens.sweep()
      assert Repo.get(Token, never.id)
    end
  end

  describe "Access for a token scope" do
    test "a project's token holds use on its own project only, never manage" do
      project = project!()
      other = project!()
      {_, write} = issue!(project, api: :write)

      assert Access.can?(Scope.for_token(write, project), :use)
      refute Access.can?(Scope.for_token(write, project), :manage)
      refute Access.can?(Scope.for_token(write, other), :use)
    end

    test "a job's token holds nothing" do
      project = project!()
      ticket = ticket_fixture(%{project: project})
      job = job_fixture(%{ticket: ticket})
      {:ok, _secret, row} = Tokens.issue(project, job_id: job.id, git: :reader)

      refute Access.can?(Scope.for_token(row, project), :use)
    end

    test "a person's token is the person's role, not the token's" do
      project = project!()
      member = member_fixture(project, :member)
      admin = member_fixture(project, :admin)
      {_, member_token} = person!(member)
      {_, admin_token} = person!(admin)
      member_token = Repo.preload(member_token, :owner)
      admin_token = Repo.preload(admin_token, :owner)

      scope = &(&1 |> Scope.for_token() |> Scope.for_project(project))

      assert Access.can?(scope.(member_token), :use)
      refute Access.can?(scope.(member_token), :manage)
      assert Access.can?(scope.(admin_token), :manage)
    end
  end

  describe "Operator with a project's token" do
    test "issuing records the issuer and logs without the secret; revoking logs too" do
      project = project!()
      admin = member_fixture(project, :admin)

      assert {:ok, secret, token} =
               Operator.issue_token(project, admin,
                 name: "bot",
                 git: :reader,
                 api: :write,
                 days: 3
               )

      assert token.issued_by_id == admin.id

      [issued] = Events.for_project(project.id, 10) |> Enum.filter(&(&1.type == "token.issued"))
      assert issued.payload["token_id"] == token.id
      assert %{"name" => "bot", "git" => "reader", "owner" => "project"} = issued.payload
      assert issued.payload["areas"]["tickets"] == "write"
      refute inspect(issued) =~ secret

      assert {:ok, _} = Operator.revoke_token(project, admin, token.id)
      assert Enum.any?(Events.for_project(project.id, 10), &(&1.type == "token.revoked"))
    end

    test "a member cannot issue, and a caller cannot name a job" do
      project = project!()
      member = member_fixture(project, :member)
      admin = member_fixture(project, :admin)

      assert {:error, :forbidden} = Operator.issue_token(project, member, name: "x", git: :reader)

      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})

      assert {:ok, _secret, token} =
               Operator.issue_token(project, admin, name: "x", git: :reader, job_id: job.id)

      assert is_nil(token.job_id)
    end

    test "a read token cannot act, a write token of another project cannot reach" do
      project = project!()
      other = project!()
      {:ok, ticket} = Tickets.admit(project, %{title: "T"}, :system)
      {_, read} = issue!(project, api: :read)
      {_, foreign} = issue!(other, api: :write)
      {_, write} = issue!(project, api: :write)

      assert {:error, {:forbidden, {:tickets, :write}}} = Operator.cancel(ticket, read)
      assert {:error, :not_found} = Operator.cancel(ticket, foreign)
      assert {:ok, %{status: :cancelled}} = Operator.cancel(ticket, write)

      assert {:error, {:forbidden, {:tickets, :write}}} =
               Operator.admit(project, read, %{title: "x"})

      assert {:error, :not_found} = Operator.admit(project, foreign, %{title: "x"})
    end

    test "a proposal is accepted or declined as API, and another project's is not found" do
      project = project!()
      other = project!()
      {_, write} = issue!(project, api: :write, name: "triage")
      {_, foreign} = issue!(other, api: :write)
      job = job_fixture(%{ticket: ticket_fixture(%{project: project})})
      accepted = proposal_fixture(%{job: job, file: "a.md", title: "Accept me"})
      declined = proposal_fixture(%{job: job, file: "b.md", title: "Decline me"})

      assert {:error, :not_found} = Operator.accept_proposal(accepted.id, foreign)
      assert {:error, :not_found} = Operator.decline_proposal(declined.id, foreign)

      assert {:ok, ticket} =
               Operator.accept_proposal(accepted.id, write, nil, nil, on_hold: false)

      assert {:ok, decision} = Operator.decline_proposal(declined.id, write)
      assert decision.token_id == write.id and is_nil(decision.user_id)

      assert %{actor: %{"kind" => "api", "name" => "triage"}} =
               ticket.id
               |> Events.for_ticket()
               |> Enum.find(&(&1.type == "ticket.admitted"))

      assert [accepted_decision] =
               Repo.all(Forge.Proposals.Decision) |> Enum.filter(& &1.ticket_id)

      assert accepted_decision.token_id == write.id
      assert Proposals.open(project.id) == []
    end
  end

  describe "the author" do
    test "an api actor is an event and a version author, with the name carried" do
      assert Events.encode_actor({:api, "i", "n"}) == %{
               "kind" => "api",
               "id" => "i",
               "name" => "n"
             }

      assert Actor.of(%Token{id: "i", name: "n"}) == {:api, "i", "n"}

      assert Actor.columns({:api, "i", "n"}) == %{user_id: nil, token_id: "i", via_token_id: nil}
      assert Actor.columns("u") == %{user_id: "u", token_id: nil, via_token_id: nil}
    end

    test "a person through a token is the person, via the token, in an event and in the columns" do
      token = %Token{id: "t", name: "ci-reader", owner_id: "u"}

      assert Actor.of(token) == {:user, "u", {:via, "t", "ci-reader"}}

      assert Events.encode_actor(Actor.of(token)) == %{
               "kind" => "user",
               "id" => "u",
               "via" => %{"id" => "t", "name" => "ci-reader"}
             }

      assert Actor.columns(Actor.of(token)) == %{user_id: "u", token_id: nil, via_token_id: "t"}
      assert Actor.user_id(Actor.of(token)) == "u"
      assert Actor.person(Actor.of(token)) == {:user, "u"}
      assert Actor.person({:api, "i", "n"}) == {:api, "i", "n"}
    end

    test "a changeset refuses a row with two authors or none, before the database does" do
      base = %{
        question_id: Ecto.UUID.generate(),
        artifact_version_id: Ecto.UUID.generate(),
        choice: "a"
      }

      user = Ecto.UUID.generate()
      token = Ecto.UUID.generate()

      refute Forge.Artifacts.Answer.changeset(
               %Forge.Artifacts.Answer{},
               Map.put(base, :user_id, user)
             ).errors[:user_id]

      refute Forge.Artifacts.Answer.changeset(
               %Forge.Artifacts.Answer{},
               Map.put(base, :token_id, token)
             ).errors[:user_id]

      both = Map.merge(base, %{user_id: user, token_id: token})
      assert Forge.Artifacts.Answer.changeset(%Forge.Artifacts.Answer{}, both).errors[:user_id]
      assert Forge.Artifacts.Answer.changeset(%Forge.Artifacts.Answer{}, base).errors[:user_id]
    end

    test "the database refuses a row with two authors or none, and a via without a person" do
      project = project!()
      user = user_fixture()
      {_, token} = issue!(project, api: :write)
      ticket = ticket_fixture(%{project: project})

      {:ok, version} =
        Forge.Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{content: "x"})

      row = fn author ->
        Map.merge(
          %{
            id: Ecto.UUID.bingenerate(),
            artifact_version_id: Ecto.UUID.dump!(version.id),
            decision: "approved",
            transition: %{"from" => "a", "to" => "b"},
            inserted_at: DateTime.utc_now(:second)
          },
          author
        )
      end

      dump = &Ecto.UUID.dump!/1

      for author <- [
            %{user_id: dump.(user.id), token_id: dump.(token.id)},
            %{user_id: nil, token_id: nil}
          ] do
        assert_raise Postgrex.Error, ~r/approvals_one_author/, fn ->
          Repo.insert_all("approvals", [row.(author)])
        end
      end

      assert_raise Postgrex.Error, ~r/approvals_via_needs_a_person/, fn ->
        Repo.insert_all("approvals", [
          row.(%{user_id: nil, token_id: dump.(token.id), via_token_id: dump.(token.id)})
        ])
      end
    end

    test "a token that wrote an answer is its author, and cannot be deleted from under it" do
      project = project!()
      {_, token} = issue!(project, api: :write)
      {:ok, ticket} = Tickets.admit(project, %{title: "T"}, :system)

      {:ok, _} =
        Forge.Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{
          content:
            "```question\nkey: k\ntext: ok?\noptions: [{label: a, detail: b}]\nblocking: false\nassumption: a\n```\n"
        })

      question = Forge.Artifacts.find_open_question(ticket.id, "k")

      assert {:ok, answer} =
               Forge.Artifacts.answer(question, {:api, token.id, token.name}, %{choice: "a"})

      assert answer.token_id == token.id and is_nil(answer.user_id)

      assert_raise Ecto.ConstraintError, ~r/answers_token_id_fkey/, fn -> Repo.delete(token) end
    end
  end
end
