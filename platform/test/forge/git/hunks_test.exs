defmodule Forge.Git.HunksTest do
  @moduledoc """
  The reader of a patch's hunk headers (`Forge.Git.Hunks`), which gets its input in chunks that end
  wherever the pipe did: between the two bytes of `@@`, in the middle of a line of megabytes, one
  byte after a newline. The answer must not depend on where.
  """

  use Forge.Case, tier: :unit

  alias Forge.Git.Hunks

  @long String.duplicate("long line ", 40)

  @patch """
  diff --git a/f.txt b/f.txt
  index 1111111..2222222 100644
  --- a/f.txt
  +++ b/f.txt
  @@ -3 +3 @@
  -x
  +#{@long}
  @@ -10,2 +9,0 @@
  -a
  -b
  @@ -30,0 +29,2 @@ def section
  +p
  +q
  @@ not a header at all
  +last
  """

  @expected [{3, 1, 3, 1}, {10, 2, 9, 0}, {30, 0, 29, 2}]

  defp read(chunks), do: chunks |> Enum.reduce(Hunks.new(), &Hunks.feed(&2, &1)) |> Hunks.finish()

  defp chunked(binary, size) do
    for offset <- 0..(byte_size(binary) - 1)//size,
        do: binary_part(binary, offset, min(size, byte_size(binary) - offset))
  end

  test "a patch in one chunk gives its headers in order" do
    assert read([@patch]) == @expected
  end

  test "a patch cut at every byte gives the same headers" do
    for at <- 0..byte_size(@patch) do
      parts = [binary_part(@patch, 0, at), binary_part(@patch, at, byte_size(@patch) - at)]
      assert read(parts) == @expected, "cut at #{at}"
    end
  end

  test "a patch in chunks of every small size gives the same headers" do
    for size <- 1..23, do: assert(read(chunked(@patch, size)) == @expected, "size #{size}")
  end

  test "headers after a line that goes on over several chunks are read" do
    # Each chunk ends inside the long line, and the one that finishes it holds the next header.
    assert read(chunked(@patch, 50)) == @expected
    assert read(chunked(@patch, 97)) == @expected
  end

  test "nothing, and a patch with no text change, are no hunks" do
    assert read([]) == []
    assert read(["Binary files a/x and b/x differ\n"]) == []
  end

  test "a last header with no newline after it is read" do
    assert read(["@@ -1 +1,2 @@"]) == [{1, 1, 1, 2}]
  end
end
