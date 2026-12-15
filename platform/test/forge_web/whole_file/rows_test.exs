defmodule ForgeWeb.WholeFile.RowsTest do
  @moduledoc """
  The arithmetic behind the whole-file view's two sides (`ForgeWeb.WholeFile.Rows`): where the lines
  a change removed sit among the rest, which new lines it added, and which lines of the two blobs a
  window needs. Pure, so every case is a hunk list written out by hand, the way `git diff -U0`
  prints it (a count of 0 names the line *before* the place).

  The guard that matters is the order on Diff — a hunk's removed lines come **before** the lines it
  added, as `git diff` prints them — and the place of a block of removed lines, which is where an
  off-by-one puts a deleted line one row from the line it was deleted beside.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.WholeFile.Rows

  # Line 3 of five replaced by one line.
  @replace [{3, 1, 3, 1}]
  # Two lines added after line 2.
  @insert [{2, 0, 3, 2}]
  # Old lines 3 and 4 removed, nothing added: the new side's start is the line before.
  @delete [{3, 2, 2, 0}]
  # Line 1 replaced; old line 9 of ten removed.
  @two [{1, 1, 1, 1}, {9, 1, 8, 0}]
  # Old lines 2 and 3 replaced by three new ones.
  @grow [{2, 2, 2, 3}]

  defp rows(hunks, side, from, count), do: hunks |> Rows.new() |> Rows.slice(side, from, count)

  describe "slice/4 on Diff" do
    test "a replaced line puts the old line back above the new one" do
      assert rows(@replace, :diff, 0, 7) == [
               {:new, 1, false},
               {:new, 2, false},
               {:old, 3},
               {:new, 3, true},
               {:new, 4, false},
               {:new, 5, false},
               {:new, 6, false}
             ]
    end

    test "removed lines come before the lines the same hunk added, in the old file's order" do
      assert rows(@grow, :diff, 0, 7) == [
               {:new, 1, false},
               {:old, 2},
               {:old, 3},
               {:new, 2, true},
               {:new, 3, true},
               {:new, 4, true},
               {:new, 5, false}
             ]
    end

    test "a deletion sits after the line before it, and the rows after it are the new file's" do
      assert rows(@delete, :diff, 0, 6) == [
               {:new, 1, false},
               {:new, 2, false},
               {:old, 3},
               {:old, 4},
               {:new, 3, false},
               {:new, 4, false}
             ]
    end

    test "a second hunk is offset by what the first put back" do
      assert rows(@two, :diff, 0, 11) == [
               {:old, 1},
               {:new, 1, true},
               {:new, 2, false},
               {:new, 3, false},
               {:new, 4, false},
               {:new, 5, false},
               {:new, 6, false},
               {:new, 7, false},
               {:new, 8, false},
               {:old, 9},
               {:new, 9, false}
             ]
    end

    test "an insertion removes nothing, so Diff is File" do
      assert rows(@insert, :diff, 0, 6) == rows(@insert, :file, 0, 6)
    end

    test "a window that starts inside a block of removed lines starts at the right one" do
      assert rows(@delete, :diff, 2, 2) == [{:old, 3}, {:old, 4}]
      assert rows(@delete, :diff, 3, 2) == [{:old, 4}, {:new, 3, false}]
      assert rows(@delete, :diff, 4, 1) == [{:new, 3, false}]
    end

    test "windows put together are the whole, however they are cut" do
      whole = rows(@two, :diff, 0, 11)

      for cut <- 1..10 do
        assert rows(@two, :diff, 0, cut) ++ rows(@two, :diff, cut, 11 - cut) == whole
      end
    end

    test "a change with no hunks is the file" do
      assert rows([], :diff, 0, 3) == [{:new, 1, false}, {:new, 2, false}, {:new, 3, false}]
    end
  end

  describe "slice/4 on File" do
    test "is the new file's lines, with the added ones marked" do
      assert rows(@replace, :file, 1, 3) == [{:new, 2, false}, {:new, 3, true}, {:new, 4, false}]
    end

    test "never shows a removed line" do
      refute Enum.any?(rows(@two, :file, 0, 12), &match?({:old, _}, &1))
    end
  end

  describe "added?/2" do
    test "is true for the lines of a hunk's new side and for no other" do
      model = Rows.new(@grow)
      assert [false, true, true, true, false] == for(n <- 1..5, do: Rows.added?(model, n))
    end

    test "is false for every line of a change that adds none" do
      model = Rows.new(@delete)
      refute Enum.any?(1..6, &Rows.added?(model, &1))
    end

    test "finds the right hunk among several" do
      model = Rows.new([{1, 0, 1, 2}, {5, 0, 8, 1}, {9, 0, 20, 3}])

      assert Enum.filter(1..25, &Rows.added?(model, &1)) == [1, 2, 8, 20, 21, 22]
    end
  end

  describe "index_for_new_line/3" do
    test "on File it is the line less one" do
      assert Rows.index_for_new_line(Rows.new(@delete), :file, 5) == 4
    end

    test "on Diff it counts the removed rows above the line" do
      model = Rows.new(@delete)
      assert Rows.index_for_new_line(model, :diff, 2) == 1
      assert Rows.index_for_new_line(model, :diff, 3) == 4
      assert Rows.index_for_new_line(model, :diff, 5) == 6
    end

    test "agrees with slice/4: the row at the index is the line" do
      model = Rows.new(@two)

      for number <- 1..9 do
        index = Rows.index_for_new_line(model, :diff, number)
        assert [{:new, ^number, _added}] = Rows.slice(model, :diff, index, 1)
      end
    end
  end

  describe "first_change/2" do
    test "is the first added line on File, and the first row of the change on Diff" do
      model = Rows.new(@replace)
      assert Rows.first_change(model, :file) == 2
      assert Rows.first_change(model, :diff) == 2
    end

    test "on Diff a removal before the first addition comes first" do
      assert Rows.first_change(Rows.new(@two), :diff) == 0
      assert Rows.first_change(Rows.new([{3, 1, 2, 0}, {9, 0, 9, 1}]), :diff) == 2
    end

    test "a change that only removes opens File at the top" do
      assert Rows.first_change(Rows.new(@delete), :file) == 0
    end
  end

  describe "ranges/1 and assemble/3" do
    test "name the lines of both blobs a window needs, and put the text in" do
      model = Rows.new(@replace)
      window = Rows.slice(model, :diff, 0, 7)

      assert {{1, 6}, {3, 1}} = Rows.ranges(window)

      new = {1, ["a", "b", "C", "d", "e"]}
      old = {3, ["c"]}

      # The sixth line is past the end of the file: it is dropped, which is how a window comes out
      # short at the end.
      assert Rows.assemble(window, new, old) == [
               {:ctx, 1, "a"},
               {:ctx, 2, "b"},
               {:del, 3, "c"},
               {:add, 3, "C"},
               {:ctx, 4, "d"},
               {:ctx, 5, "e"}
             ]
    end

    test "a window with no removed rows needs no old lines" do
      assert {{3, 2}, nil} = Rows.ranges(rows(@replace, :file, 2, 2))
    end

    test "a window of removed rows alone needs no new lines" do
      assert {nil, {3, 2}} = Rows.ranges(rows(@delete, :diff, 2, 2))
    end
  end

  describe "removes?/1 and removed_beyond?/2" do
    test "say whether the change removes anything" do
      assert Rows.removes?(Rows.new(@replace))
      refute Rows.removes?(Rows.new(@insert))
    end

    test "say whether removed rows lie at or past a row" do
      model = Rows.new(@delete)
      assert Rows.removed_beyond?(model, 3)
      refute Rows.removed_beyond?(model, 4)
      refute Rows.removed_beyond?(Rows.new(@insert), 0)
    end
  end
end
