defmodule ForgeWeb.RepoCommitLiveTest do
  @moduledoc """
  One commit of a project's repository, on its own page.

  Three things are worth a test: a commit is drawn against its own parent and not against
  something else, the repository's *first* commit opens at all — it has no parent, which is the
  case a naive `sha^` fails on — and a sha the repository does not hold is a miss rather than
  an exception of some other shape. And what the header says of it (`10e`): its author, the
  parent it is read against, and the size of the change.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.GitFixtures
  import Forge.LfsFixtures
  import ForgeWeb.FilesHelpers
  import Phoenix.LiveViewTest

  alias Forge.{Git, Projects}

  setup :register_and_log_in_user

  setup %{user: user} do
    repos = node_repos_dir()
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :repos_dir, repos))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Jobs, original) end)

    {:ok, project} =
      Projects.register(
        %{name: "proj-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    %{project: project, repo: Projects.repo_path(project)}
  end

  test "a non-member gets the miss a project that does not exist gets", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    {:ok, head} = Git.resolve(repo, "refs/heads/main")
    outsider = user_fixture()
    Forge.ForgeFixtures.join!(Forge.ForgeFixtures.project_fixture(), outsider)

    assert_raise Ecto.NoResultsError, fn ->
      conn
      |> log_in_user(outsider)
      |> live(~p"/projects/#{project.name}/repo/commits/#{head}")
    end
  end

  test "a commit draws its own change, against its parent", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    head = commit_to(repo, "main", %{"score.txt" => "high\n"}, "keep the high score")

    {:ok, view, html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")

    assert html =~ "keep the high score"
    # The same file list a ticket's Changes draws, its row opening the patch in place — which
    # is only this one line if the base was the parent: against the empty tree every seeded
    # file would be added too.
    refute has_element?(view, "#commit-files .diff-line--add")
    open_row(view, "score.txt", "#commit-files")
    assert has_element?(view, ~s|#commit-files li[data-path="score.txt"] .diff-line--add|, "high")
    refute has_element?(view, ~s|#commit-files li[data-path="README.md"]|)
  end

  # A commit is the project's repository read closer (`ui.md` § The bottom strip: a project, its
  # repository and its settings), so it carries the project's strip, from the project's builder.
  test "the strip is the project's views", %{conn: conn, project: project, repo: repo} do
    {:ok, head} = Git.resolve(repo, "refs/heads/main")
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")

    for key <- ~w(tickets merge chats proposals) do
      assert has_element?(view, ~s|#tab-#{key}[href="/projects/#{project.name}?view=#{key}"]|)
    end

    # The backlog is a page of its own.
    assert has_element?(view, ~s|#tab-backlog[href="/projects/#{project.name}/backlog"]|)

    # At most five tabs: Workflow is not in the phone's strip (`ui.md` § The bottom strip).
    refute has_element?(view, "#tab-workflow")
  end

  test "the header names the author, the parent and the size of the change", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    {:ok, parent} = Git.resolve(repo, "refs/heads/main")
    head = commit_to(repo, "main", %{"a.txt" => "1\n2\n", "b.txt" => "3\n"}, "two files")

    {:ok, view, _html} =
      live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}?branch=main&page=2")

    assert has_element?(view, "#commit-author", "t")
    assert has_element?(view, "#commit-size", "2 files")
    assert has_element?(view, "#commit-size .ui-diffstat", "+3")

    # The parent is a link to its own page, carrying the same origin so its back row still
    # returns to the page the reader started from.
    href =
      view
      |> element("#commit-parent", String.slice(parent, 0, 12))
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("href")
      |> hd()
      |> URI.parse()

    assert href.path == ~p"/projects/#{project.name}/repo/commits/#{parent}"

    assert URI.decode_query(href.query) == %{
             "branch" => "main",
             "tab" => "commits",
             "page" => "2"
           }
  end

  # No parent to diff against, which is the case `sha^` cannot resolve. The empty tree stands
  # in, so the first commit in a repository opens like any other.
  # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
  @tag tier: :e2e
  test "the repository's root commit opens against the empty tree", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    {:ok, root} = Git.resolve(repo, "refs/heads/main")
    assert {:error, :no_parent} = Git.parent(repo, root)

    {:ok, view, html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{root}")

    assert html =~ "seed"
    assert has_element?(view, ~s|#commit-files li[data-path="README.md"]|)
    assert has_element?(view, ~s|#commit-files li[data-path=".forge/workflow.yml"]|)
    # No parent to name, and no link to one.
    assert has_element?(view, "span#commit-parent", "root commit")
  end

  test "a sha the repository does not hold is a miss", %{conn: conn, project: project} do
    # Valid hex with nothing behind it reaches git and misses; everything else is refused by
    # the shape of the address before git is reached at all.
    for sha <- [String.duplicate("b", 40), "not-a-sha", "main", "HEAD", "abc", "ABCDEF12"] do
      assert_raise Ecto.NoResultsError, fn ->
        live(conn, ~p"/projects/#{project.name}/repo/commits/#{sha}")
      end
    end
  end

  # Every commit on every branch of every project is reachable from this page, so a commit
  # touching a latin-1 source file is a 200 whose body is not valid UTF-8 — and the first patch
  # pushed over the socket after it raises inside the socket's own process.
  test "a commit whose patch is not UTF-8 is served as valid UTF-8", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    head = commit_to(repo, "main", %{"latin1.ex" => "def caf" <> <<0xE9>> <> ", do: :ok\n"})

    {:ok, view, html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")

    assert String.valid?(html)
    assert html =~ "latin1.ex"

    # Its patch is read when its row is opened, and drawn with the byte that is not text as U+FFFD
    # and a note saying so — in what goes out over the socket too.
    opened = open_row(view, "latin1.ex", "#commit-files")
    assert String.valid?(opened)
    assert opened =~ "This file is not UTF-8"
    assert has_element?(view, "#commit-files .diff-line--add", "def caf\u{FFFD}, do: :ok")
    assert {:ok, _json} = Jason.encode(opened)
  end

  # The same bytes through the commit page, where the patch guard fires correctly and the
  # filename went out anyway.
  test "a commit touching a file whose name is not text is served as valid UTF-8", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    raw = "caf" <> <<0xE9>> <> ".txt"
    head = commit_to(repo, "main", %{raw => "latin\n"})

    {:ok, _view, html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")

    assert String.valid?(html)
    assert html =~ ~s(caf\\351.txt)
    refute html =~ raw
  end

  test "the header names the commit short, as every other sha in the product is named", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    {:ok, head} = Git.resolve(repo, "refs/heads/main")

    {:ok, _view, html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")

    assert html =~ String.slice(head, 0, 12)
    refute html =~ head
  end

  test "the back link carries the branch and the page it was opened from", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    {:ok, main} = Git.resolve(repo, "refs/heads/main")
    :ok = Git.create_branch(repo, "ticket/7", main)
    head = commit_to(repo, "ticket/7", %{"a.txt" => "a\n"})

    {:ok, view, _html} =
      live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}?branch=ticket/7&page=3")

    came_from =
      ~p"/projects/#{project.name}/repo?#{[branch: "ticket/7", tab: "commits", page: 3]}"

    assert has_element?(view, ~s|a[href="#{came_from}"]|)

    # A file's history comes back to that history.
    {:ok, from_history, _html} =
      live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}?branch=ticket/7&path=a.txt")

    history =
      ~p"/projects/#{project.name}/repo?#{[branch: "ticket/7", tab: "commits", path: "a.txt"]}"

    assert has_element?(from_history, ~s|#commit-back[href="#{history}"]|)

    # A wide screen's open file, and the view it was open on, come back too (r2 L3).
    {:ok, beside_file, _html} =
      live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}?tab=files&file=a.txt")

    open = ~p"/projects/#{project.name}/repo?#{[tab: "files", file: "a.txt"]}"
    assert has_element?(beside_file, ~s|#commit-back[href="#{open}"]|)

    # And nothing invented when there was nowhere in particular to go back to.
    {:ok, plain, _html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")
    top = ~p"/projects/#{project.name}/repo?#{[tab: "commits"]}"
    assert has_element?(plain, ~s|a[href="#{top}"]|)
  end

  # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
  @tag tier: :e2e
  test "a commit lists an LFS file as LFS with its sizes, added, modified and removed", %{
    conn: conn,
    project: project,
    repo: repo
  } do
    commit_sized_pointers_to(repo, "main", %{
      "kept.bin" => {"K1", 1_048_576},
      "gone.bin" => {"G1", 3_145_728}
    })

    commit_sized_pointers_to(
      repo,
      "main",
      %{"kept.bin" => {"K2", 1_468_006}, "new.bin" => {"N1", 2048}}
    )

    head = commit_to(repo, "main", %{"gone.bin" => nil}, "drop it")

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}/repo/commits/#{head}")
    assert has_element?(view, ~s|li[data-path="gone.bin"] [data-lfs]|, "LFS · 3 MB")
    refute has_element?(view, ~s|li[data-path="gone.bin"] [data-lfs]|, "→")

    {:ok, view, _html} =
      live(conn, ~p"/projects/#{project.name}/repo/commits/#{previous(repo, head)}")

    assert has_element?(view, ~s|li[data-path="kept.bin"] [data-lfs]|, "LFS · 1 MB → 1.4 MB")
    assert has_element?(view, ~s|li[data-path="new.bin"] [data-lfs]|, "LFS · 2 KB")
    refute has_element?(view, ~s|li[data-path="new.bin"] [data-lfs]|, "→")

    # No patch of a pointer, no counts for it, and none of its pointers' lines in the commit's own
    # totals: a pointer's text is not what the commit did.
    assert has_element?(view, "#commit-size .ui-diffstat", "+0")
    refute render(view) =~ "oid sha256"
    refute has_element?(view, ~s|li[data-path="new.bin"] details|)
    refute has_element?(view, ~s|li[data-path="new.bin"] .ui-diffstat|)
  end

  defp previous(repo, head) do
    {:ok, sha} = Git.run(repo, ["rev-parse", head <> "~1"])
    String.trim(sha)
  end
end
