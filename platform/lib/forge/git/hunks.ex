defmodule Forge.Git.Hunks do
  @moduledoc """
  The hunk headers of a `git diff -U0` patch, read from the chunks of its output as they arrive and
  keeping nothing else (`Forge.Git.Cli.hunks/4`): a file whose patch is hundreds of megabytes is
  answered without holding it. Pure, so a chunk may end anywhere — inside a header, between its
  two bytes, inside a line of megabytes — and the answer is the same.

  `new/0`, then `feed/2` for each chunk, then `finish/1`.
  """

  @type t :: {binary() | :skip, [Forge.Git.Backend.hunk()]}

  @doc "The state before any chunk."
  @spec new() :: t()
  def new, do: {"", []}

  @doc """
  The state after `chunk`. Whole lines are read, and the one that is cut is handed back to be
  joined to the next chunk — only when it begins `@@` (or is too short to tell): a line of the file
  begins with a sign, so a header is the only line worth keeping, and a minified file's one line of
  megabytes is not joined chunk by chunk. `:skip` is "inside a line that is not a header".
  """
  @spec feed(t(), binary()) :: t()
  def feed({:skip, hunks}, chunk) do
    case :binary.split(chunk, "\n") do
      [_inside_a_line] -> {:skip, hunks}
      [_tail, rest] -> feed({"", hunks}, rest)
    end
  end

  def feed({partial, hunks}, chunk) do
    {whole, [last]} = (partial <> chunk) |> :binary.split("\n", [:global]) |> Enum.split(-1)
    hunks = Enum.reduce(whole, hunks, &hunk_header/2)
    {if(header_start?(last), do: last, else: :skip), hunks}
  end

  @doc "The hunks, in the order they came, once the output has ended."
  @spec finish(t()) :: [Forge.Git.Backend.hunk()]
  def finish({rest, hunks}) do
    {_rest, hunks} = feed({rest, hunks}, "\n")
    Enum.reverse(hunks)
  end

  defp header_start?(line), do: byte_size(line) < 2 or binary_part(line, 0, 2) == "@@"

  @hunk_header ~r/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/

  defp hunk_header("@@" <> _ = line, hunks) do
    case Regex.run(@hunk_header, line, capture: :all_but_first) do
      [old, old_count, new, new_count] -> [header(old, old_count, new, new_count) | hunks]
      [old, old_count, new] -> [header(old, old_count, new, "") | hunks]
      _other -> hunks
    end
  end

  defp hunk_header(_line, hunks), do: hunks

  defp header(old, old_count, new, new_count),
    do:
      {String.to_integer(old), count_or_one(old_count), String.to_integer(new),
       count_or_one(new_count)}

  defp count_or_one(""), do: 1
  defp count_or_one(count), do: String.to_integer(count)
end
