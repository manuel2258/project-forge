defmodule ForgeWeb.CodeTest do
  @moduledoc """
  Code drawn as numbered rows, plain (`ForgeWeb.Code`). The server colours nothing, so what is held
  here is what a failure of the colouring leaves: the lines in their order, numbered from where they
  were cut, text escaped, and the language named only for the browser to read.
  """

  use ForgeTest.Case, tier: :unit

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias ForgeWeb.Code

  @hostile "</span><script>alert(1)</script>"

  describe "lines/1" do
    test "a final newline ends the last line and does not start another" do
      assert Code.lines("a\nb\n") == ["a", "b"]
      assert Code.lines("a\nb") == ["a", "b"]
      assert Code.lines("a\n\n") == ["a", ""]
    end

    test "a carriage return before a newline is part of the break" do
      assert Code.lines("a\r\nb\r\n") == ["a", "b"]
    end

    test "an empty file is one empty line, as an editor numbers it" do
      assert Code.lines("") == [""]
    end
  end

  describe "hang/1" do
    # A wrapped line's rest hangs under its own indent and two more (`code.css`): at the code's
    # first column it read as a new line of code.
    test "is the line's own indent and two more, a tab as four" do
      assert Code.hang("def x, do: 1") == 2
      assert Code.hang("        order_by: [desc: s.score,") == 10
      assert Code.hang("\t\tx") == 10
    end
  end

  describe "code/1" do
    test "draws every line numbered from `first`, with the hang set on each" do
      assigns = %{lines: ["a", "    b"]}
      html = rendered_to_string(~H"<Code.code lines={@lines} first={14} />")

      assert html =~ ~s|data-line="14"|
      assert html =~ ~s|data-line="15"|
      assert html =~ ~s|style="--hang: 2ch"|
      assert html =~ ~s|style="--hang: 6ch"|
      assert html =~ ~s|data-code-first="14"|
    end

    test "names the language for the browser only when it has one" do
      assigns = %{lines: ["x = 1"]}

      with_lang = rendered_to_string(~H"<Code.code lines={@lines} lang=\"elixir\" />")
      assert with_lang =~ ~s|data-code-lang="elixir"|
      assert with_lang =~ ~s|data-code-kind="lines"|

      plain = rendered_to_string(~H"<Code.code lines={@lines} />")
      refute plain =~ "data-code-lang"
      refute plain =~ "data-code-kind"
    end

    test "text is escaped, in any language" do
      assigns = %{lines: [@hostile]}

      for html <- [
            rendered_to_string(~H"<Code.code lines={@lines} />"),
            rendered_to_string(~H"<Code.code lines={@lines} lang=\"elixir\" />")
          ] do
        refute html =~ "<script>"
        assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      end
    end

    test "marks add a class to the rows they name by number" do
      assigns = %{lines: ["a", "b", "c"], marks: %{6 => "code-line--add"}}
      html = rendered_to_string(~H"<Code.code lines={@lines} first={5} marks={@marks} />")

      rows = html |> String.split("<div") |> Enum.filter(&(&1 =~ "data-line="))
      assert length(rows) == 3
      assert [marked] = Enum.filter(rows, &(&1 =~ "code-line--add"))
      assert marked =~ ~s|data-line="6"|
    end

    test "other attributes and classes ride on the block" do
      assigns = %{lines: ["a"], class: "border", file: "a"}
      html = rendered_to_string(~H"<Code.code lines={@lines} class={@class} data-file={@file} />")
      assert html =~ ~s|class="code border"|
      assert html =~ ~s|data-file="a"|
    end
  end
end
