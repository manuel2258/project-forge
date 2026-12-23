defmodule ForgeWeb.ChangesByFileTest do
  @moduledoc """
  A change read file by file (`docs/design/ui.md` § Changes), through the repository's commit page,
  which draws the same table and the same whole-file view a ticket's Changes and a conversation's do.

  Two things are held here. **A row reads its own patch when it is opened and nothing else**: the
  list is drawn without any, a stale or foreign `open` does nothing, a file past a bound is a link
  and not a patch, and a table holds a bounded amount open. **The whole-file view reads a slice at a
  time**: 400 rows where it opens, 400 more as the reader scrolls either way, 1,600 at most in the
  page, whatever the file's length, with the removed lines put back on its Diff side.

  The bounds are small ones a test sets for its own processes (`ForgeWeb.Diff.max_patch_lines/0` and
  the others); the file sizes of the whole-file tests are the real ones.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.GitFixtures
  import ForgeWeb.FilesHelpers
  import Phoenix.LiveViewTest

  alias Forge.{Git, Projects}
  alias ForgeWeb.Diff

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

  defp small(bounds), do: ForgeTest.Config.put(:forge, Diff, bounds)

  defp commit_page(project, sha, query \\ []),
    do: ~p"/projects/#{project.name}/repo/commits/#{sha}?#{query}"

  defp lines(count, prefix \\ "line"),
    do: Enum.map_join(1..count, "\n", &"#{prefix} #{&1}") <> "\n"

  describe "a row of the Files table" do
    test "is read when it is opened, and only that row", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"a.txt" => "alpha\n", "b.txt" => "beta\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      refute has_element?(view, "#commit-files .diff-line")
      assert has_element?(view, ~s|#commit-files li[data-path="a.txt"]|)
      assert has_element?(view, ~s|#commit-files li[data-path="b.txt"]|)

      open_row(view, "a.txt", "#commit-files")

      assert has_element?(view, ~s|#commit-files li[data-path="a.txt"] .diff-line--add|, "alpha")
      refute has_element?(view, ~s|#commit-files li[data-path="b.txt"] .diff-line|)
      refute has_element?(view, "#commit-files .diff-line", "beta")
    end

    test "is forgotten when it is closed", %{conn: conn, project: project, repo: repo} do
      head = commit_to(repo, "main", %{"a.txt" => "alpha\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      open_row(view, "a.txt", "#commit-files")
      assert has_element?(view, "#commit-files .diff-line--add")
      assert has_element?(view, ~s|#commit-files details[data-loaded]|)

      close_row(view, "a.txt", "#commit-files")
      refute has_element?(view, "#commit-files .diff-line")
      refute has_element?(view, ~s|#commit-files details[data-loaded]|)
    end

    # The branch can move between the reader's tap and the event: the pair of commits an `open`
    # names is the one the list was drawn at, and one that is not is a patch of another change.
    test "ignores an open at another pair of commits", %{conn: conn, project: project, repo: repo} do
      head = commit_to(repo, "main", %{"a.txt" => "alpha\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      %{"base" => base, "head" => ^head} = pair(view, "#commit-files")
      other = String.duplicate("a", 40)

      for stale <- [%{"base" => other, "head" => head}, %{"base" => base, "head" => other}] do
        render_hook(element(view, "#commit-files"), "open", Map.put(stale, "path", "a.txt"))
        refute has_element?(view, "#commit-files .diff-line")
      end

      open_row(view, "a.txt", "#commit-files")
      assert has_element?(view, "#commit-files .diff-line--add")
    end

    test "ignores a path the list does not hold, and a row that does not open", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"logo.png" => <<0, 1, 2, 0, 255>>, "a.txt" => "alpha\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      for path <- ["logo.png", "README.md", "../README.md", "nope.txt", ""] do
        open_row(view, path, "#commit-files")
        refute has_element?(view, "#commit-files .diff-line"), path
      end

      assert render(view) =~ "binary"
    end

    test "is not asked for with something that is not a path", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"a.txt" => "alpha\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))
      list = element(view, "#commit-files")

      render_hook(list, "open", %{"path" => 5, "base" => "x", "head" => "y"})
      render_hook(list, "open", %{"nothing" => "here"})
      render_hook(list, "close", %{"path" => ["a.txt"]})
      assert has_element?(view, ~s|#commit-files li[data-path="a.txt"]|)
    end

    # A hunk of a patch is numbered by its new side and carries its own Ask, as before.
    test "draws its patch tinted and numbered", %{conn: conn, project: project, repo: repo} do
      work = commit_to(repo, "main", %{"m.txt" => "one\ntwo\nthree\n"}, "base")
      head = commit_to(repo, "main", %{"m.txt" => "one\nTWO\nthree\n"}, "edit")
      assert work != head
      {:ok, view, _html} = live(conn, commit_page(project, head))

      open_row(view, "m.txt", "#commit-files")

      assert has_element?(view, "#commit-files .diff-line--del .diff-text", "two")
      assert has_element?(view, "#commit-files .diff-line--add .diff-text", "TWO")
      assert has_element?(view, "#commit-files .diff-hunk[data-hunk=\"1\"]")

      assert has_element?(view, "#commit-files [data-code-kind=patch]")
    end
  end

  describe "a file past the bound" do
    test "is a link to its whole file and not a patch, at the edge of the bound", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      small(max_patch_lines: 5)

      head =
        commit_to(repo, "main", %{
          "at.txt" => lines(5),
          "over.txt" => lines(6)
        })

      {:ok, view, _html} = live(conn, commit_page(project, head))

      assert has_element?(view, ~s|#commit-files li[data-path="at.txt"] details|)
      refute has_element?(view, ~s|#commit-files li[data-path="at.txt"] [data-past-bound]|)

      refute has_element?(view, ~s|#commit-files li[data-path="over.txt"] details|)

      assert has_element?(
               view,
               ~s|#commit-files li[data-path="over.txt"] [data-past-bound]|,
               "Too large to show here"
             )

      href =
        view
        |> element(~s|#commit-files li[data-path="over.txt"] [data-past-bound] a|)
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("href")
        |> List.first()

      assert href =~ "whole=over.txt"
      assert href =~ "side=diff"

      # Asked for anyway, it is not read.
      open_row(view, "over.txt", "#commit-files")
      refute has_element?(view, "#commit-files .diff-line")
    end

    test "has no limit on the change as a whole: a table of past-bound files still opens the rest",
         %{
           conn: conn,
           project: project,
           repo: repo
         } do
      small(max_patch_lines: 3)
      files = Map.new(1..40, &{"big/#{&1}.txt", lines(10)}) |> Map.put("small.txt", "s\n")
      head = commit_to(repo, "main", files)
      {:ok, view, _html} = live(conn, commit_page(project, head))

      assert view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("[data-past-bound]")
             |> length() == 40

      open_row(view, "small.txt", "#commit-files")
      assert has_element?(view, ~s|#commit-files li[data-path="small.txt"] .diff-line--add|)
    end

    test "is a patch too large to read when it is past the byte bound, with the same link", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      small(max_patch_bytes: 200)
      head = commit_to(repo, "main", %{"wide.txt" => String.duplicate("x", 500) <> "\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      open_row(view, "wide.txt", "#commit-files")

      assert has_element?(view, "#commit-files [data-too-large]", "too large to show here")
      assert has_element?(view, "#commit-files [data-too-large] a", "Read it whole")
      refute has_element?(view, "#commit-files .diff-line")
    end
  end

  describe "a table's open patches" do
    test "are bounded: past the budget the earliest opened is closed", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      small(max_open_bytes: 400)

      head =
        commit_to(repo, "main", %{
          "a.txt" => String.duplicate("a", 250) <> "\n",
          "b.txt" => String.duplicate("b", 250) <> "\n"
        })

      {:ok, view, _html} = live(conn, commit_page(project, head))

      open_row(view, "a.txt", "#commit-files")
      assert has_element?(view, ~s|#commit-files li[data-path="a.txt"] .diff-line--add|)

      open_row(view, "b.txt", "#commit-files")
      assert_push_event(view, "diff:close", %{id: "commit-files", path: "a.txt"})
      refute has_element?(view, ~s|#commit-files li[data-path="a.txt"] .diff-line|)
      assert has_element?(view, ~s|#commit-files li[data-path="b.txt"] .diff-line--add|)
    end

    test "keep the one just opened, however large it is", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      small(max_open_bytes: 10)
      head = commit_to(repo, "main", %{"a.txt" => String.duplicate("a", 250) <> "\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      open_row(view, "a.txt", "#commit-files")
      assert has_element?(view, "#commit-files .diff-line--add")
    end
  end

  describe "a patch that is not UTF-8" do
    test "is drawn with U+FFFD and a note, to the page and to the socket", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"l.ex" => "def caf" <> <<0xE9>> <> ", do: :ok\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head))

      html = open_row(view, "l.ex", "#commit-files")

      assert has_element?(view, "#commit-files [data-not-utf8]")
      assert html =~ "caf\u{FFFD}"
      assert {:ok, _json} = Jason.encode(html)
    end
  end

  describe "the whole file" do
    test "opens at its first slice of 400 rows, of a file of any size", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"big.txt" => lines(2_500)})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "big.txt"))

      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} [data-line="1"]|, "line 1")
      assert has_element?(view, ~s|#{rows} [data-line="400"]|, "line 400")
      refute has_element?(view, ~s|#{rows} [data-line="401"]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="bottom"]|)
      refute has_element?(view, ~s|#commit-file-view [data-edge="top"]|)
    end

    test "reads the next slice on `next`, keeps 1,600 rows and drops the earliest", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"big.txt" => lines(2_500)})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "big.txt"))

      for _ <- 1..4, do: next(view)

      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} [data-line="2000"]|)
      assert has_element?(view, ~s|#{rows} [data-line="401"]|)
      refute has_element?(view, ~s|#{rows} [data-line="400"]|)
      refute has_element?(view, ~s|#{rows} [data-line="1"]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="top"]|)

      count =
        view
        |> element(rows)
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.find(".code-line")
        |> length()

      assert count == 1_600
    end

    test "reads the slice before on `prev`, and drops the rows at the other end", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"big.txt" => lines(2_500)})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "big.txt"))
      for _ <- 1..4, do: next(view)

      render_hook(element(view, "#commit-file-view"), "prev", %{"window" => window(view)})

      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} [data-line="1"]|)
      assert has_element?(view, ~s|#{rows} [data-line="1600"]|)
      refute has_element?(view, ~s|#{rows} [data-line="1601"]|)
      refute has_element?(view, ~s|#commit-file-view [data-edge="top"]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="bottom"]|)
    end

    test "answers a request for a slice only in the window it was asked in", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"big.txt" => lines(2_500)})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "big.txt"))
      view_el = element(view, "#commit-file-view")

      render_hook(view_el, "next", %{"window" => window(view) + 1})
      render_hook(view_el, "prev", %{"window" => window(view)})
      render_hook(view_el, "next", %{"window" => "x"})

      refute has_element?(view, ~s|#commit-file-view-rows [data-line="401"]|)
    end

    # The end of a very long file: the last window is short, has no bottom edge, and nothing past
    # the file's end is made up.
    # A 250,000-line commit and read: a loaded machine took more than ExUnit's 60 s.
    @tag timeout: 300_000
    test "opens at the line the reader was at, near the end of a file of 250,000 lines", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"huge.txt" => lines(250_000)})

      {:ok, view, _html} =
        live(conn, commit_page(project, head, whole: "huge.txt", at: 249_990, off: 12))

      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} [data-line="249990"]|, "line 249990")
      assert has_element?(view, ~s|#{rows} [data-line="250000"]|, "line 250000")
      refute has_element?(view, ~s|#{rows} [data-line="250001"]|)
      refute has_element?(view, ~s|#{rows} [data-line="1"]|)
      refute has_element?(view, ~s|#commit-file-view [data-edge="bottom"]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="top"]|)
      assert has_element?(view, ~s|#commit-file-view[data-off="12"]|)
    end

    test "marks nothing and opens nowhere for an address with no place", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"a.txt" => lines(3)})

      {:ok, view, _html} =
        live(conn, commit_page(project, head, whole: "a.txt", at: "x", off: "99999999"))

      refute has_element?(view, "#commit-file-view[data-off]")
      assert has_element?(view, ~s|#commit-file-view-rows [data-line="1"]|)
    end

    test "File draws the new file with the added lines tinted; Diff puts the removed ones back",
         %{
           conn: conn,
           project: project,
           repo: repo
         } do
      commit_to(repo, "main", %{"m.txt" => "one\ntwo\nthree\nfour\n"}, "base")
      head = commit_to(repo, "main", %{"m.txt" => "one\nTWO\nTWO2\nthree\nfour\n"}, "edit")

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "m.txt"))
      refute has_element?(view, "#commit-file-view-rows .code-line--del")
      assert has_element?(view, ~s|#commit-file-view-rows [data-line="2"].code-line--add|, "TWO")
      assert has_element?(view, ~s|#commit-file-view-rows [data-line="3"].code-line--add|, "TWO2")
      refute has_element?(view, ~s|#commit-file-view-rows [data-line="1"].code-line--add|)
      assert has_element?(view, "#wf-side-file[aria-current=page]")

      {:ok, view, html} = live(conn, commit_page(project, head, whole: "m.txt", side: "diff"))
      assert has_element?(view, "#commit-file-view-rows .code-line--del", "two")
      assert has_element?(view, "#wf-side-diff[aria-current=page]")

      # The removed line is put back before the lines that replaced it.
      [removed, replaced] = [position(html, "code-line--del"), position(html, "code-line--add")]
      assert removed < replaced
    end

    test "the switch keeps the file, and carries the side in the address", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"m.txt" => "one\n"})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "m.txt"))

      href =
        view
        |> element("#wf-side-diff")
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("href")
        |> hd()

      assert href =~ "whole=m.txt"
      assert href =~ "side=diff"
    end

    test "Diff opens at the first change, with a few rows above it", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      commit_to(repo, "main", %{"m.txt" => lines(3_000)}, "base")
      edited = String.replace(lines(3_000), "line 1500\n", "line CHANGED\n")
      head = commit_to(repo, "main", %{"m.txt" => edited}, "edit")

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "m.txt", side: "diff"))

      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} .code-line--del|, "line 1500")
      assert has_element?(view, ~s|#{rows} .code-line--add|, "line CHANGED")
      # The first rows are around the change, not the start of the file.
      refute has_element?(view, ~s|#{rows} [data-line="1"]|)
      assert has_element?(view, ~s|#commit-file-view[data-focus]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="top"]|)
    end

    test "a deleted file is said to be, and its lines are on Diff", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      base = commit_to(repo, "main", %{"gone.txt" => "bye\n"}, "add")
      head = commit_to(repo, "main", %{"gone.txt" => nil}, "remove")
      assert base != head

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "gone.txt"))
      assert has_element?(view, "#commit-file-view [data-deleted]", "This change deletes")

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "gone.txt", side: "diff"))
      assert has_element?(view, "#commit-file-view-rows .code-line--del", "bye")
      refute has_element?(view, "#commit-file-view [data-deleted]")
    end

    test "says what it cannot draw, and draws no rows", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"logo.png" => <<0, 1, 2, 0, 255>>})

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "logo.png"))
      assert has_element?(view, "#commit-file-view", "logo.png is not text this page can draw")
      refute has_element?(view, "#commit-file-view-rows")

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "nope.txt"))
      assert has_element?(view, "#commit-file-view", "is in neither of the two commits")
      refute has_element?(view, "#commit-file-view-rows")
    end

    test "draws a file that is not UTF-8 with U+FFFD and says so", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"l.ex" => "def caf" <> <<0xE9>> <> ", do: :ok\n"})
      {:ok, view, html} = live(conn, commit_page(project, head, whole: "l.ex"))

      assert String.valid?(html)
      assert has_element?(view, "#commit-file-view [data-not-utf8]")
      assert has_element?(view, "#commit-file-view-rows", "caf\u{FFFD}")
      assert {:ok, _json} = Jason.encode(render(view))
    end

    test "cuts a line of any length where the page reads it, and says so", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      huge = String.duplicate("x", 3_000_000)
      head = commit_to(repo, "main", %{"min.js" => "var a;\n" <> huge <> "\nvar b;\n"})
      {:ok, view, html} = live(conn, commit_page(project, head, whole: "min.js"))

      assert has_element?(view, ~s|#commit-file-view-rows [data-line="3"]|, "var b;")
      assert has_element?(view, ~s|#commit-file-view-rows [data-line="2"]|, "[line cut here]")
      # The line is what the page keeps of it and a mark, not three million characters.
      assert byte_size(html) < 100_000
    end

    # The rows of a list carry a name git quotes as `Forge.Git.printable_path/1` writes it; the
    # page read it back as it was, or the file was "in neither of the two commits".
    test "opens a file whose name git quotes, from the name its row carries", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      for name <- ["tab\tname.txt", "\"quoted\".txt", "caf" <> <<0xE9>> <> ".txt"] do
        head = commit_to(repo, "main", %{name => "inside #{String.length(name)}\nnext\n"})
        shown = Git.printable_path(name)
        assert shown != name

        {:ok, view, _html} = live(conn, commit_page(project, head, whole: shown))
        assert has_element?(view, "#commit-file-view-rows", "inside"), shown
        refute has_element?(view, "#commit-file-view", "neither of the two commits")

        # The colouring's context is read from the same name, as the page's own reads are.
        render_hook(element(view, "#commit-file-view"), "context", %{"before" => 2})
        assert_reply(view, %{first: 1, lines: ["inside " <> _length]})
      end
    end

    # A window of only removed lines that ends where the removed lines end has read no line of the
    # new file to say whether one follows; the file's own lines come after them.
    test "Diff goes on from a window of removed lines only, to the lines after them", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      numbered = fn numbers -> Enum.map_join(numbers, &"line #{&1}\n") end
      commit_to(repo, "main", %{"gap.txt" => numbered.(1..900)}, "base")
      head = commit_to(repo, "main", %{"gap.txt" => numbered.(Enum.concat(1..40, 801..900))})

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "gap.txt", side: "diff"))
      rows = "#commit-file-view-rows"
      assert has_element?(view, ~s|#{rows} [data-line="40"]|)

      # Rows 400..799 are removed lines, 760 of them in all from row 40: the window ends with them.
      next(view)
      refute has_element?(view, ~s|#{rows} [data-line="41"]|)
      assert has_element?(view, ~s|#commit-file-view [data-edge="bottom"]|)

      next(view)
      assert has_element?(view, ~s|#{rows} [data-line="140"]|, "line 900")
      refute has_element?(view, ~s|#commit-file-view [data-edge="bottom"]|)
    end

    test "gives the colouring the text before a line, nearest 2,000 lines at most", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"big.txt" => lines(5_000)})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "big.txt"))
      view_el = element(view, "#commit-file-view")

      render_hook(view_el, "context", %{"before" => 3_001})
      assert_reply(view, %{first: 1_001, lines: context})
      assert length(context) == 2_000
      assert hd(context) == "line 1001"
      assert List.last(context) == "line 3000"

      render_hook(view_el, "context", %{"before" => 1})
      assert_reply(view, %{first: 1, lines: []})
    end

    test "caps the text before a line by its bytes as well", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      wide =
        Enum.map_join(1..3_000, "\n", fn n -> "#{n} " <> String.duplicate("w", 400) end) <> "\n"

      head = commit_to(repo, "main", %{"wide.txt" => wide})
      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "wide.txt"))

      render_hook(element(view, "#commit-file-view"), "context", %{"before" => 2_500})
      assert_reply(view, %{first: first, lines: context})

      assert Enum.sum(Enum.map(context, &(byte_size(&1) + 1))) <= 256 * 1024
      assert length(context) < 1_999
      assert first + length(context) == 2_500
    end
  end

  describe "the Git seam" do
    test "reads the pair named in the address and never the branch's head", %{
      conn: conn,
      project: project,
      repo: repo
    } do
      head = commit_to(repo, "main", %{"m.txt" => "at the commit\n"})
      commit_to(repo, "main", %{"m.txt" => "later\n"})
      assert {:ok, later} = Git.resolve(repo, "refs/heads/main")
      assert later != head

      {:ok, view, _html} = live(conn, commit_page(project, head, whole: "m.txt"))
      assert has_element?(view, "#commit-file-view-rows", "at the commit")
      refute has_element?(view, "#commit-file-view-rows", "later")
    end
  end

  # -- helpers ---------------------------------------------------------------------------------

  defp window(view) do
    view
    |> element("#commit-file-view")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.attribute("data-window")
    |> hd()
    |> String.to_integer()
  end

  defp next(view),
    do: render_hook(element(view, "#commit-file-view"), "next", %{"window" => window(view)})

  defp position(html, needle) do
    {at, _length} = :binary.match(html, needle)
    at
  end
end
