defmodule ForgeWeb.GitTokenReachTest do
  @moduledoc """
  What a fine grained token's git is held to (`docs/design/tokens.md` § Git, ticket 96): a ticket
  token sees only its tickets' branches and the default branch and writes nothing, and a person's
  token is never more than the person is in each project it reaches.

  **Why end to end.** The rules under test are the ones `git http-backend`, `upload-pack`,
  `receive-pack` and the repository's own `pre-receive` apply to a request the platform hands them:
  hidden refs, the protocol version, whether a want is reachable, and the hook's branch discipline. A
  stock `git` and raw requests against the real endpoint are the only way to see that none of them
  has been talked round.
  """

  use Forge.DataCase, tier: :e2e

  import Forge.ForgeFixtures
  import Forge.GitFixtures, only: [seeded_repo: 0, tmp_dir: 1, commit_to: 3]
  import Forge.LfsFixtures, only: [oid: 1]

  alias Forge.Git
  alias Forge.Git.{Tokens, Url}
  alias Forge.Projects.Member

  setup do
    bare = seeded_repo()
    name = "reach#{System.unique_integer([:positive])}"
    {:ok, project} = register_owned!(%{name: name, repo_path: bare, default_branch: "main"})
    {:ok, main} = Git.resolve(bare, "refs/heads/main")

    # Three tickets with a branch each; ticket 3's branch holds a commit no other branch has.
    tickets =
      for n <- 1..3 do
        :ok = Git.create_branch(bare, "ticket/#{n}", main)
        ticket_fixture(%{project: project, number: n, branch: "ticket/#{n}"})
      end

    hidden = commit_to(bare, "ticket/3", %{"hidden.txt" => "only on ticket 3\n"})

    %{project: project, bare: bare, main: main, tickets: tickets, hidden: hidden}
  end

  defp ticket_token!(project, tickets, opts \\ []) do
    defaults = [
      name: "agent",
      reach: :tickets,
      tickets: Enum.map(tickets, & &1.id),
      git: :reader
    ]

    {:ok, secret, row} = Tokens.issue(project, Keyword.merge(defaults, opts))

    {secret, row}
  end

  defp person_token!(user, opts) do
    {:ok, secret, row} = Tokens.issue(user, [name: "ci", reach: :every_project] ++ opts)
    {secret, row}
  end

  describe "a ticket token" do
    test "sees its tickets' branches and the default branch, and no other", c do
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(c.project, [one])

      # The control: a token that reaches the whole project sees every branch, so the absence below
      # is the hiding and not the repository.
      {:ok, whole, _row} = Tokens.issue(c.project, name: "all", git: :reader)
      {all, 0} = git(tmp_dir("ls"), ["ls-remote", Url.with_token(c.project, whole)])
      assert all =~ "refs/heads/ticket/2"

      {out, 0} = git(tmp_dir("ls"), ["ls-remote", Url.with_token(c.project, secret)])
      assert out =~ "refs/heads/main"
      assert out =~ "refs/heads/ticket/1"
      refute out =~ "refs/heads/ticket/2"
      refute out =~ "refs/heads/ticket/3"
      refute out =~ c.hidden
    end

    test "cannot fetch a commit only a hidden branch reaches, under protocol v2", c do
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(c.project, [one])
      dir = init_repo()

      # The control: a token that reaches the whole project fetches it by its sha under v2, so the
      # refusal below is the door and not the client.
      {:ok, whole, _row} = Tokens.issue(c.project, name: "all", git: :reader)
      control = init_repo()

      assert {_out, 0} =
               git(control, [
                 "-c",
                 "protocol.version=2",
                 "fetch",
                 Url.with_token(c.project, whole),
                 c.hidden
               ])

      assert {_out, 0} = git(control, ["cat-file", "-e", c.hidden])

      assert {_out, code} =
               git(dir, [
                 "-c",
                 "protocol.version=2",
                 "fetch",
                 Url.with_token(c.project, secret),
                 c.hidden
               ])

      assert code != 0
      assert {_out, code} = git(dir, ["cat-file", "-e", c.hidden])
      assert code != 0
    end

    test "is refused a want of a hidden commit in a raw protocol v0 request", c do
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(c.project, [one])

      # What a stock client will not send: the want of a commit that no visible ref reaches.
      assert {200, visible} = upload_pack(c.project, secret, c.main)
      assert visible =~ "PACK"

      {status, body} = upload_pack(c.project, secret, c.hidden)
      refute body =~ "PACK"
      assert status != 200 or body =~ "not our ref"
    end

    # Hiding refs holds a read, but `receive-pack` completes a pack against any object the repository
    # holds, hidden branches included, so no check made after it can say a push reaches nothing it
    # should not (three attempts, each closing a shape and leaving another: `tokens.md` § Git). A
    # ticket token's git is read-only. These are raw requests, because a real `git` will not send a
    # commit whose tree it does not hold.
    test "cannot push at all, not even a hand-built commit onto its own branch", c do
      %{project: project, bare: bare, main: main, hidden: hidden} = c
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(project, [one])
      {:ok, whole, _row} = Tokens.issue(project, name: "all", git: :developer)

      {:ok, tree} = Git.run(bare, ["rev-parse", hidden <> "^{tree}"])
      {new, pack} = crafted!(String.trim(tree), [main])

      # The control: a token that reaches the project takes the same commit, so the refusal below is
      # the ticket token's and not the commit's.
      assert {200, taken} = receive_pack(project, whole, main, new, "refs/heads/ticket/2", pack)
      assert taken =~ "ok refs/heads/ticket/2"

      assert {status, refused} =
               receive_pack(project, secret, main, new, "refs/heads/ticket/1", pack)

      assert status == 401
      refute refused =~ "ok refs/heads/ticket/1"
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/ticket/1")
    end

    test "is refused a push from a clone, to its own branch and to the default", c do
      %{project: project, bare: bare, main: main} = c
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(project, [one])
      dir = clone!(project, secret, "ticket/1")
      commit!(dir, "work.txt", "done")

      for ref <- ["refs/heads/ticket/1", "refs/heads/main"] do
        {_out, code} = push(dir, project, secret, "HEAD:#{ref}")
        assert code != 0, "pushed #{ref}"
      end

      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/ticket/1")
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/main")
    end

    test "is refused Git LFS, which a token that reaches the project is not", c do
      [one, _two, _three] = c.tickets
      {secret, _row} = ticket_token!(c.project, [one])
      {:ok, whole, _row} = Tokens.issue(c.project, name: "all", git: :reader)
      object = %{"oid" => oid("x"), "size" => 1}

      assert {200, _body} = lfs_batch(c.project, whole, [object])
      assert {401, _body} = lfs_batch(c.project, secret, [object])
    end
  end

  describe "a person's token" do
    test "pushes are recorded as the person via the token", c do
      %{project: project, tickets: [one | _rest]} = c
      user = member_fixture(project, :member)
      {secret, row} = person_token!(user, git: :developer)
      dir = clone!(project, secret, "ticket/1")
      sha = commit!(dir, "work.txt", "from ci")

      assert {_out, 0} = push(dir, project, secret, "HEAD:refs/heads/ticket/1")

      assert [%{actor: actor, payload: %{"to" => ^sha}}] =
               one.id |> Forge.Events.for_ticket() |> Enum.filter(&(&1.type == "branch.pushed"))

      assert actor == %{
               "kind" => "user",
               "id" => user.id,
               "via" => %{"id" => row.id, "name" => "ci"}
             }
    end

    test "admin git is developer where the person is only a member, admin where they administer",
         c do
      %{project: project, bare: bare, main: main} = c
      member = member_fixture(project, :member)
      admin = member_fixture(project, :admin)
      {member_secret, _row} = person_token!(member, git: :admin)
      {admin_secret, _row} = person_token!(admin, git: :admin)

      dir = clone!(project, member_secret, "main")
      sha = commit!(dir, "work.txt", "done")

      # A member's *admin* token is a developer's: an open ticket's branch, never the default.
      assert {_out, code} = push(dir, project, member_secret, "HEAD:refs/heads/main")
      assert code != 0
      assert {:ok, ^main} = Git.resolve(bare, "refs/heads/main")
      assert {_out, 0} = push(dir, project, member_secret, "HEAD:refs/heads/ticket/2")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/ticket/2")

      # A project admin's fast-forwards it.
      assert {_out, 0} = push(dir, project, admin_secret, "HEAD:refs/heads/main")
      assert {:ok, ^sha} = Git.resolve(bare, "refs/heads/main")
    end

    test "stops opening a project the person has been removed from", c do
      user = member_fixture(c.project, :member)
      {secret, _row} = person_token!(user, git: :reader)

      assert {_out, 0} = clone(c.project, secret)

      Repo.delete_all(from m in Member, where: m.user_id == ^user.id)

      assert {_out, code} = clone(c.project, secret)
      assert code != 0
    end
  end

  # --- A stock git, and raw requests for what it will not send ----------------------------------

  defp git(dir, args, env \\ []) do
    Forge.Git.spawn_cmd("git", ["-c", "http.extraHeader=" <> Forge.TestOwnerPlug.header() | args],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"GIT_TERMINAL_PROMPT", "0"} | env]
    )
  end

  defp init_repo do
    dir = tmp_dir("fetch")
    {_out, 0} = git(dir, ["init", "--quiet"])
    dir
  end

  defp clone!(project, secret, branch) do
    parent = tmp_dir("clone")
    dir = Path.join(parent, "clone")

    assert {_out, 0} =
             git(parent, [
               "clone",
               "--quiet",
               "--branch",
               branch,
               Url.with_token(project, secret),
               dir
             ])

    {:ok, _out} = Git.run(dir, ["config", "user.name", "test"])
    {:ok, _out} = Git.run(dir, ["config", "user.email", "t@forge"])
    dir
  end

  defp clone(project, secret) do
    parent = tmp_dir("clone")
    git(parent, ["clone", "--quiet", Url.with_token(project, secret), Path.join(parent, "clone")])
  end

  defp commit!(dir, path, content) do
    File.write!(Path.join(dir, path), content <> "\n")
    {:ok, _out} = Git.run(dir, ["add", path])
    {:ok, _out} = Git.run(dir, ["commit", "--quiet", "-m", content])
    {:ok, sha} = Git.run(dir, ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  # Always through an explicit URL carrying the token under test, never through `origin`.
  defp push(dir, project, secret, refspec),
    do: git(dir, ["push", "--quiet", Url.with_token(project, secret), refspec])

  defp request(project, path, secret, body, headers) do
    response =
      Req.request!(
        method: :post,
        url: Url.for(project) <> path,
        headers: [{"x-forge-test-owner", Forge.TestOwnerPlug.value()} | headers],
        body: body,
        auth: {:basic, "forge:" <> secret},
        retry: false,
        decode_body: false,
        redirect: false
      )

    {response.status, response.body}
  end

  # A protocol v0 `upload-pack` request for one commit: `want`, flush, `done`.
  defp upload_pack(project, secret, sha) do
    body = pkt("want #{sha} side-band-64k ofs-delta\n") <> "0000" <> pkt("done\n")

    request(project, "/git-upload-pack", secret, body, [
      {"content-type", "application/x-git-upload-pack-request"}
    ])
  end

  defp pkt(line),
    do: Base.encode16(<<byte_size(line) + 4::16>>, case: :lower) <> line

  # One commit with the tree and parents named, in a pack of its own, made without the objects it
  # names: `hash-object --literally` writes it unchecked and `pack-objects` packs what it is told.
  defp crafted!(tree, parents) do
    dir = init_repo()

    text =
      "tree #{tree}\n" <>
        Enum.map_join(parents, &"parent #{&1}\n") <>
        "author t <t@forge> 0 +0000\ncommitter t <t@forge> 0 +0000\n\ncrafted\n"

    File.write!(Path.join(dir, "commit.txt"), text)
    {:ok, sha} = Git.run(dir, ["hash-object", "-t", "commit", "-w", "--literally", "commit.txt"])
    sha = String.trim(sha)

    {_out, 0} =
      Forge.Git.spawn_cmd("sh", ["-c", "echo #{sha} | git pack-objects --stdout > pack.bin"],
        cd: dir,
        stderr_to_stdout: true
      )

    {sha, File.read!(Path.join(dir, "pack.bin"))}
  end

  defp receive_pack(project, secret, old, new, ref, pack) do
    body = pkt("#{old} #{new} #{ref}\0report-status\n") <> "0000" <> pack

    request(project, "/git-receive-pack", secret, body, [
      {"content-type", "application/x-git-receive-pack-request"}
    ])
  end

  defp lfs_batch(project, secret, objects) do
    body = Jason.encode!(%{"operation" => "download", "objects" => objects})

    request(project, "/info/lfs/objects/batch", secret, body, [
      {"content-type", "application/vnd.git-lfs+json"}
    ])
  end
end
