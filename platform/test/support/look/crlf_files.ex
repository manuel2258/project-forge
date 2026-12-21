defmodule Forge.Look.CrlfFiles do
  @moduledoc """
  Source files whose lines hold a carriage return, as the browser's colouring has to meet them
  (`assets/js/code_colour.js`, `docs/design/ui.md` § Colour in the browser; ticket 125): committed as
  bytes by the setups `Changes` and `RepoFile`, and read back by the tests that compare every drawn row
  with its line.

  - `:added` — C#, UTF-8 with a BOM, every line ending CRLF; a change adds it.
  - `:before` and `:after` — C#, CRLF; `:before` is on `main` and `:after` is what a change makes of it
    (a line changed, two taken out, one added, far enough apart to be separate hunks).
  - `:cr` — C#, LF endings but for one line holding a lone CR in its middle, which git counts as one
    line and an HTML parser as two.

  Every line holds a keyword of the language outside any string, so that a row left plain is a row
  the colourer did not reach.
  """

  @bom "\uFEFF"

  @doc "The bytes of a file."
  @spec bytes(:added | :before | :after | :cr) :: binary()
  def bytes(:added), do: join(lines(:added), "\r\n")
  def bytes(:before), do: join(lines(:before), "\r\n")
  def bytes(:after), do: join(lines(:after), "\r\n")
  def bytes(:cr), do: join(lines(:cr), "\n")

  @doc """
  The lines of a file by number, with no line ending: the BOM on the first line of `:added`, and
  the lone CR of `:cr` still in its line (the browser's parser makes a line break of it).
  """
  @spec lines(:added | :before | :after | :cr) :: [String.t()]
  def lines(:added), do: [@bom <> "using System;" | Enum.map(2..40, &line/1)]
  def lines(:before), do: Enum.map(1..40, &line/1)

  def lines(:after) do
    before = lines(:before)

    before
    |> List.replace_at(3, "    public int Changed4() => 4000;")
    |> List.delete_at(28)
    |> List.delete_at(28)
    |> List.insert_at(35, "    public string Extra = \"added\";")
  end

  def lines(:cr) do
    List.replace_at(
      Enum.map(1..12, &line/1),
      2,
      "    public int A3() => 3;\r    public int B3() => 3;"
    )
  end

  defp line(n) when rem(n, 2) == 0, do: "    public int Get#{n}() => #{n};"
  defp line(n), do: "    public string Name#{n} = \"value #{n}\";"

  defp join(lines, eol), do: Enum.join(lines, eol) <> eol
end
