defmodule ForgeWeb.Code do
  @moduledoc """
  Code as rows of numbered lines, **drawn plain** (`docs/design/ui.md` § Colour in the browser). The
  server colours nothing: it says which language the block is in (`data-code-lang`, by
  `ForgeWeb.CodeLanguage`) and the browser colours the lines that are near the screen
  (`assets/js/code_colour.js`, Shiki), so a page never waits for a highlighter and a file of any size
  draws at once.

  Plain is what every failure of the colouring leaves — a language with no grammar, a grammar that
  does not load, a line too long to colour, a browser with scripting off — and the lines, their
  numbers and their tints are the same either way, so a caller never has to ask which it got.

  `lines/1` splits a file's text into the lines this draws, the way an editor numbers them.
  """

  use Phoenix.Component

  @doc """
  `source` as its lines: a final newline ends the last line rather than starting another, and `\\r\\n`
  is one line break.
  """
  @spec lines(String.t()) :: [String.t()]
  def lines(source) when is_binary(source) do
    source
    |> String.replace_suffix("\n", "")
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing(&1, "\r"))
  end

  @doc """
  Lines drawn as rows: each one's number in a gutter a reader's selection skips, its text wrapping
  rather than scrolling sideways (`code.css`).

  `first` numbers a slice from where it was cut (an excerpt of lines 14–19 is numbered from 14),
  `marks` adds a class to the rows it names by number — the lines a change added, the lines an
  excerpt showed (`docs/design/ui.md` § Changes) — and `lang` is the language the browser colours it
  as, nil for none.
  """
  attr :lines, :list, required: true, doc: "the lines' text"
  attr :first, :integer, default: 1, doc: "the number of the first line drawn"
  attr :marks, :map, default: %{}, doc: "`%{number => class}` for the rows to mark"
  attr :lang, :string, default: nil, doc: "a grammar id of `ForgeWeb.CodeLanguage`"
  attr :class, :any, default: nil, doc: "added to the block's own classes"
  attr :rest, :global

  def code(assigns) do
    ~H"""
    <div
      class={["code", @class]}
      translate="no"
      data-code-lang={@lang}
      data-code-kind={@lang && "lines"}
      data-code-first={@first}
      {@rest}
    >
      <div
        :for={{line, number} <- Enum.with_index(@lines, @first)}
        class={["code-line", @marks[number]]}
        data-line={number}
      >
        <span class="code-number" aria-hidden="true">{number}</span><span
          class="code-text"
          style={"--hang: #{hang(line)}ch"}
        >{line}</span>
      </div>
    </div>
    """
  end

  @doc """
  How far a wrapped line's continuation hangs, in characters: the line's own indent and two
  more, so the rest of `order_by: [desc: s.score,` sits under its own line and never back at the
  code's first column, where it read as a new line (UX pass, B4, C12). A tab is four, as
  `tab-size` draws it.
  """
  @spec hang(String.t()) :: non_neg_integer()
  def hang(line) when is_binary(line) do
    [indent] = Regex.run(~r/^[ \t]*/, line)
    String.length(String.replace(indent, "\t", "    ")) + 2
  end
end
