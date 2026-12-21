defmodule ForgeWeb.DiffTest do
  @moduledoc """
  What is read of a change, and the bound on one file's patch.

  `ForgeWeb.Diff` reads the list of a change without any patch and one file's patch on its own
  (`docs/design/ui.md` § Semantics that must not be lost): so **no limit on the change as a whole**
  can keep a file from opening, and the bound is per file — in changed lines (a row is linked to its
  whole-file view instead of opened) and in bytes (the patch is not read past it). Both bounds are
  crossed one at a time, at their edges, with small ones a test sets for its own processes.
  """

  use ForgeTest.Case, tier: :integration

  # The repositories this module makes are in memory, in its own directory (`Forge.TestDirs`).
  setup do
    Forge.TestDirs.own()
  end

  import Forge.GitFixtures

  alias Forge.Git
  alias ForgeWeb.Diff

  # A repository with one commit of `files` on top of a one-file root, and the two shas between
  # which that is the whole change.
  defp change(files) do
    repo = seeded_repo()
    {:ok, base} = Git.resolve(repo, "main")
    {repo, base, commit!(repo, files)}
  end

  defp commit!(repo, files), do: commit_to(repo, "main", files)

  defp small(bounds), do: ForgeTest.Config.put(:forge, Diff, bounds)

  test "an ordinary change is listed, and its patch is read when asked for" do
    {repo, base, head} = change(%{"score.ex" => "def persist, do: :ok\n"})

    diff = Diff.build(repo, base, head)

    assert diff.files == [{"score.ex", 1, 0}]
    assert diff.added == 1

    assert [%{path: "score.ex", added: 1, removed: 0, openable: true, past_bound: false}] =
             Diff.files(diff)

    assert {:ok, %{rows: rows, text?: true}} = Diff.patch(repo, base, head, "score.ex")
    assert [{:hunk, "@@ -0,0 +1 @@", 1}, {:add, 1, "def persist, do: :ok"}] = rows
  end

  # A CRLF file's lines end in a carriage return that is no part of the line. A row that kept it holds
  # two line breaks once the page's parser has read it (it turns a CR into an LF), and the browser's
  # colouring, which is given a row's text, took each row for two lines (ticket 125). The whole-file
  # view and `ForgeWeb.Code` take it off, and so does the patch.
  describe "a file with Windows line endings" do
    test "added: its rows hold the lines, without the carriage return" do
      {repo, base, head} = change(%{"win.cs" => "\uFEFFusing System;\r\n\r\nclass A {}\r\n"})

      assert {:ok, %{rows: rows}} = Diff.patch(repo, base, head, "win.cs")

      assert [
               {:hunk, "@@ -0,0 +1,3 @@", 1},
               {:add, 1, "\uFEFFusing System;"},
               {:add, 2, ""},
               {:add, 3, "class A {}"}
             ] = rows
    end

    # Git names the nearest line that starts a function in the header, without its carriage return,
    # so the header is right with or without the trim: this asserts the rows.
    test "changed: added, removed and context rows hold the lines" do
      body = Enum.map(1..8, &"  x#{&1}\r\n")
      repo = seeded_repo()
      base = commit!(repo, %{"win.cs" => Enum.join(["class A\r\n" | body])})

      head =
        commit!(repo, %{
          "win.cs" => Enum.join(["class A\r\n" | List.replace_at(body, 5, "  six\r\n")])
        })

      assert {:ok, %{rows: [{:hunk, header, 4} | rows]}} = Diff.patch(repo, base, head, "win.cs")
      assert String.ends_with?(header, "@@ class A")

      assert [
               {:ctx, 4, "  x3"},
               {:ctx, 5, "  x4"},
               {:ctx, 6, "  x5"},
               {:del, 7, "  x6"},
               {:add, 7, "  six"},
               {:ctx, 8, "  x7"},
               {:ctx, 9, "  x8"}
             ] = rows
    end

    # Git counts only `\n`: a CR in the middle of a line is part of that one line.
    test "a carriage return inside a line stays in its row" do
      {repo, base, head} = change(%{"cr.cs" => "a\rb\nc\n"})

      assert {:ok, %{rows: rows}} = Diff.patch(repo, base, head, "cr.cs")
      assert [{:hunk, _, 1}, {:add, 1, "a\rb"}, {:add, 2, "c"}] = rows
    end
  end

  # The list names every file however many there are: no limit on the change as a whole keeps a
  # row from opening, which a limit on the sum of the files used to do.
  test "a change of 157 files lists them all, and every one of them opens" do
    files = Map.new(1..157, &{"generated/f#{&1}.ex", "# #{&1}\n"})
    {repo, base, head} = change(files)

    rows = repo |> Diff.build(base, head) |> Diff.files()

    assert length(rows) == 157
    assert Enum.all?(rows, &(&1.openable and not &1.past_bound))

    assert {:ok, %{rows: [_hunk, {:add, 1, "# 99"}]}} =
             Diff.patch(repo, base, head, "generated/f99.ex")
  end

  # Only the one path is the change that is read: a patch of a path is that path's.
  test "a file's patch is its own, whatever else the change holds" do
    {repo, base, head} = change(%{"a.ex" => "a\n", "b.ex" => "b\n"})

    assert {:ok, %{rows: rows}} = Diff.patch(repo, base, head, "a.ex")
    assert {:add, 1, "a"} in rows
    refute {:add, 1, "b"} in rows
  end

  # git diffs a file it calls binary as a single line and has no counts for it: the row is named,
  # says binary, and does not open; the rows beside it still do.
  test "a binary file's row is named and does not open" do
    {repo, base, head} = change(%{"logo.png" => <<0, 1, 2, 0, 255>>, "a.ex" => "a\n"})

    rows = repo |> Diff.build(base, head) |> Diff.files() |> Map.new(&{&1.path, &1})

    assert %{added: :binary, removed: :binary, openable: false, past_bound: false} =
             rows["logo.png"]

    assert %{openable: true} = rows["a.ex"]
  end

  # A file the change deletes has no new side; its row opens, keyed by the old one.
  test "a deleted file's row opens to its removed lines" do
    work = seeded_repo(%{"gone.ex" => "bye\n"})
    {:ok, base} = Git.resolve(work, "main")
    head = commit_to(work, "main", %{"gone.ex" => nil}, "rm")

    assert [%{path: "gone.ex", added: 0, removed: 1, openable: true}] =
             work |> Diff.build(base, head) |> Diff.files()

    assert {:ok, %{rows: rows}} = Diff.patch(work, base, head, "gone.ex")
    assert {:del, 1, "bye"} in rows
  end

  describe "the bound on one file" do
    # The edge: a file of exactly the bound opens in place, a line more is linked to its whole file.
    test "in changed lines, at its edge" do
      small(max_patch_lines: 20)

      {repo, base, head} =
        change(%{
          "at.txt" => String.duplicate("x\n", 20),
          "over.txt" => String.duplicate("x\n", 21)
        })

      rows = repo |> Diff.build(base, head) |> Diff.files() |> Map.new(&{&1.path, &1})

      assert %{openable: true, past_bound: false} = rows["at.txt"]
      assert %{openable: true, past_bound: true} = rows["over.txt"]
    end

    test "added and removed lines count together" do
      small(max_patch_lines: 10)
      work = seeded_repo(%{"m.txt" => String.duplicate("old\n", 6)})
      {:ok, base} = Git.resolve(work, "main")
      head = commit_to(work, "main", %{"m.txt" => String.duplicate("new\n", 6)}, "swap")

      assert [%{added: 6, removed: 6, past_bound: true}] =
               work |> Diff.build(base, head) |> Diff.files()
    end

    test "in bytes, at its edge: a patch of exactly the bound is read and one byte more is not" do
      {repo, base, head} = change(%{"one.txt" => "one\ntwo\n"})
      {:ok, patch} = Git.diff(repo, base, head, ["one.txt"])
      size = byte_size(patch)

      small(max_patch_bytes: size)
      assert {:ok, %{bytes: ^size}} = Diff.patch(repo, base, head, "one.txt")

      small(max_patch_bytes: size - 1)
      assert {:too_large, max} = Diff.patch(repo, base, head, "one.txt")
      assert max == size - 1
    end

    test "a big file is listed with its counts and nothing of its patch is read" do
      {repo, base, head} =
        change(%{"dump.sql" => String.duplicate("insert into scores;\n", 30_000)})

      diff = Diff.build(repo, base, head)

      assert [{"dump.sql", 30_000, 0}] = diff.files
      assert [%{past_bound: true}] = Diff.files(diff)
      assert diff.added == 30_000
    end
  end

  # git diffs a file that is merely not UTF-8 — one latin-1 byte in an ordinary source file — in
  # full, and those bytes would go into the page. On a GET that is a 200 whose body is not valid
  # UTF-8; through the socket it is `Jason.EncodeError` raised inside the socket's own process,
  # which takes every LiveView on that connection with it. The patch is drawn with U+FFFD and says
  # so; the change is still readable.
  test "a patch that is not valid UTF-8 is drawn with U+FFFD, and says so" do
    {repo, base, head} = change(%{"latin1.ex" => "def caf" <> <<0xE9>> <> ", do: :ok\n"})

    diff = Diff.build(repo, base, head)

    assert diff.files == [{"latin1.ex", 1, 0}]
    assert [%{openable: true}] = Diff.files(diff)

    assert {:ok, %{rows: rows, text?: false}} = Diff.patch(repo, base, head, "latin1.ex")
    assert {:add, 1, "def caf\u{FFFD}, do: :ok"} in rows
    assert {:ok, _json} = rows |> Enum.map(&Tuple.to_list/1) |> Jason.encode()
  end

  # A *name* that is not text: the list is drawn whether or not any patch is, so the name goes out
  # raw on every surface that draws a change. A path is made printable rather than withheld,
  # because a change whose file list is missing is not a map of anything, and the printable form is
  # read back to git's own to find its patch.
  test "a path that is not valid UTF-8 is listed escaped, and its patch is still read" do
    {repo, base, head} = change(%{("caf" <> <<0xE9>> <> ".ex") => "def ok, do: :ok\n"})

    diff = Diff.build(repo, base, head)

    escaped = ~s("caf\\351.ex")
    assert diff.files == [{escaped, 1, 0}]
    assert [%{path: ^escaped, openable: true}] = Diff.files(diff)

    assert {:ok, %{rows: rows}} = Diff.patch(repo, base, head, escaped)
    assert Enum.all?(rows, fn row -> row |> inspect() |> String.valid?() end)
  end

  # A name git has to quote even with `core.quotePath=false`, in a patch that is otherwise
  # perfectly good text: the row's name and the path asked of git are the same name, read back.
  # Why end to end: git's own quoting of a path, which the in-memory diff refuses.
  @tag tier: :e2e
  test "a row whose name git quotes still finds its own patch" do
    {repo, base, head} = change(%{"nl\nhere.ex" => "def ok, do: :ok\n"})

    diff = Diff.build(repo, base, head)

    assert [{~s("nl\\nhere.ex"), 1, 0}] = diff.files
    assert {:ok, %{rows: rows, text?: true}} = Diff.patch(repo, base, head, ~s("nl\\nhere.ex"))
    assert {:add, 1, "def ok, do: :ok"} in rows
  end

  # Each row of the Changes table opens to its own patch. With a space in a path the `diff --git`
  # header has more than one reading, and keying by it put `a b/c`'s patch under `c b/a b/c`. A path
  # is now asked of git by itself, literally, so no header is read for a name at all.
  # Why end to end: git's own quoting of a path, which the in-memory diff refuses.
  @tag tier: :e2e
  test "every file's row opens to its own patch, whatever its path" do
    {repo, base, head} =
      change(%{
        "a b/c" => "benign\n",
        "c b/a b/c" => "evil\n",
        "résumé.md" => "cv\n",
        ~s(we"ird.md) => "odd\n"
      })

    names = repo |> Diff.build(base, head) |> Diff.files() |> Enum.map(& &1.path)
    assert Enum.sort(names) == Enum.sort(["a b/c", "c b/a b/c", "résumé.md", ~s(we"ird.md)])

    patch = fn path ->
      {:ok, %{rows: rows}} = Diff.patch(repo, base, head, path)
      rows
    end

    assert {:add, 1, "benign"} in patch.("a b/c")
    assert {:add, 1, "evil"} in patch.("c b/a b/c")
    refute {:add, 1, "evil"} in patch.("a b/c")
    assert {:add, 1, "cv"} in patch.("résumé.md")
    assert {:add, 1, "odd"} in patch.(~s(we"ird.md))
  end

  # The one place a rename would pair two rows into one is gone: a moved file is a removal and an
  # addition, so each row's patch is that path's alone.
  # Why end to end: git's rename detection, which the in-memory diff refuses.
  @tag tier: :e2e
  test "a moved file is two rows, and each row's patch is its own" do
    work = seeded_repo(%{"old/name.txt" => String.duplicate("same\n", 30)})
    {:ok, base} = Git.resolve(work, "main")

    head =
      commit_to(
        work,
        "main",
        %{"old/name.txt" => nil, "new/name.txt" => String.duplicate("same\n", 30)},
        "mv"
      )

    rows = work |> Diff.build(base, head) |> Diff.files() |> Map.new(&{&1.path, &1})

    assert %{added: 0, removed: 30} = rows["old/name.txt"]
    assert %{added: 30, removed: 0} = rows["new/name.txt"]

    assert {:ok, %{rows: removed}} = Diff.patch(work, base, head, "old/name.txt")
    refute Enum.any?(removed, &match?({:add, _, _}, &1))
    refute Enum.any?(removed, &match?({:meta, _, "rename" <> _}, &1))
  end

  # Each row of a patch is drawn with its number and tinted by what it is; the number is the new
  # side's for a line kept or added and the old side's for one taken out, as `18b` numbers them.
  test "a patch's rows are numbered on their own side and kinded" do
    lines = [
      {:line, "diff --git a/s.ex b/s.ex"},
      {:line, "--- a/s.ex"},
      {:line, "+++ b/s.ex"},
      {:hunk, "@@ -14,3 +14,4 @@", 14},
      {:line, " defstruct a: 1,"},
      {:line, "-  b: 2"},
      {:line, "+  b: 2,"},
      {:line, "+  c: 3"},
      {:line, " end"},
      {:line, "\\ No newline at end of file"}
    ]

    assert Diff.numbered(lines) == [
             {:hunk, "@@ -14,3 +14,4 @@", 14},
             {:ctx, 14, "defstruct a: 1,"},
             {:del, 15, "  b: 2"},
             {:add, 15, "  b: 2,"},
             {:add, 16, "  c: 3"},
             {:ctx, 17, "end"},
             {:meta, nil, "\\ No newline at end of file"}
           ]
  end

  test "a quoted path is read back to the name it quotes" do
    assert Git.unquote_path(~s("we\\"ird.md")) == ~s(we"ird.md)
    assert Git.unquote_path(~s("tab\\there")) == "tab\there"
    assert Git.unquote_path(~s("r\\303\\251sum\\303\\251.md")) == "résumé.md"
    assert Git.unquote_path("plain name") == "plain name"
  end

  # The sentence that replaces the patch names the two commits, and names them at the length a
  # person can carry to a terminal. Its own `@doc` says twelve characters; a full forty-character
  # sha in running text is a wall, and is what the short form exists to avoid.
  test "a short sha is twelve characters of the real one" do
    sha = String.duplicate("ab", 20)

    assert String.length(Diff.short(sha)) == 12
    assert String.starts_with?(sha, Diff.short(sha))
    assert Diff.short(nil) == "—"
  end
end
