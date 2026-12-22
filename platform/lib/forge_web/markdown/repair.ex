defmodule ForgeWeb.Markdown.Repair do
  @moduledoc """
  Puts back what `md` (0.13.1, the version locked) loses when it parses, before
  `ForgeWeb.Markdown` escapes and draws the tree. Five losses, each seen in an agent's reply in a
  chat:

  - **The space after inline code that opens its element.** In `` **`bin/look` is broken** `` and
    `` - `foo` does x `` the text after the code arrives with its leading whitespace trimmed, and
    the page read *bin/lookis broken*. It happens only when the code is the element's first child.
    `` `a`b `` and `` `a` b `` parse to the same tree, so **the source decides**: the space is put
    back only where the source has whitespace after that code span and nowhere has it without.
  - **A list nested in a list item** arrives as the list's own child after the item
    (`<ol><li>x</li><ul>…</ul></ol>`), which is not HTML a browser nests or indents as intended.
    It is moved into the item before it.
  - **An ordered list's first number.** `4. four` drew as 1: the number is read from the source and
    kept as the list's `start`, when it is not 1.
  - **A list item's next line after code.** In `` - `mix test`\n  runs it\n- next `` the second
    line arrived as a paragraph after the list and the next item as an `li` outside any list,
    drawn with its marker at the page's edge. An `li` is never outside a list (what guarantees it
    for every shape is `ForgeWeb.Markdown.Contain`, which does not move a paragraph; this puts back
    the one shape it can), so the paragraph between is the item's continuation, joined as `md`
    joins one after text, and the items after it rejoin the list.
  - **Emphasis.** `md`'s own dialect draws `*x*` bold and `__x__` as emphasis; CommonMark, which
    is what an agent writes, has both `*x*` and `_x_` emphasis and both `**x**` and `__x__` strong.
    `*x*` arrives as `b` and `__x__` as `em`, and nothing else arrives as either, so each is
    renamed — in one pass, so that neither is renamed twice.
  """

  # How many characters after a code span are compared with the text that follows it in the tree.
  @follow 12

  @doc "The tree with the five losses put back, against the source it was parsed from."
  @spec repair([term()], String.t()) :: [term()]
  def repair(ast, source) do
    spans = code_spans(source)

    ast =
      ast
      |> rejoin()
      |> Enum.map(&nest/1)
      |> Enum.map(&space(&1, spans))
      |> Enum.map(&emphasis/1)

    {ast, _rest} = number(ast, ordered_items(source))
    ast
  end

  # -- emphasis -----------------------------------------------------------------------------------

  defp emphasis({tag, attrs, children}) when is_list(children),
    do: {emphasis_tag(tag), attrs, Enum.map(children, &emphasis/1)}

  defp emphasis(other), do: other

  defp emphasis_tag(:b), do: :em
  defp emphasis_tag(:em), do: :strong
  defp emphasis_tag(tag), do: tag

  # -- an item's next line after code -------------------------------------------------------------

  # A list, a paragraph, and an `li` with no list: the paragraph continues the list's last item and
  # the bare items after it are the list's. Then again, for the next such paragraph.
  defp rejoin(nodes) when is_list(nodes) do
    nodes |> Enum.map(&rejoin_inside/1) |> rejoin_siblings()
  end

  defp rejoin_inside({tag, attrs, children}) when is_list(children),
    do: {tag, attrs, rejoin(children)}

  defp rejoin_inside(other), do: other

  defp rejoin_siblings([{list, attrs, items} = node, {:p, _, kids} = para | rest])
       when list in [:ol, :ul] do
    with {{:li, li_attrs, children}, before} <- List.pop_at(items, -1),
         {[_ | _] = bare, after_bare} <- Enum.split_while(rest, &match?({:li, _, _}, &1)) do
      item = {:li, li_attrs, children ++ ["\n" | kids]}
      rejoin_siblings([{list, attrs, before ++ [item] ++ bare} | after_bare])
    else
      _ -> [node | rejoin_siblings([para | rest])]
    end
  end

  defp rejoin_siblings([node | rest]), do: [node | rejoin_siblings(rest)]
  defp rejoin_siblings([]), do: []

  # -- the space ----------------------------------------------------------------------------------

  defp space({tag, attrs, [{:code, _, [code]} = first, text | rest]}, spans)
       when is_binary(code) and is_binary(text) and text != "" do
    text = if trimmed?(code, text, spans), do: " " <> text, else: text
    {tag, attrs, [first, text | Enum.map(rest, &space(&1, spans))]}
  end

  defp space({tag, attrs, children}, spans) when is_list(children),
    do: {tag, attrs, Enum.map(children, &space(&1, spans))}

  defp space(other, _spans), do: other

  # Whether the source wrote this code span followed by whitespace and then the text, and never
  # followed by the text directly.
  #
  # Equivalent mutant on screen, so no test pins it: without the guard, a text that opens with a
  # newline (the one whitespace the blanks skipped over do not include) gains a space before it in
  # the markup, which a browser collapses. The string differs; what is drawn does not.
  defp trimmed?(code, text, spans) do
    if String.match?(text, ~r/\A\s/) do
      false
    else
      next = String.slice(text, 0, @follow)
      follows?(spans, {code, :spaced}, next) and not follows?(spans, {code, :joined}, next)
    end
  end

  # What follows `code` in the source after a span of its own, as `{code, kind}`: `:joined` is the
  # text straight after the span, `:spaced` the text after the blanks that came between. The
  # source is read once for all of them (`code_spans/1`), and not once for each element that opens
  # with code, which grew with the square of the document. Each is kept as the set of **every
  # prefix** of what followed (at most `@follow` characters, so at most twelve), so that a text of
  # any length up to that is one lookup: scanning what followed for a match instead made a list of
  # items that open with the same code and have short texts quadratic again.
  defp follows?(spans, key, next) do
    case Map.get(spans, key) do
      nil -> false
      prefixes -> MapSet.member?(prefixes, next)
    end
  end

  # Every code span in the source, found as CommonMark finds one: a run of backticks closed by the
  # next run of exactly the same length, and an opening run with no such closing is plain text.
  # Linear in the source: the runs are listed once and each is paired with the next of its length
  # by one pass from the right.
  defp code_spans(source) do
    if String.contains?(source, "`") do
      runs = source |> backtick_runs() |> List.to_tuple()
      pairs = pair_runs(runs)
      collect_spans(0, runs, pairs, source, %{})
    else
      %{}
    end
  end

  defp backtick_runs(source) do
    source
    |> :binary.matches("`")
    |> Enum.map(&elem(&1, 0))
    |> Enum.chunk_while(
      nil,
      fn
        pos, nil -> {:cont, {pos, 1}}
        pos, {start, n} when pos == start + n -> {:cont, {start, n + 1}}
        pos, run -> {:cont, run, {pos, 1}}
      end,
      fn
        nil -> {:cont, nil}
        run -> {:cont, run, nil}
      end
    )
  end

  # Run index => the index of the next run of the same length.
  defp pair_runs(runs) do
    runs
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce({%{}, %{}}, fn {{_start, n}, i}, {latest, pairs} ->
      pairs = if j = latest[n], do: Map.put(pairs, i, j), else: pairs
      {Map.put(latest, n, i), pairs}
    end)
    |> elem(1)
  end

  defp collect_spans(i, runs, _pairs, _source, acc) when i >= tuple_size(runs), do: acc

  defp collect_spans(i, runs, pairs, source, acc) do
    {start, n} = elem(runs, i)

    case pairs do
      %{^i => j} ->
        {close, _} = elem(runs, j)
        code = binary_part(source, start + n, close - start - n)
        after_span = start_after(source, close + n)
        collect_spans(j + 1, runs, pairs, source, add_span(acc, code, after_span))

      _unclosed ->
        collect_spans(i + 1, runs, pairs, source, acc)
    end
  end

  defp start_after(source, at), do: binary_part(source, at, byte_size(source) - at)

  defp add_span(acc, code, after_span) do
    {blanks, rest} = split_blanks(after_span, 0)
    acc = add_follow(acc, {code, :joined}, String.slice(after_span, 0, @follow))
    if blanks > 0, do: add_follow(acc, {code, :spaced}, String.slice(rest, 0, @follow)), else: acc
  end

  defp add_follow(acc, key, follow) do
    prefixes = follow |> String.graphemes() |> Enum.scan("", &(&2 <> &1))

    # Put one by one: a union of two sets is not promised to cost what the small one does.
    Map.update(acc, key, MapSet.new(prefixes), fn set ->
      Enum.reduce(prefixes, set, &MapSet.put(&2, &1))
    end)
  end

  defp split_blanks(<<c, rest::binary>>, n) when c in [?\s, ?\t], do: split_blanks(rest, n + 1)
  defp split_blanks(rest, n), do: {n, rest}

  # -- nesting ------------------------------------------------------------------------------------

  defp nest({list, attrs, children}) when list in [:ol, :ul] and is_list(children) do
    {list, attrs, children |> Enum.map(&nest/1) |> into_items()}
  end

  defp nest({tag, attrs, children}) when is_list(children),
    do: {tag, attrs, Enum.map(children, &nest/1)}

  defp nest(other), do: other

  defp into_items(children) do
    children
    |> Enum.reduce([], fn
      {inner, _, _} = sub, [{:li, attrs, kids} | done] when inner in [:ol, :ul] ->
        [{:li, attrs, kids ++ [sub]} | done]

      child, done ->
        [child | done]
    end)
    |> Enum.reverse()
  end

  # -- the first number ---------------------------------------------------------------------------

  # Every ordered item in the source, in order, as its number; outside fenced code, which `md` does
  # not read as a list.
  #
  # Read with binary matches and not regular expressions: this runs on every line of every
  # paragraph drawn, a presentation is thousands of them, and a regular expression in a module
  # attribute costs about four times a compiled one's match on OTP 28 (31 µs against 7, measured
  # on Elixir 1.18.6), where a binary match is under one.
  defp ordered_items(source) do
    source
    |> String.split("\n")
    |> Enum.reduce({[], false}, fn line, {items, fenced?} ->
      line = indent_off(line)

      cond do
        fence?(line) -> {items, not fenced?}
        fenced? -> {items, fenced?}
        number = ordered(line) -> {[number | items], fenced?}
        true -> {items, fenced?}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp indent_off(<<c, rest::binary>>) when c in [?\s, ?\t], do: indent_off(rest)
  defp indent_off(line), do: line

  defp fence?("```" <> _), do: true
  defp fence?("~~~" <> _), do: true
  defp fence?(_line), do: false

  # An ordered item's marker: one to nine digits, a full stop and a space or a tab. `md` reads
  # `1.` and not `1)`, so only the first is counted.
  defp ordered(line), do: ordered(line, "")

  defp ordered(<<d, rest::binary>>, digits) when d in ?0..?9 and byte_size(digits) < 9,
    do: ordered(rest, digits <> <<d>>)

  defp ordered(<<?., c, _::binary>>, digits) when digits != "" and c in [?\s, ?\t],
    do: String.to_integer(digits)

  defp ordered(_rest, _digits), do: nil

  # The tree in document order, which is the source's order of items: an `ol` takes the number of
  # the next item for its start, and each of its items consumes one, after the lists nested in the
  # item before it. When the two run out of step — the source has fewer items than the tree — no
  # start is set from then on.
  defp number(nodes, items) when is_list(nodes) do
    Enum.map_reduce(nodes, items, &number/2)
  end

  defp number({:ol, attrs, children}, [first | _] = items) do
    {children, rest} =
      Enum.map_reduce(children, items, fn
        {:li, li_attrs, kids}, [_ | after_item] ->
          {kids, rest} = number(kids, after_item)
          {{:li, li_attrs, kids}, rest}

        {:li, _, _} = li, [] ->
          {li, []}

        other, left ->
          number(other, left)
      end)

    attrs =
      if first != 1, do: Map.put(attrs || %{}, :start, Integer.to_string(first)), else: attrs

    {{:ol, attrs, children}, rest}
  end

  defp number({tag, attrs, children}, items) when is_list(children) do
    {children, rest} = number(children, items)
    {{tag, attrs, children}, rest}
  end

  defp number(other, items), do: {other, items}
end
