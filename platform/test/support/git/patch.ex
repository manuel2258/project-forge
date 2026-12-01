defmodule Forge.Git.Memory.Patch do
  @moduledoc """
  The text `git diff <base>..<head>` prints for a set of changed files, written without git
  (`docs/design/testing.md` § Seams, the Changes group of `Forge.Git.BackendContract`).

  **It answers what it can answer exactly, and raises `Forge.Git.Memory.Unsupported` for what it
  has a reason to doubt.** git's Myers diff slides a block of added or removed lines that could just
  as well sit one line up or down, so a change where the line before a block equals its last, or
  the line after equals its first, is refused. **That is the only equally-short alternative detected**:
  a moved block, or a reorder, can have several equally short edit scripts and is not detected, so
  what this prints for such a change is what `List.myers_difference/2` chooses and not necessarily
  what git does. A path git would quote (a quote, a backslash or a control character) is refused,
  and so is a change of mode (**an equivalent mutant to the code around it**: no fixture writes a mode
  other than `100644`, so no test can reach it). The changes in the contract suite are compared
  with real git byte for byte, and `docs/design/testing/patch_corpus.exs` holds the 14 the file was
  first checked with.

  A change is `%{path:, old:, new:}`, each side `nil` or `{mode, blob_sha, content}`.
  """

  alias Forge.Git.Memory.Unsupported

  @context 3
  @abbrev 7
  @zero String.duplicate("0", @abbrev)

  @doc "The patch for `changes`, in the order given."
  @spec render([map()]) :: String.t()
  def render(changes), do: changes |> Enum.map(&file/1) |> IO.iodata_to_binary()

  defp file(%{path: path, old: old, new: new}) do
    if String.match?(path, ~r/["\\\x00-\x1f\x7f]/),
      do: raise(Unsupported, "a path git would quote: #{inspect(path)}")

    if old && new && elem(old, 0) != elem(new, 0),
      do: raise(Unsupported, "a change of mode")

    [
      "diff --git a/#{path} b/#{path}\n",
      header(old, new),
      body(path, old, new)
    ]
  end

  defp header(nil, {mode, sha, _}),
    do: ["new file mode #{mode}\n", "index #{@zero}..#{abbrev(sha)}\n"]

  defp header({mode, sha, _}, nil),
    do: ["deleted file mode #{mode}\n", "index #{abbrev(sha)}..#{@zero}\n"]

  defp header({mode, old, _}, {_, new, _}), do: "index #{abbrev(old)}..#{abbrev(new)} #{mode}\n"

  defp abbrev(sha), do: binary_part(sha, 0, @abbrev)

  defp body(path, old, new) do
    old_text = text(old)
    new_text = text(new)

    cond do
      old_text == new_text ->
        []

      binary?(old_text) or binary?(new_text) ->
        "Binary files #{name("a", path, old)} and #{name("b", path, new)} differ\n"

      true ->
        [
          "--- #{name("a", path, old)}\n",
          "+++ #{name("b", path, new)}\n",
          hunks(lines(old_text), lines(new_text))
        ]
    end
  end

  defp name(_side, _path, nil), do: "/dev/null"
  defp name(side, path, _file), do: "#{side}/#{path}"

  defp text(nil), do: ""
  defp text({_mode, _sha, content}), do: content

  defp binary?(text),
    do: text |> binary_part(0, min(byte_size(text), 8000)) |> :binary.match(<<0>>) != :nomatch

  @max_middle 2_000

  @doc """
  The edit script from `old` to `new` (lists of lines), as `List.myers_difference/2` gives it: the
  common head and tail are taken off first, as git's does, and what is left is searched only when
  it is small. **A change too large to search is refused** (`Forge.Git.Memory.Unsupported`): Myers'
  search costs memory with the square of the changes, and a file with hundreds of thousands of
  changed lines is a real git's to diff.
  """
  @spec script([String.t()], [String.t()]) :: [{:eq | :ins | :del, [String.t()]}]
  def script(old, new) do
    head = common_head(old, new, 0)
    {head_lines, old, new} = {Enum.take(old, head), Enum.drop(old, head), Enum.drop(new, head)}
    tail = common_head(Enum.reverse(old), Enum.reverse(new), 0)
    tail_lines = Enum.take(old, -tail)
    {old_mid, new_mid} = {Enum.drop(old, -tail), Enum.drop(new, -tail)}

    wrap(:eq, head_lines) ++ middle(old_mid, new_mid) ++ wrap(:eq, tail_lines)
  end

  defp middle([], []), do: []
  defp middle([], new), do: [ins: new]
  defp middle(old, []), do: [del: old]

  defp middle(old, new) do
    if length(old) + length(new) > @max_middle,
      do: raise(Unsupported, "a change too large to diff in memory"),
      else: List.myers_difference(old, new)
  end

  defp common_head([same | old], [same | new], n), do: common_head(old, new, n + 1)
  defp common_head(_old, _new, n), do: n

  defp wrap(_kind, []), do: []
  defp wrap(kind, lines), do: [{kind, lines}]

  @doc "A text as its lines, each with its newline."
  @spec lines(String.t()) :: [String.t()]
  def lines(""), do: []
  def lines(text), do: Regex.split(~r/(?<=\n)/, text, trim: true)

  @doc """
  The changed runs from `old` to `new` (lists of lines): `[%{i1, del, i2, ins}]`, each the lines
  that left `old` from index `i1` and those that came in at index `i2` of `new`. Refuses, as a
  patch does, a block git may place a line up or down.
  """
  @spec edits([String.t()], [String.t()]) :: [map()]
  def edits(old, new) do
    groups = old |> script(new) |> groups(0, 0, [])
    Enum.each(groups, &refuse_slide!(&1, old, new))
    groups
  end

  ## Hunks

  defp hunks(old, new) do
    groups = old |> script(new) |> groups(0, 0, [])
    Enum.each(groups, &refuse_slide!(&1, old, new))

    groups
    |> cluster()
    |> Enum.map(&hunk(&1, old))
  end

  # `[%{i1, del, i2, ins}]`: where a run of changed lines starts in each file, and the lines.
  defp groups([], _i1, _i2, acc), do: Enum.reverse(acc)

  defp groups([{:eq, lines} | rest], i1, i2, acc),
    do: groups(rest, i1 + length(lines), i2 + length(lines), acc)

  defp groups(script, i1, i2, acc) do
    {changed, rest} = Enum.split_while(script, &(elem(&1, 0) != :eq))
    del = for {:del, lines} <- changed, line <- lines, do: line
    ins = for {:ins, lines} <- changed, line <- lines, do: line
    group = %{i1: i1, del: del, i2: i2, ins: ins}
    groups(rest, i1 + length(del), i2 + length(ins), [group | acc])
  end

  # A block that could slide: the line before it is the block's last, or the line after it its first.
  defp refuse_slide!(%{i1: i1, del: del, i2: i2, ins: ins}, old, new) do
    if slides?(old, i1, del) or slides?(new, i2, ins),
      do: raise(Unsupported, "a change git may place a line up or down from where this would")
  end

  defp slides?(_lines, _at, []), do: false

  defp slides?(lines, at, block) do
    before = if at > 0, do: Enum.at(lines, at - 1)
    after_ = Enum.at(lines, at + length(block))
    before == List.last(block) or after_ == hd(block)
  end

  # Changes whose gap is at most twice the context share a hunk.
  defp cluster(groups) do
    Enum.chunk_while(
      groups,
      [],
      fn
        g, [] ->
          {:cont, [g]}

        g, [last | _] = acc ->
          if g.i1 - (last.i1 + length(last.del)) > 2 * @context,
            do: {:cont, Enum.reverse(acc), [g]},
            else: {:cont, [g | acc]}
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
  end

  defp hunk([first | _] = groups, old) do
    last = List.last(groups)
    s1 = max(first.i1 - @context, 0)
    e1 = min(last.i1 + length(last.del) + @context, length(old))
    s2 = s1 + (first.i2 - first.i1)
    e2 = e1 + (last.i2 + length(last.ins) - (last.i1 + length(last.del)))

    [
      "@@ -#{range(s1, e1 - s1)} +#{range(s2, e2 - s2)} @@#{function(old, s1)}\n",
      body_lines(groups, old, s1, e1)
    ]
  end

  defp range(start, 0), do: "#{start},0"
  defp range(start, 1), do: "#{start + 1}"
  defp range(start, count), do: "#{start + 1},#{count}"

  defp body_lines([], old, from, to), do: Enum.map(slice(old, from, to), &line(" ", &1))

  defp body_lines([g | rest], old, from, to) do
    context = old |> slice(from, g.i1) |> Enum.map(&line(" ", &1))
    changed = Enum.map(g.del, &line("-", &1)) ++ Enum.map(g.ins, &line("+", &1))
    context ++ changed ++ body_lines(rest, old, g.i1 + length(g.del), to)
  end

  defp slice(lines, from, to) when to > from, do: Enum.slice(lines, from, to - from)
  defp slice(_lines, _from, _to), do: []

  defp line(sign, text) do
    if String.ends_with?(text, "\n"),
      do: [sign, text],
      else: [sign, text, "\n\\ No newline at end of file\n"]
  end

  # git's default function context: the nearest line above the hunk that starts with a letter, `_`
  # or `$`, cut at 80 bytes and trimmed of trailing white space.
  defp function(old, start) do
    found =
      old
      |> Enum.take(start)
      |> Enum.reverse()
      |> Enum.find(&String.match?(&1, ~r/^[A-Za-z_$]/))

    case found do
      nil ->
        ""

      text ->
        " " <>
          (text |> String.trim_trailing("\n") |> binary_part_max(80) |> String.trim_trailing())
    end
  end

  defp binary_part_max(text, max), do: binary_part(text, 0, min(byte_size(text), max))
end
