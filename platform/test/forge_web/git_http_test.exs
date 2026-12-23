defmodule ForgeWeb.GitHttpTest do
  @moduledoc """
  The git endpoint, exercised with a real git client against a real socket.

  A `Plug.Test` conn cannot prove this: what is being tested is that `git` itself negotiates,
  authenticates and is refused by the repository's own hooks. The endpoint serves during test for
  this reason, and these run `async: false` so the sandbox connection is shared with the request
  process.

  **Why end to end.** Stock git clients against the platform's smart-HTTP endpoint and its real
  hooks.
  """

  use Forge.DataCase, tier: :e2e

  import Forge.ForgeFixtures

  import Forge.GitFixtures

  alias Forge.Git
  alias Forge.Git.{Hooks, Tokens, Url}
  alias Forge.Projects
  alias Forge.Repo

  setup do
    bare = seeded_repo()
    name = "demo#{System.unique_integer([:positive])}"

    {:ok, project} =
      register_owned!(%{name: name, repo_path: bare, default_branch: "main"})

    {:ok, main} = Git.resolve(bare, "refs/heads/main")
    :ok = Git.create_branch(bare, "ticket/1", main)
    :ok = Git.create_branch(bare, "ticket/2", main)

    %{project: project, bare: bare, main: main}
  end

  describe "fetching" do
    test "a token clones the repository", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token)

      assert File.read!(Path.join(dir, "README.md")) == "# Game\n"
    end

    test "no credential is answered with a challenge git can act on", %{project: project} do
      {out, code} = git(tmp_dir("anon"), ["clone", "--quiet", Url.for(project), "clone"])

      assert code != 0

      # What git says when challenged with prompts off depends on its version: git 2.55, the
      # devshell's, says it could not get a password, where older ones said they could not read a
      # username. A 403 or a 404 says neither, so each still means the challenge was there.
      assert out =~ "Authentication failed" or out =~ "could not read Username" or
               out =~ "unable to get password from user"
    end

    test "an unknown, a revoked and an expired token are all refused", %{project: project} do
      {:ok, revoked, row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      Repo.update!(Ecto.Changeset.change(row, revoked_at: DateTime.utc_now(:second)))

      {:ok, expired, row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")

      Repo.update!(
        Ecto.Changeset.change(row,
          expires_at: DateTime.add(DateTime.utc_now(:second), -60, :second)
        )
      )

      for token <- ["not-a-token", revoked, expired] do
        {_out, code} = clone(project, token)
        assert code != 0
      end
    end

    test "a token for another project is refused", %{project: project} do
      other_bare = seeded_repo()
      name = "other#{System.unique_integer([:positive])}"

      {:ok, other} =
        register_owned!(%{name: name, repo_path: other_bare, default_branch: "main"})

      {:ok, token, _row} = Tokens.issue(other, name: "t", ref: "refs/heads/ticket/1")

      {_out, code} = clone(project, token)
      assert code != 0
    end

    test "the dumb protocol is not served", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      url = Url.with_token(project, token)

      for path <- ["/objects/info/packs", "/HEAD", "/info/refs"] do
        {out, _code} = curl(url <> path)
        assert out =~ "no such repository"
      end
    end
  end

  describe "pushing" do
    test "the credential's own branch is accepted", %{project: project, bare: bare} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      sha = commit!(dir, "work.txt", "done")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    test "another ticket's branch is refused", %{project: project, bare: bare} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")
      {:ok, before} = Git.resolve(bare, "refs/heads/ticket/2")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/2")
      assert code != 0
      assert out =~ "this credential may write refs/heads/ticket/1 only"
      assert {:ok, ^before} = Git.resolve(bare, "refs/heads/ticket/2")
    end

    test "the default branch is refused to a job's credential, however it is scoped", %{
      project: project,
      bare: bare,
      main: main
    } do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/main")
      assert code != 0
      assert out =~ "main is written by the platform's merge, or by a credential minted for it"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/main")
    end

    test "a credential minted for the default branch may write it", %{
      project: project,
      bare: bare
    } do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: Tokens.default_ref(project))
      dir = clone!(project, token, "main")
      sha = commit!(dir, ".forge/workflow.yml", "states: {}")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/main")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/main")
    end

    # The clause the operator's token shares with the platform's own merge. A token that could
    # rewrite the default branch would be able to orphan an approved changeset, which is the one
    # thing `refs/forge/approved/<n>` exists to make impossible.
    test "the default branch stays fast-forward, for a minted credential too", %{
      project: project,
      bare: bare
    } do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: Tokens.default_ref(project))
      dir = clone!(project, token, "main")
      commit!(dir, "work.txt", "first")
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/main")
      {:ok, pushed} = Git.resolve(bare, "refs/heads/main")

      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "work.txt", "rewritten")

      assert {out, code} = force_push(dir, project, token, "HEAD:refs/heads/main")
      assert code != 0
      assert out =~ "main must be fast-forward"
      assert {:ok, ^pushed} = Git.resolve(bare, "refs/heads/main")
    end

    # A developer's token lists no ref of its own: the platform computes the open tickets' branches
    # per request, and `pre-receive` takes membership of that list as the whole rule.
    test "a developer pushes any open ticket's branch, and nothing else", ctx do
      %{project: project, bare: bare, main: main} = ctx
      ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      done = ticket_fixture(%{project: project, number: 2, branch: "ticket/2"})
      done = Repo.update!(Ecto.Changeset.change(done, status: :done))

      {:ok, token, _row} = Tokens.issue(project, name: "dev", git: :developer)
      dir = clone!(project, token, "ticket/1")
      sha = commit!(dir, "work.txt", "done")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/#{done.number}")
      assert code != 0
      assert out =~ "this credential may write"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/ticket/2")

      assert {_out, code} =
               push(dir, project, token, "HEAD:refs/heads/chat/#{Ecto.UUID.generate()}")

      assert code != 0

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/main")
      assert code != 0
      assert out =~ "main is written by the platform's merge"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/main")
    end

    # The list is the whole rule: one ticket's token must not reach ticket/10 by prefix, and a
    # developer's list must hold every open ticket, not the first.
    test "a developer's list holds every open ticket, and a branch token is an exact match",
         ctx do
      %{project: project, bare: bare, main: main} = ctx
      ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      ticket_fixture(%{project: project, number: 10, branch: "ticket/10"})
      :ok = Git.create_branch(bare, "ticket/10", main)

      {:ok, developer, _row} = Tokens.issue(project, name: "dev", git: :developer)
      dir = clone!(project, developer, "main")
      sha = commit!(dir, "work.txt", "done")

      assert {_out, 0} = push(dir, project, developer, "HEAD:refs/heads/ticket/1")
      assert {_out, 0} = push(dir, project, developer, "HEAD:refs/heads/ticket/10")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/10")

      {:ok, branch, _row} = Tokens.issue(project, name: "one", ref: "refs/heads/ticket/1")
      dir = clone!(project, branch, "ticket/1")
      commit!(dir, "more.txt", "more")
      assert {out, code} = push(dir, project, branch, "HEAD:refs/heads/ticket/10")
      assert code != 0
      assert out =~ "this credential may write"
    end

    # A developer is a second writer of a branch a job is working on: a rewrite would drop the
    # job's commits. The single-ticket token keeps the rewrite it always had.
    test "a developer or admin may not rewrite a ticket branch, a branch token may", ctx do
      %{project: project, bare: bare} = ctx
      ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})

      for access <- [:developer, :admin] do
        {:ok, token, _row} = Tokens.issue(project, name: "w", git: access)
        dir = clone!(project, token, "ticket/1")
        commit!(dir, "#{access}.txt", "first")
        assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
        {:ok, pushed} = Git.resolve(bare, "refs/heads/ticket/1")

        {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
        commit!(dir, "#{access}.txt", "rewritten")

        assert {out, code} = force_push(dir, project, token, "HEAD:refs/heads/ticket/1")
        assert code != 0
        assert out =~ "must be fast-forward for this credential"
        assert {:ok, ^pushed} = Git.resolve(bare, "refs/heads/ticket/1")
      end

      {:ok, token, _row} = Tokens.issue(project, name: "one", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "b.txt", "rewritten by the ticket's own token")
      assert {_out, 0} = force_push(dir, project, token, "HEAD:refs/heads/ticket/1")
    end

    test "a developer with no open ticket pushes nothing", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "dev", git: :developer)
      dir = clone!(project, token, "main")
      commit!(dir, "work.txt", "done")

      assert {_out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert code != 0
    end

    test "an admin fast-forwards the default branch and may not rewrite it", ctx do
      %{project: project, bare: bare} = ctx
      {:ok, token, _row} = Tokens.issue(project, name: "adm", git: :admin)
      dir = clone!(project, token, "main")
      commit!(dir, "work.txt", "first")
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/main")
      {:ok, pushed} = Git.resolve(bare, "refs/heads/main")

      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "work.txt", "rewritten")

      assert {out, code} = force_push(dir, project, token, "HEAD:refs/heads/main")
      assert code != 0
      assert out =~ "main must be fast-forward"
      assert {:ok, ^pushed} = Git.resolve(bare, "refs/heads/main")
    end

    test "a reader and an API-only token push nothing", %{project: project} do
      {:ok, reader, _row} = Tokens.issue(project, name: "r", git: :reader)
      dir = clone!(project, reader, "main")
      commit!(dir, "work.txt", "done")
      assert {_out, code} = push(dir, project, reader, "HEAD:refs/heads/ticket/1")
      assert code != 0

      {:ok, api_only, _row} = Tokens.issue(project, name: "a", git: :none, api: :read)

      assert {_out, code} =
               git(tmp_dir("none"), ["clone", "--quiet", Url.with_token(project, api_only), "c"])

      assert code != 0
    end

    # The scope check and the naming rule are separate clauses, and a default-branch credential
    # passes neither for someone else's branch.
    test "a default-branch credential reaches nothing else", %{project: project, bare: bare} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: Tokens.default_ref(project))
      dir = clone!(project, token, "main")
      commit!(dir, "work.txt", "done")
      {:ok, before} = Git.resolve(bare, "refs/heads/ticket/1")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert code != 0
      assert out =~ "this credential may write refs/heads/main only"
      assert {:ok, ^before} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    test "a branch that is not a ticket's is refused", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")

      # The token's own ref passes the scope check; the naming rule is what refuses it.
      {:ok, wild, wild_row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      Repo.update!(Ecto.Changeset.change(wild_row, ref: "refs/heads/wildcat"))

      assert {out, code} = push(dir, project, wild, "HEAD:refs/heads/wildcat")
      assert code != 0
      assert out =~ "branches are ticket/<number>"
    end

    # The hook is the enforcement point, so it must hold without the token's own validation in
    # front of it: `ticket/[0-9]*` as a glob is a digit followed by anything.
    test "a ticket branch is a number and nothing after it", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")

      # Anything after the number, wherever it is — not only at the end.
      for bad <- ["ticket/1abc", "ticket/1a2", "ticket/1/2"] do
        {:ok, wild, wild_row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
        Repo.update!(Ecto.Changeset.change(wild_row, ref: "refs/heads/" <> bad))

        assert {out, code} = push(dir, project, wild, "HEAD:refs/heads/" <> bad)
        assert code != 0, bad
        assert out =~ "branches are ticket/<number>", bad
      end
    end

    # `docs/design/git-hosting.md` § `pre-receive`: a tag is the platform's own write, and the CGI
    # strips FORGE_INTERNAL, so no credential of any kind reaches the clause that admits one.
    test "no credential is admitted a tag, whatever it may write", %{project: project, bare: bare} do
      {:ok, job, _row} = Tokens.issue(project, name: "job", ref: "refs/heads/ticket/1")
      {:ok, admin, _row} = Tokens.issue(project, name: "adm", git: :admin)
      {:ok, minted, _row} = Tokens.issue(project, name: "main", ref: "refs/heads/main")

      for {token, branch} <- [{job, "ticket/1"}, {admin, "main"}, {minted, "main"}] do
        dir = clone!(project, token, branch)

        assert {out, code} = push(dir, project, token, "HEAD:refs/tags/v9.9.9")
        assert code != 0
        assert out =~ "tags are made by the platform"
      end

      assert {:error, _} = Git.run(bare, ["rev-parse", "--verify", "--quiet", "refs/tags/v9.9.9"])
    end

    test "a ref is never deleted", %{project: project, bare: bare} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")

      assert {out, code} = push(dir, project, token, ":refs/heads/ticket/1")
      assert code != 0
      assert out =~ "refs are never deleted here"
      assert {:ok, _sha} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    test "a read token cannot push", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t")
      {:ok, write, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, write, "ticket/1")
      commit!(dir, "work.txt", "done")

      {_out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert code != 0
    end

    test "a rewrite of the ticket branch is allowed and said out loud", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "first")
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "work.txt", "squashed")

      assert {out, 0} = force_push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert out =~ "was rewritten (non-fast-forward)"
    end
  end

  # A job whose branch moved keeps its work at its own ref, and the git door records who moved a
  # ticket's branch (`docs/design/outside-work.md` § A job's push).
  describe "a job's kept work and who pushed (ticket 79)" do
    setup %{project: project} do
      ticket = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      job = job_fixture(%{ticket: ticket})
      other = job_fixture(%{ticket: ticket, attempt: 2})

      {:ok, token, _row} =
        Tokens.issue(project,
          name: "job",
          ref: "refs/heads/ticket/1",
          job_id: job.id,
          ticket_id: ticket.id
        )

      %{ticket: ticket, job: job, other: other, token: token}
    end

    test "a job's token writes its own kept ref, and no other job's", ctx do
      %{project: project, bare: bare, token: token, job: job, other: other} = ctx
      dir = clone!(project, token, "ticket/1")
      sha = commit!(dir, "kept.txt", "the job's work")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/forge/kept/#{job.id}")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/forge/kept/#{job.id}")

      assert {out, code} = push(dir, project, token, "HEAD:refs/forge/kept/#{other.id}")
      assert code != 0
      assert out =~ "this credential may not write refs/forge/kept/#{other.id}"
      assert {:error, _} = Git.resolve(bare, "refs/forge/kept/#{other.id}")
    end

    test "the kept ref is never deleted, even by its own job", ctx do
      %{project: project, bare: bare, token: token, job: job} = ctx
      dir = clone!(project, token, "ticket/1")
      sha = commit!(dir, "kept.txt", "the job's work")
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/forge/kept/#{job.id}")

      assert {out, code} = push(dir, project, token, ":refs/forge/kept/#{job.id}")
      assert code != 0
      assert out =~ "refs are never deleted here"
      assert {:ok, ^sha} = Git.resolve(bare, "refs/forge/kept/#{job.id}")
    end

    test "no one else's credential writes a kept ref", ctx do
      %{project: project, bare: bare, job: job} = ctx
      {:ok, dev, _row} = Tokens.issue(project, name: "dev", git: :developer)
      {:ok, branch, _row} = Tokens.issue(project, name: "plain", ref: "refs/heads/ticket/1")
      dir = clone!(project, dev, "ticket/1")
      commit!(dir, "kept.txt", "not the job's")

      for token <- [dev, branch] do
        assert {_out, code} = push(dir, project, token, "HEAD:refs/forge/kept/#{job.id}")
        assert code != 0
      end

      assert {:error, _} = Git.resolve(bare, "refs/forge/kept/#{job.id}")
    end

    test "a push to a ticket's branch is recorded with the token that made it", ctx do
      %{project: project, ticket: ticket, main: main} = ctx
      {:ok, dev, row} = Tokens.issue(project, name: "my-pc", git: :developer)
      dir = clone!(project, dev, "ticket/1")
      sha = commit!(dir, "work.txt", "from my pc")

      assert {_out, 0} = push(dir, project, dev, "HEAD:refs/heads/ticket/1")

      assert [%{actor: %{"kind" => "api", "id" => id, "name" => "my-pc"}, payload: payload}] =
               pushed(ticket)

      assert id == row.id
      # `from` is the commit the branch was at, which is what the stop's pushers are read against.
      assert %{"ref" => "refs/heads/ticket/1", "from" => ^main, "to" => ^sha} = payload
    end

    test "a push the hook refuses to a ticket that exists records nothing", ctx do
      %{project: project, ticket: ticket} = ctx
      {:ok, dev, _row} = Tokens.issue(project, name: "my-pc", git: :developer)
      dir = clone!(project, dev, "ticket/1")
      commit!(dir, "work.txt", "first")
      assert {_out, 0} = push(dir, project, dev, "HEAD:refs/heads/ticket/1")
      assert [_one] = pushed(ticket)

      # A developer may not rewrite a ticket branch: the hook refuses, the ref stays where it was,
      # and the status git answers with does not say so.
      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "work.txt", "rewritten")
      assert {_out, code} = force_push(dir, project, dev, "HEAD:refs/heads/ticket/1")
      assert code != 0
      assert [_one] = pushed(ticket)
    end

    test "a refused push records nothing, and neither does one that moves no ticket's branch",
         ctx do
      %{project: project, ticket: ticket, token: token, job: job} = ctx
      {:ok, dev, _row} = Tokens.issue(project, name: "my-pc", git: :developer)
      dir = clone!(project, dev, "ticket/1")
      commit!(dir, "work.txt", "from my pc")

      # The default branch is the platform's alone.
      assert {_out, code} = push(dir, project, dev, "HEAD:refs/heads/main")
      assert code != 0
      # Another ticket's branch is not this token's.
      assert {_out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/2")
      assert code != 0
      # A kept ref is no ticket's branch.
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/forge/kept/#{job.id}")

      assert pushed(ticket) == []
    end
  end

  describe "a job granted git over every project" do
    setup %{project: project, main: main} do
      user = Forge.AccountsFixtures.user_fixture()
      join!(project, user, :member)

      other_bare = seeded_repo()

      {:ok, other} =
        register_owned!(%{
          name: "other#{System.unique_integer([:positive])}",
          repo_path: other_bare,
          default_branch: "main"
        })

      join!(other, user, :member)
      {:ok, other_main} = Git.resolve(other_bare, "refs/heads/main")
      :ok = Git.create_branch(other_bare, "ticket/1", other_main)

      own = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      theirs = ticket_fixture(%{project: other, number: 1, branch: "ticket/1"})

      job =
        job_fixture(%{ticket: own})
        |> Forge.Jobs.Job.progress_changeset(%{
          status: :running,
          started_at: DateTime.utc_now(:second)
        })
        |> Repo.update!()

      {:ok, secret, _row} = Tokens.issue_for_job(job, own, project)

      {:ok, _grant, nil, _replaced} =
        Forge.Grants.grant(job, user, %{
          reach: :every_project,
          projects: [],
          areas: Forge.Tokens.Areas.build(%{}),
          git: :developer,
          git_ticket_id: nil
        })

      %{
        other: other,
        other_bare: other_bare,
        own: own,
        theirs: theirs,
        job: job,
        user: user,
        secret: secret,
        main: main
      }
    end

    # The same name in another project is another branch: the job may add to it by its grant, and
    # never drop the commits its own job there has pushed (`docs/design/git-hosting.md` § A job
    # pushes with a lease).
    test "rewrites its own branch, and not another project's branch of the same name", ctx do
      %{project: project, other: other, secret: secret} = ctx

      mine = clone!(project, secret, "ticket/1")
      commit!(mine, "mine.txt", "first")
      assert {_out, 0} = push(mine, project, secret, "HEAD:refs/heads/ticket/1")
      {:ok, _out} = Git.run(mine, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(mine, "mine.txt", "rewritten")
      assert {_out, 0} = force_push(mine, project, secret, "HEAD:refs/heads/ticket/1")

      theirs = clone!(other, secret, "ticket/1")
      commit!(theirs, "theirs.txt", "first")
      assert {_out, 0} = push(theirs, other, secret, "HEAD:refs/heads/ticket/1")
      {:ok, pushed} = Git.resolve(ctx.other_bare, "refs/heads/ticket/1")

      {:ok, _out} = Git.run(theirs, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(theirs, "theirs.txt", "rewritten")

      assert {out, code} = force_push(theirs, other, secret, "HEAD:refs/heads/ticket/1")
      assert code != 0 and out =~ "must be fast-forward for this credential"
      assert {:ok, ^pushed} = Git.resolve(ctx.other_bare, "refs/heads/ticket/1")
    end

    test "a push to its own branch is the job's, and one to another project's is the granter's",
         ctx do
      %{project: project, other: other, secret: secret, job: job, user: user} = ctx

      mine = clone!(project, secret, "ticket/1")
      commit!(mine, "mine.txt", "first")
      assert {_out, 0} = push(mine, project, secret, "HEAD:refs/heads/ticket/1")
      assert [%{actor: %{"kind" => "job", "id" => job_id}}] = pushed(ctx.own)
      assert job_id == job.id

      theirs = clone!(other, secret, "ticket/1")
      commit!(theirs, "theirs.txt", "first")
      assert {_out, 0} = push(theirs, other, secret, "HEAD:refs/heads/ticket/1")

      assert [%{actor: %{"kind" => "user", "id" => user_id, "via" => %{"job_id" => via_job}}}] =
               pushed(ctx.theirs)

      assert user_id == user.id and via_job == job.id
    end
  end

  # Mirrored over the platform's own git endpoint rather than to a path on disk: a local path
  # exercised neither the transport, the credential, nor `receive-pack` on the far side, and a
  # local path is now refused anyway.
  describe "the mirrors" do
    setup %{project: project, bare: bare} do
      # An admin of the project under test, because `register_owned!/1` does not hand its owner
      # back and `put_mirror/5` needs a named actor.
      owner = Forge.AccountsFixtures.user_fixture()
      join!(project, owner, :admin)

      # Two rules have to agree for an authenticated mirror to work at all: the hook derives its
      # credential directory from its own working directory, and `Forge.Git.Credentials.path/2`
      # derives the filename from `project.name`. Both hold by construction for a project
      # registered the normal way, at `<repos_dir>/<name>.git` — but `bare` here is
      # `seeded_repo/1`'s fixture, always named `project.git` under a `System.tmp_dir/0` path
      # that is not inside any configured `repos_dir`. So this setup gives the project under
      # test the address a normal registration would have, rather than working around the
      # absence of one — `repos_dir` is pointed at `node_repos_dir/0`'s own unique, self-cleaning
      # directory (already under `System.tmp_dir/0`, so the rename below is not cross-device;
      # unique so an interrupted run never leaves a stale `<name>.git` for the next run's
      # `File.rename!` to collide with) and the repository is moved to
      # `<repos_dir>/<project.name>.git`.
      jobs_config = ForgeTest.Config.get_env(:forge, Forge.Jobs)

      ForgeTest.Config.put(
        :forge,
        Forge.Jobs,
        Keyword.put(jobs_config, :repos_dir, node_repos_dir())
      )

      # Captured now, while the override above is live: `Credentials.dir/0` reads
      # `Projects.repos_dir/0` when called, and an `on_exit` that restored the config first and
      # read it after would compute the *original* `repos_dir` — deleting an empty directory
      # nobody used while leaving the real credential files, mode 0600 and holding live git
      # tokens, behind in the shared `mirror-credentials` directory forever.
      credentials_dir = Forge.Git.Credentials.dir()

      on_exit(fn ->
        ForgeTest.Config.put(:forge, Forge.Jobs, jobs_config)
        File.rm_rf(credentials_dir)
      end)

      real_bare = Path.join(Forge.Projects.repos_dir(), project.name <> ".git")
      File.mkdir_p!(Path.dirname(real_bare))
      File.rename!(bare, real_bare)
      bare = real_bare

      {:ok, project} =
        project
        |> Forge.Projects.Project.changeset(%{repo_path: bare})
        |> Forge.Repo.update()

      # A clone of `bare`'s own current state, not an independently seeded repository: the
      # mirror push below is fast-forward only on both ends, and two unrelated histories are
      # never a fast-forward of one another.
      destination_bare = mirror_target(bare)

      {:ok, destination} =
        register_owned!(%{
          name: "destination#{System.unique_integer([:positive])}",
          repo_path: destination_bare,
          default_branch: "main"
        })

      # The default-branch write token is the shape only an operator can mint, and it is what
      # `pre-receive` on the far side accepts as authority over `main`.
      {:ok, token, _row} = Tokens.issue(destination, name: "t", ref: "refs/heads/main")

      %{
        owner: owner,
        project: project,
        bare: bare,
        destination: destination,
        destination_bare: destination_bare,
        mirror_url: platform_git_url(destination.name),
        mirror_token: token
      }
    end

    # The platform's own merge: a local push into the bare repository, the one path that runs the
    # repository's own hooks. `Git.run/3` merges stderr unless told otherwise, so the hook's
    # `forge: ` lines come back in `out`.
    defp mirror_push(project, bare) do
      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")

      {:ok, out} =
        Git.run(dir, ["push", "--quiet", bare, "HEAD:refs/heads/main"],
          env: [{"FORGE_INTERNAL", "1"}]
        )

      out
    end

    test "a push reaches the mirror, and only the refs it is configured for", %{
      project: project,
      bare: bare,
      destination: destination,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "backup", url, user: "forge", token: token)

      out = mirror_push(project, bare)

      assert out =~ "forge: mirrored refs/heads/main to backup"
      assert {:ok, _sha} = Git.resolve(Projects.repo_path(destination), "refs/heads/main")
    end

    test "a ticket branch is not mirrored, because the glob does not name it", %{
      project: project,
      bare: bare,
      destination: destination,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "backup", url, user: "forge", token: token)

      mirror_push(project, bare)

      assert {:error, {:unknown_ref, _}} =
               Git.resolve(Projects.repo_path(destination), "refs/heads/ticket/1")
    end

    test "two mirrors both receive, and one failing does not stop the other", %{
      project: project,
      bare: bare,
      destination: destination,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      # "bad" configured first, deliberately: `git config --get-regexp` walks the config file in
      # write order, so this is what actually proves the loop does not stop at the first failure
      # — putting the failing mirror last would still pass even if it did.
      :ok = Projects.put_mirror(project, owner, "bad", platform_git_url("nope"), [])
      :ok = Projects.put_mirror(project, owner, "good", url, user: "forge", token: token)

      out = mirror_push(project, bare)

      assert out =~ "forge: mirrored refs/heads/main to good"
      assert out =~ "forge: mirror to bad FAILED"
      assert {:ok, _sha} = Git.resolve(Projects.repo_path(destination), "refs/heads/main")
    end

    test "a failing mirror records why, and the push stands", %{
      project: project,
      bare: bare,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "bad", platform_git_url("nope"), [])

      out = mirror_push(project, bare)

      assert out =~ "the push itself stands"
      assert [%{name: "bad", last_status: "failed"} = mirror] = Projects.list_mirrors(project)
      assert mirror.last_error =~ "not found"
      assert mirror.last_ok_at == nil
      assert {:ok, _sha} = Git.resolve(Projects.repo_path(project), "refs/heads/main")
    end

    test "a succeeding mirror records when it last worked", %{
      project: project,
      bare: bare,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "backup", url, user: "forge", token: token)

      mirror_push(project, bare)

      assert [%{last_status: "ok", last_ok_at: at, last_error: nil}] =
               Projects.list_mirrors(project)

      assert at =~ ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
    end

    # Neither `mirror_push/2` (merges stdout and stderr, per `Git.run/3`'s default) nor even
    # `Git.run/3` with `stderr: :separate` can tell the two apart here: git's own client relays a
    # hook's messages as "remote: " lines on the *client's* stderr regardless of which fd the
    # hook wrote to, and the CGI wrapper's own `err_path` never receives hook output at all (see
    # the comment on "a CGI-mediated push..." below). Neither push path can observe the hook's fd
    # choice, so this runs the installed hook script directly, the way `receive-pack` runs it,
    # with its own stdout and stderr captured into separate files — the one way to actually see
    # it.
    test "the success line is on stderr, not stdout", %{
      project: project,
      bare: bare,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "backup", url, user: "forge", token: token)

      hook = Path.join(Projects.repo_path(project), "hooks/post-receive")
      {:ok, main} = Git.resolve(bare, "refs/heads/main")

      in_path = Path.join(tmp_dir("hook-in"), "stdin")
      out_path = Path.join(tmp_dir("hook-out"), "stdout")
      err_path = Path.join(tmp_dir("hook-err"), "stderr")
      File.write!(in_path, "#{String.duplicate("0", 40)} #{main} refs/heads/main\n")

      {_out, 0} =
        System.cmd(
          "sh",
          ["-c", ~s(exec "#{hook}" <"#{in_path}" >"#{out_path}" 2>"#{err_path}")],
          cd: bare,
          env: Forge.Config.get_env(:git_env, [])
        )

      assert File.read!(out_path) == ""
      assert File.read!(err_path) =~ "forge: mirrored refs/heads/main to backup"
    end

    # The hook is the second enforcement point, and this is the case that needs it: config
    # written by something other than `Forge.Projects`.
    test "a URL the rules refuse is never pushed to, however it got into the config", %{
      project: project,
      bare: bare
    } do
      repo = Projects.repo_path(project)
      # A path unique to this test, not a fixed name two tests (or another user on the machine)
      # could share: a leftover from an interrupted run would otherwise make the assertion below
      # pass, or fail, for a reason that has nothing to do with this push.
      target = Path.join(tmp_dir("pwned"), "pwned")
      :ok = Hooks.put_mirror(repo, "evil", "ext::sh -c 'touch #{target}'", [])

      out = mirror_push(project, bare)

      refute File.exists?(target)
      assert out =~ "forge: mirror evil is not an http(s) URL"
      assert [%{name: "evil", last_status: "failed"}] = Projects.list_mirrors(project)
    end

    # Not covered by the `ext::` case above: `allowed/1`'s option-like guard and its `::`
    # transport-helper guard are two different case arms, and a mutation of one does not move
    # the other. `--end-of-options` in the push itself is the second line of defense for exactly
    # this shape — this mirror would be refused before either mattered, but the URL is chosen so
    # that removing *only* the option-like guard would hand git something that looks like a flag.
    test "an option-like URL is refused too, not handed to git as an argument", %{
      project: project,
      bare: bare
    } do
      repo = Projects.repo_path(project)
      target = Path.join(tmp_dir("pwned"), "pwned")
      :ok = Hooks.put_mirror(repo, "opt", "--upload-pack=touch #{target}", [])

      out = mirror_push(project, bare)

      refute File.exists?(target)
      assert out =~ "forge: mirror opt is not an http(s) URL"
      assert [%{name: "opt", last_status: "failed"}] = Projects.list_mirrors(project)
    end

    test "a local path is never pushed to either", %{project: project, bare: bare} do
      repo = Projects.repo_path(project)
      elsewhere = Path.join(tmp_dir("elsewhere"), "elsewhere.git")
      :ok = Git.init_bare(elsewhere)
      :ok = Hooks.put_mirror(repo, "local", elsewhere, [])

      mirror_push(project, bare)

      assert {:error, {:unknown_ref, _}} = Git.resolve(elsewhere, "refs/heads/main")
    end

    # The brief for this task asserts a `git.hook.said` *event* here: `Forge.Git.Http.report/3`
    # is documented (`docs/design/git-hosting.md` § What the mirrors say about themselves) as
    # turning a hook's `forge: ` lines into that event, reading them from the CGI wrapper's
    # captured stderr (`err_path`). It does not, for any push: `git http-backend` relays a
    # hook's stderr to the *client* over the smart-HTTP protocol's own sideband — the "remote: "
    # lines a git client prints — and that relay is embedded in the CGI's stdout (the response
    # body), never written to the CGI's own stderr. `err_path` is empty after every push,
    # verified by instrumenting `report/3` directly against this exact scenario, so no
    # `git.hook.said` event is created today — not for a mirror, and not for the ticket-branch
    # rewrite notice the same design section already claims one for. This is a real,
    # pre-existing gap, not something this task's file list (the hook and this test) can fix —
    # doing so needs `report/3` to parse the pkt-line/side-band-64k response body instead, which
    # is a change to `Forge.Git.Http`. Flagged in the task-4 report rather than silently
    # asserted here. What *is* true, and what this asserts instead, is the half that survives
    # the CGI boundary: the client still sees the hook's line.
    test "a CGI-mediated push still relays the hook's report to the client", %{
      project: project,
      mirror_url: url,
      mirror_token: token,
      owner: owner
    } do
      :ok = Projects.put_mirror(project, owner, "backup", url, user: "forge", token: token)

      {:ok, main_token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/main")
      dir = clone!(project, main_token, "main")
      commit!(dir, "work.txt", "done")

      assert {out, 0} = push(dir, project, main_token, "HEAD:refs/heads/main")
      assert out =~ "forge: mirrored refs/heads/main to backup"
    end
  end

  describe "the environment the CGI hands to a hook" do
    # System.cmd/3 merges :env with the BEAM's own environment rather than replacing it, and
    # FORGE_INTERNAL is what pre-receive accepts as authority over the default branch. If the
    # platform is holding it for its own merge when a request arrives, it must not reach the
    # child. This is the highest-consequence line in the endpoint.
    test "FORGE_INTERNAL never leaks from the platform's environment", %{
      project: project,
      bare: bare,
      main: main
    } do
      # The platform's environment, for this test's requests (`:spawn_env`).
      ForgeTest.Config.put(:forge, :spawn_env, [{"FORGE_INTERNAL", "1"}])

      {:ok, token, _row} = Tokens.issue(project, name: "t", ref: "refs/heads/ticket/1")
      dir = clone!(project, token, "ticket/1")
      commit!(dir, "work.txt", "done")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/main")
      assert code != 0
      assert out =~ "main is written by the platform's merge, or by a credential minted for it"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/main")
    end
  end

  describe "the platform's own environment" do
    # The write list and the no-rewrite switch are set per request from the token. A value the
    # platform's own environment happened to carry must not reach a child that sets none: a developer
    # with no open ticket would write with a leaked list, and a branch token would lose its rewrite.
    test "FORGE_ALLOWED_REFS and FORGE_NO_REWRITE never leak from it", ctx do
      %{project: project, bare: bare} = ctx

      ForgeTest.Config.put(:forge, :spawn_env, [
        {"FORGE_ALLOWED_REFS", "refs/heads/ticket/1"},
        {"FORGE_NO_REWRITE", "1"}
      ])

      # A developer with no open ticket may push, and has an empty list: the leaked one would be
      # all it had.
      {:ok, reader, _row} = Tokens.issue(project, name: "r", git: :developer)
      dir = clone!(project, reader, "main")
      commit!(dir, "work.txt", "done")
      {:ok, before} = Git.resolve(bare, "refs/heads/ticket/1")

      assert {_out, code} = push(dir, project, reader, "HEAD:refs/heads/ticket/1")
      assert code != 0
      assert {:ok, ^before} = Git.resolve(bare, "refs/heads/ticket/1")

      {:ok, branch, _row} = Tokens.issue(project, name: "one", ref: "refs/heads/ticket/1")
      dir = clone!(project, branch, "ticket/1")
      commit!(dir, "a.txt", "first")
      assert {_out, 0} = push(dir, project, branch, "HEAD:refs/heads/ticket/1")
      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", "HEAD~1"])
      commit!(dir, "a.txt", "rewritten")
      assert {_out, 0} = force_push(dir, project, branch, "HEAD:refs/heads/ticket/1")
    end
  end

  describe "what the CGI said" do
    # A git client decides from the status line and nothing else: a fetch that reads 200 is a
    # fetch that succeeded, whatever the body turns out to be. `git http-backend` writes its own
    # `Status:` header into the CGI response and the endpoint has to carry it through — losing it
    # turns every failure into a success carrying a truncated or empty packfile, which the client
    # then reports as a corrupt repository rather than as the refusal it was.
    #
    # The failure used here is a project whose rows exist and whose bytes do not, because that is
    # the one the CGI answers itself rather than the plug in front of it. The plug's own 404s are
    # sent by `send_resp` and never go near this.
    test "a failure keeps the status git http-backend gave it", %{project: project} do
      {:ok, token, _row} = Tokens.issue(project, name: "t")
      advertisement = Url.with_token(project, token) <> "/info/refs?service=git-upload-pack"

      assert status(advertisement) == 200

      File.rm_rf!(Projects.repo_path(project))

      assert status(advertisement) == 404
    end
  end

  # A ticket whose switch is off keeps its workflow out of its jobs' hands (`docs/design/own-workflow.md`
  # § The push rule, ticket 108): a job's push that changes anything under `.forge/` that main does not
  # already hold is refused by the real `pre-receive`, and the refusal is recorded against the job.
  describe "a ticket's own workflow (ticket 108)" do
    setup %{project: project} do
      ticket = ticket_fixture(%{project: project, number: 1, branch: "ticket/1"})
      job = job_fixture(%{ticket: ticket})

      {:ok, token, _row} =
        Tokens.issue(project,
          name: "job",
          ref: "refs/heads/ticket/1",
          job_id: job.id,
          ticket_id: ticket.id
        )

      %{ticket: ticket, job: job, token: token}
    end

    defp switch!(ticket, on?),
      do: ticket |> Ecto.Changeset.change(workflow_edits: on?) |> Repo.update!()

    defp refused(ticket),
      do: ticket.id |> Forge.Events.for_ticket() |> Enum.filter(&(&1.type == "job.push_refused"))

    test "with the switch off, a push that changes .forge/ is refused and recorded", ctx do
      %{project: project, bare: bare, token: token, ticket: ticket, job: job, main: main} = ctx
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge"))
      commit!(dir, ".forge/workflow.yml", "version: 1")

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      assert code != 0
      assert out =~ "workflow"
      assert out =~ ".forge/workflow.yml"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/ticket/1")

      assert [%{payload: %{"paths" => [".forge/workflow.yml"], "count" => 1}, job_id: job_id}] =
               refused(ticket)

      assert job_id == job.id
    end

    test "with the switch off, a push that touches nothing under .forge/ goes through", ctx do
      %{project: project, bare: bare, token: token, ticket: ticket} = ctx
      dir = clone!(project, token, "ticket/1")
      sha = commit!(dir, "work.txt", "done")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")
      assert refused(ticket) == []
    end

    test "with the switch on, the same push is accepted", ctx do
      %{project: project, bare: bare, token: token, ticket: ticket} = ctx
      switch!(ticket, true)
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge"))
      sha = commit!(dir, ".forge/workflow.yml", "version: 1")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    # What a job's merge of main, or a rebase onto it, leaves: the branch's `.forge/` is main's own,
    # so nothing the ticket changed is in it.
    test "with the switch off, a branch that catches up with main's .forge/ is accepted", ctx do
      %{project: project, bare: bare, token: token} = ctx
      head = commit_to(bare, "main", %{".forge/agents/implement.md" => "Changed on main.\n"})
      dir = clone!(project, token, "ticket/1")
      {:ok, _out} = Git.run(dir, ["fetch", "--quiet", Url.with_token(project, token), "main"])
      {:ok, _out} = Git.run(dir, ["reset", "--quiet", "--hard", head])

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^head} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    test "the rule is a job's: a developer's push of .forge/ is not refused by it", ctx do
      %{project: project, bare: bare} = ctx
      {:ok, dev, _row} = Tokens.issue(project, name: "my-pc", git: :developer)
      dir = clone!(project, dev, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge"))
      sha = commit!(dir, ".forge/workflow.yml", "version: 1")

      assert {_out, 0} = push(dir, project, dev, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    # The rule measures what *this push* changes. Measured from main instead, a branch that already
    # holds a change made while the switch was on would have every later push of its job refused.
    test "with the switch off, a change already on the branch is not refused again", ctx do
      %{project: project, bare: bare, token: token, ticket: ticket} = ctx
      # The row as it is returned: a change built on `ticket` would see it off already and write
      # nothing, leaving the switch on.
      on = switch!(ticket, true)
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge"))
      commit!(dir, ".forge/workflow.yml", "version: 1")
      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      assert %{workflow_edits: false} = switch!(on, false)
      sha = commit!(dir, "work.txt", "done")

      assert {_out, 0} = push(dir, project, token, "HEAD:refs/heads/ticket/1")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/1")
      assert refused(ticket) == []
    end

    # A path is bytes to git. One that is not UTF-8 must not cost the record of the refusal.
    test "a path that is not UTF-8 is refused and recorded all the same", ctx do
      %{project: project, token: token, ticket: ticket} = ctx
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge"))
      commit!(dir, <<".forge/bad", 0xFF, ".yml">>, "x")

      assert {_out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      assert code != 0
      assert [%{payload: %{"paths" => [path], "count" => 1}}] = refused(ticket)
      assert String.valid?(path) and path =~ ".forge/bad"
    end

    # A branch that does not exist yet is measured from the default branch: git has no old commit to
    # diff from, and a push that created its branch would otherwise change nothing the rule can see.
    test "with the switch off, a push that creates its branch with .forge/ in it is refused",
         ctx do
      %{project: project, bare: bare} = ctx
      branch = "ticket/2"
      ticket2 = ticket_fixture(%{project: project, number: 2, branch: branch})
      job2 = job_fixture(%{ticket: ticket2})

      {:ok, token, _row} =
        Tokens.issue(project,
          name: "job2",
          ref: "refs/heads/" <> branch,
          job_id: job2.id,
          ticket_id: ticket2.id
        )

      # The fixture made the branch; the push is to be the one that creates it.
      {:ok, _out} = Git.run(bare, ["update-ref", "-d", "refs/heads/" <> branch])
      dir = clone!(project, token, "main")
      {:ok, _out} = Git.run(dir, ["checkout", "--quiet", "-b", branch])
      File.mkdir_p!(Path.join(dir, ".forge"))
      commit!(dir, ".forge/workflow.yml", "version: 1")

      assert {_out, code} = push(dir, project, token, "HEAD:refs/heads/" <> branch)

      assert code != 0
      assert {:error, _} = Git.resolve(bare, "refs/heads/" <> branch)
      assert [%{payload: %{"paths" => [".forge/workflow.yml"]}}] = refused(ticket2)
    end

    test "cuts a path at 120 characters in the record", ctx do
      %{project: project, token: token, ticket: ticket} = ctx
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge/commands"))
      long = ".forge/commands/" <> String.duplicate("x", 150)
      commit!(dir, long, "x")

      assert {_out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      assert code != 0
      assert [%{payload: %{"paths" => [path]}}] = refused(ticket)
      assert String.length(path) == 120
    end

    test "names at most thirty paths, then how many there were", ctx do
      %{project: project, token: token, ticket: ticket} = ctx
      dir = clone!(project, token, "ticket/1")
      File.mkdir_p!(Path.join(dir, ".forge/commands"))

      for i <- 1..35, do: File.write!(Path.join(dir, ".forge/commands/c#{i}.sh"), "#{i}\n")

      {:ok, _out} = Git.run(dir, ["add", "."])
      {:ok, _out} = Git.run(dir, ["commit", "--quiet", "-m", "many"])

      assert {out, code} = push(dir, project, token, "HEAD:refs/heads/ticket/1")

      assert code != 0
      assert out =~ "35"
      assert [%{payload: %{"paths" => paths, "count" => 35}}] = refused(ticket)
      assert length(paths) == 30
    end
  end

  # -- helpers ---------------------------------------------------------------------------------

  defp clone!(project, token, branch \\ "main") do
    parent = tmp_dir("clone")
    dir = Path.join(parent, "clone")

    assert {_out, 0} =
             git(parent, [
               "clone",
               "--quiet",
               "--branch",
               branch,
               Url.with_token(project, token),
               dir
             ])

    {:ok, _out} = Git.run(dir, ["config", "user.name", "test"])
    {:ok, _out} = Git.run(dir, ["config", "user.email", "test@forge"])
    dir
  end

  defp clone(project, token) do
    parent = tmp_dir("clone")
    git(parent, ["clone", "--quiet", Url.with_token(project, token), Path.join(parent, "clone")])
  end

  defp commit!(dir, path, content) do
    File.write!(Path.join(dir, path), content <> "\n")
    {:ok, _out} = Git.run(dir, ["add", path])
    {:ok, _out} = Git.run(dir, ["commit", "--quiet", "-m", content])
    {:ok, sha} = Git.run(dir, ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  # Always through an explicit URL carrying the token under test, never through `origin`: the
  # clone's origin embeds whatever token cloned it, which would quietly push as a different
  # credential than the one the test names.
  defp push(dir, project, token, refspec) do
    git(dir, ["push", "--quiet", Url.with_token(project, token), refspec])
  end

  defp force_push(dir, project, token, refspec) do
    git(dir, ["push", "--quiet", "--force", Url.with_token(project, token), refspec])
  end

  defp pushed(ticket),
    do: ticket.id |> Forge.Events.for_ticket() |> Enum.filter(&(&1.type == "branch.pushed"))

  defp curl(url) do
    System.cmd("curl", ["-sS", "--fail-with-body", "-H", Forge.TestOwnerPlug.header(), url],
      stderr_to_stdout: true
    )
  end

  # The status line alone, discarding the body: what a git client reads first.
  defp status(url) do
    {code, 0} =
      System.cmd("curl", [
        "-sS",
        "-H",
        Forge.TestOwnerPlug.header(),
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}",
        url
      ])

    String.to_integer(code)
  end

  # Every request carries its test (`Forge.TestOwnerPlug`), so the endpoint's process sees this
  # test's database connection and settings.
  defp git(dir, args, env \\ []) do
    Forge.Git.spawn_cmd("git", ["-c", "http.extraHeader=" <> Forge.TestOwnerPlug.header() | args],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"GIT_TERMINAL_PROMPT", "0"} | env]
    )
  end
end
