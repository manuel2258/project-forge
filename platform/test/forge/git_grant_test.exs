defmodule Forge.GitGrantTest do
  @moduledoc """
  What a grant's git access lends a job at the git door (`docs/design/tokens.md` § A job's access,
  `docs/design/git-hosting.md` § The default-branch token): the refs the pre-receive hook is told it
  may write (`Forge.Git.Tokens.allowed_refs/2`), and what the door lets a presented secret do
  (`authorise/3`). The rules: a job always holds its own branch; a grant's git is added on top, only
  where the grant reaches, and never past its granter; *admin* — the one grant that moves the
  default branch — only where the granter is an admin of that project, checked on every use.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.Git.Tokens
  alias Forge.{Grants, Jobs, Repo}
  alias Forge.Jobs.Job
  alias Forge.Projects.Member
  alias Forge.Tokens.Areas

  setup do
    project = project_fixture()
    own = ticket_fixture(%{project: project, branch: "ticket/1"})
    sibling = ticket_fixture(%{project: project, branch: "ticket/2"})
    admin = member_fixture(project, :admin)
    member = member_fixture(project, :member)

    job =
      job_fixture(%{ticket: own})
      |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
      |> Repo.update!()

    {:ok, secret, _row} = Tokens.issue_for_job(job, own, project)

    %{
      project: project,
      own: own,
      sibling: sibling,
      admin: admin,
      member: member,
      job: job,
      secret: secret
    }
  end

  defp grant!(ctx, user, git, extra \\ %{}) do
    params =
      Map.merge(
        %{reach: :project, projects: [], areas: Areas.build(%{}), git: git, git_ticket_id: nil},
        extra
      )

    {:ok, _grant, nil, _replaced} = Grants.grant(ctx.job, user, params)
  end

  defp token(ctx) do
    {:ok, token} = Tokens.authorise(ctx.secret, ctx.project, :read)
    token
  end

  defp refs(ctx), do: Tokens.allowed_refs(token(ctx), ctx.project)

  defp own_refs(ctx), do: ["refs/heads/ticket/1", "refs/forge/kept/#{ctx.job.id}"]

  test "before a grant a job may write its own branch and the place its kept work goes", ctx do
    assert refs(ctx) == own_refs(ctx)
    refute Tokens.default_ref(ctx.project) in refs(ctx)
  end

  test "a reader grant adds no ref to write", ctx do
    grant!(ctx, ctx.member, :reader)
    assert refs(ctx) == own_refs(ctx)
  end

  test "a branch grant adds that one ticket's branch and no other", ctx do
    grant!(ctx, ctx.member, :branch, %{git_ticket_id: ctx.sibling.id})
    assert refs(ctx) == own_refs(ctx) ++ ["refs/heads/ticket/2"]
  end

  test "a developer grant adds every open ticket's branch, never the default", ctx do
    grant!(ctx, ctx.member, :developer)
    assert Enum.sort(refs(ctx)) == Enum.sort(own_refs(ctx) ++ ["refs/heads/ticket/2"])
    refute Tokens.default_ref(ctx.project) in refs(ctx)
  end

  # **The one grant that moves the default branch**: the mutation that matters is dropping the
  # granter's role from `Guard.granted_git/2`, which this and the next test then both fail.
  test "an admin grant by a project admin adds the default branch", ctx do
    grant!(ctx, ctx.admin, :admin)
    assert Tokens.default_ref(ctx.project) in refs(ctx)
  end

  test "an admin grant is only developer once its granter stops being an admin", ctx do
    grant!(ctx, ctx.admin, :admin)
    assert Tokens.default_ref(ctx.project) in refs(ctx)

    Repo.update_all(
      from(m in Member, where: m.user_id == ^ctx.admin.id and m.project_id == ^ctx.project.id),
      set: [role: :member]
    )

    refs = refs(ctx)
    refute Tokens.default_ref(ctx.project) in refs
    assert "refs/heads/ticket/2" in refs
  end

  test "a grant's git goes with its granter: removed, the job holds only its own branch", ctx do
    grant!(ctx, ctx.member, :developer)
    assert "refs/heads/ticket/2" in refs(ctx)

    Repo.delete_all(from(m in Member, where: m.user_id == ^ctx.member.id))

    assert refs(ctx) == own_refs(ctx)
  end

  test "a withdrawn grant's git is gone at the next push", ctx do
    grant!(ctx, ctx.member, :developer)
    {:ok, _} = Grants.withdraw(ctx.job, ctx.member)
    assert refs(ctx) == own_refs(ctx)
  end

  test "a grant that reaches another project gives its git there, and a plain one does not",
       ctx do
    other = project_fixture()
    ticket_fixture(%{project: other, branch: "ticket/1"})
    join!(other, ctx.member, :member)

    assert :error = Tokens.authorise(ctx.secret, other, :read)

    grant!(ctx, ctx.member, :reader, %{reach: :projects, projects: [other.id]})
    assert {:ok, _token} = Tokens.authorise(ctx.secret, other, :read)
    assert :error = Tokens.authorise(ctx.secret, other, :write)

    grant!(ctx, ctx.member, :developer, %{reach: :projects, projects: [other.id]})
    assert {:ok, token} = Tokens.authorise(ctx.secret, other, :write)
    assert Tokens.allowed_refs(token, other) == ["refs/heads/ticket/1"]
  end

  test "a job's own branch survives its granter leaving the project", ctx do
    grant!(ctx, ctx.member, :reader)
    Repo.delete_all(from(m in Member, where: m.user_id == ^ctx.member.id))

    assert {:ok, _token} = Tokens.authorise(ctx.secret, ctx.project, :write)
    assert refs(ctx) == own_refs(ctx)
  end

  test "a job that has finished holds no grant's git", ctx do
    grant!(ctx, ctx.member, :developer)

    ctx.job
    |> Job.progress_changeset(%{status: :finished, outcome: :converged})
    |> Repo.update!()

    assert refs(ctx) == own_refs(ctx)
    assert Jobs.get!(ctx.job.id).status == :finished
  end
end
