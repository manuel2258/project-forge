defmodule Forge.Git.Memory.Merge3 do
  @moduledoc """
  The three-way merge of one file's lines, as git's `merge-ort` does it by default
  (`docs/design/testing.md` § Seams, the Merging group of `Forge.Git.BackendContract`).

  Each side's changes against the base are runs of lines (`Forge.Git.Memory.Patch.edits/2`). A run
  of one side and a run of the other **conflict when they overlap or touch** (xdiff keeps two
  changes apart only when a line they both leave alone lies between them, and two insertions at one
  place touch) **unless they are the same change**; every other run goes in. A file with a NUL in
  its first 8000 bytes (git's own test for binary) conflicts as soon as both sides changed it.

  **What it does not decide, it refuses** (`Forge.Git.Memory.Unsupported`), as the diff does: a run
  git may place a line up or down. A conflict is only ever a *yes there is one*: where git would
  refine a conflicting region and keep a part of it, the file is still conflicted.
  """

  alias Forge.Git.Memory.Patch

  @doc "`{:ok, text}` or `:conflict`."
  @spec merge(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :conflict
  def merge(base, ours, theirs) do
    if Enum.any?([base, ours, theirs], &binary?/1) do
      :conflict
    else
      base_lines = Patch.lines(base)
      mine = Patch.edits(base_lines, Patch.lines(ours))
      yours = Patch.edits(base_lines, Patch.lines(theirs))

      case pair(mine, yours, []) do
        :conflict -> :conflict
        edits -> {:ok, apply_edits(base_lines, edits)}
      end
    end
  end

  defp binary?(text),
    do: text |> binary_part(0, min(byte_size(text), 8000)) |> :binary.match(<<0>>) != :nomatch

  # The merged list of edits, by position in the base, or `:conflict`.
  defp pair([], rest, acc), do: Enum.reverse(acc, rest)
  defp pair(rest, [], acc), do: Enum.reverse(acc, rest)

  defp pair([a | arest] = mine, [b | brest] = yours, acc) do
    cond do
      same?(a, b) -> pair(arest, brest, [a | acc])
      stop(a) < b.i1 -> pair(arest, yours, [a | acc])
      stop(b) < a.i1 -> pair(mine, brest, [b | acc])
      true -> :conflict
    end
  end

  defp stop(%{i1: i1, del: del}), do: i1 + length(del)
  defp same?(a, b), do: a.i1 == b.i1 and a.del == b.del and a.ins == b.ins

  defp apply_edits(base, edits) do
    {chunks, at} =
      Enum.reduce(edits, {[], 0}, fn edit, {chunks, at} ->
        kept = Enum.slice(base, at, edit.i1 - at)
        {[edit.ins, kept | chunks], stop(edit)}
      end)

    [Enum.drop(base, at) | chunks] |> Enum.reverse() |> Enum.concat() |> IO.iodata_to_binary()
  end
end
