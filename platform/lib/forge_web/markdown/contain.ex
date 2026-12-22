defmodule ForgeWeb.Markdown.Contain do
  @moduledoc """
  The rule that keeps a document's Markdown inside its box: **every `li` the renderer writes is
  the child of a `ul` or an `ol`.**

  A browser reads a list item with no list as the end of the item around it
  (HTML5's "in body" rule for a `li` start tag walks up through `div`, `p` and inline elements to
  the nearest open `li` and closes it). A chat message and a job's stream entry are both `li`s, so
  an `li` that `md` wrote outside a list closed the message itself: the rest of it spilled into the
  message list, the end tags that followed closed the list, the scroll pane and the column, and
  every later message landed somewhere in the frame (ticket 126). `HtmlSanitizeEx` parses with
  mochiweb, which closes an open `li` only for a `li` directly inside it, so the sanitiser saw
  nothing wrong: a guard with a different model from the operation it guards.

  The rule is applied to the tree the sanitiser writes out, after it has scrubbed it, so that no
  step comes after it and a tag the scrubber strips cannot move an `li` once the rule has looked.
  Everywhere except a `ul`'s or an `ol`'s own children:

  - a run of `li`s (whitespace between them belongs to the run) that directly follows a `ul` or an
    `ol` is appended to it, as `ForgeWeb.Markdown.Repair` rejoins its one shape;
  - any other run is wrapped in a new `ul`.

  Markdown that already draws correctly has no `li` outside a list, so it is not changed.

  **What the guarantee rests on.** The rule looks at `li`s that are children of the nodes it walks,
  and every tag the scrubber allows is walked. It does not hold for a tree that no Markdown renders
  to: a `table` with a list, or a `table`, as its direct child (outside any cell) can still let an
  `li` escape, and `md` never writes one. If `md` is upgraded, recheck that.
  """

  alias HtmlSanitizeEx.Parser

  @lists ["ul", "ol"]

  @doc "The sanitiser's tree (a node or a list of them) as a list in which every `li` is in a list."
  @spec contain(term()) :: [term()]
  def contain(tree), do: tree |> List.wrap() |> List.flatten() |> nodes()

  # A node list that is not a list's own children: the root, and the children of everything else.
  defp nodes(list) do
    list
    |> Enum.map(&inside/1)
    |> Enum.reduce([], &place/2)
    |> Enum.reverse()
    |> Enum.map(&close/1)
  end

  # A list's own children are `li`s and stay where they are; what is inside them is contained.
  defp inside({tag, attrs, kids}) when tag in @lists and is_list(kids),
    do: {tag, attrs, Enum.map(kids, &inside/1)}

  defp inside({tag, attrs, kids}) when is_list(kids), do: {tag, attrs, nodes(kids)}
  defp inside(other), do: other

  # `acc` is reversed, and a list in it is held open as `{:open, tag, attrs, reversed_kids}`, so that
  # a run of n bare items is n steps and not n copies of the list. `nodes/1` closes them again.
  # An `li` takes the whitespace before it and joins the list before that, or opens a list of its own.
  defp place({"li", _attrs, _kids} = li, acc) do
    {blank, rest} = Enum.split_while(acc, &blank?/1)

    case rest do
      [{:open, list, attrs, kids} | before] ->
        [{:open, list, attrs, [li | blank ++ kids]} | before]

      _no_list ->
        [{:open, "ul", [], [li]} | acc]
    end
  end

  defp place({list, attrs, kids}, acc) when list in @lists and is_list(kids),
    do: [{:open, list, attrs, Enum.reverse(kids)} | acc]

  defp place(node, acc), do: [node | acc]

  defp close({:open, list, attrs, kids}), do: {list, attrs, Enum.reverse(kids)}
  defp close(node), do: node

  # The sanitiser stands markers in for the whitespace between two tags while it parses
  # (`HtmlSanitizeEx.Parser`), and writes them back out afterwards; they are whitespace here too.
  defp blank?(text) when is_binary(text) do
    markers = Enum.map([:linebreak, :space, :tab], &marker/1)
    String.trim(String.replace(text, markers, "")) == ""
  end

  defp blank?(_node), do: false

  defp marker(:linebreak), do: List.to_string(Parser.replacement_for_linebreak())
  defp marker(:space), do: List.to_string(Parser.replacement_for_space())
  defp marker(:tab), do: List.to_string(Parser.replacement_for_tab())
end
