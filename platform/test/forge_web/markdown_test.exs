defmodule ForgeWeb.MarkdownTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.Markdown

  defp html(markdown), do: markdown |> Markdown.to_html(%{}) |> Phoenix.HTML.safe_to_string()

  test "renders headings, paragraphs and fenced code" do
    out = html("# Plan\n\nDo the thing.\n\n```elixir\nIO.puts(1)\n```\n")
    assert out =~ "<h1>Plan</h1>"
    assert out =~ "<p>Do the thing.</p>"
    assert out =~ "<pre>" and out =~ "IO.puts(1)"
  end

  describe "a fenced block's language, for the browser to colour it in" do
    test "is the id of the grammar the info string names, as data and never as a class" do
      assert html("```elixir\nIO.puts(1)\n```\n") =~ ~s|<code data-code-lang="elixir">|
      assert html("```cs\nvar x = 1;\n```\n") =~ ~s|data-code-lang="csharp"|
      assert html("```vb\nDim x\n```\n") =~ ~s|data-code-lang="vb"|
      refute html("```elixir\nx\n```\n") =~ "class="
    end

    test "is nothing for a name no grammar has, and nothing the author typed is kept" do
      out = html("```nonsense\nx\n```\n")
      refute out =~ "data-code-lang"
      refute out =~ "nonsense"
      out = html("```\"onmouseover=alert(1)\nx\n```\n")
      refute out =~ "data-code-lang"
      refute out =~ "onmouseover"
      refute html("```\nplain\n```\n") =~ "data-code-lang"
    end

    test "is not set on inline code" do
      out = html("use `elixir` here\n")
      refute out =~ "data-code-lang"
      assert out =~ ~s|<code class="code-inline">elixir</code>|
    end

    test "the scrubber keeps a language only when it is a grammar's id" do
      assert Markdown.Scrubber.scrub_attribute("code", {"data-code-lang", "csharp"}) ==
               {"data-code-lang", "csharp"}

      assert Markdown.Scrubber.scrub_attribute("code", {"data-code-lang", "../x"}) == nil
      assert Markdown.Scrubber.scrub_attribute("div", {"data-code-lang", "csharp"}) == nil
    end
  end

  test "strips front matter, with or without a BOM, and leaves a lone rule alone" do
    assert html("---\noutcome: done\n---\n# Plan\n") =~ "<h1>Plan</h1>"
    refute html("---\noutcome: done\n---\n# Plan\n") =~ "outcome"
    bom = html("﻿---\noutcome: done\r\n---\r\n# Plan\n")
    assert bom =~ "<h1>Plan</h1>"
    refute bom =~ "outcome"
    assert Markdown.strip_front_matter("---\n\nnot front matter") =~ "not front matter"
  end

  test "nothing an agent typed reaches the page as HTML" do
    out = html("Hi <script>alert(1)</script> and `<img src=x onerror=alert(1)>` there\n")
    refute out =~ "<script"
    refute out =~ "<img"
    assert out =~ "&lt;img src=x onerror=alert(1)&gt;"

    out = html("```\n<b>raw</b>\n```\n")
    refute out =~ "<b>"
    assert out =~ "&lt;b&gt;raw&lt;/b&gt;"
    refute out =~ "&amp;lt;"

    out = html("[click](javascript:alert(1))\n")
    refute out =~ "javascript:"
  end

  describe "markdown the renderer cannot parse" do
    # `md` 0.13.1 raises on reference links and footnotes — ordinary constructs a
    # citation-heavy verification report uses. Every call site renders at mount, so one such
    # document made the ticket, review and chat pages raise for ever: an agent could deny the
    # operator the exact surfaces where merges are approved and money is spent.
    #
    # The renderer degrades to escaped plain text rather than taking the page with it.
    test "a reference link degrades instead of raising" do
      html = html("[a][1]\n\n[1]: https://example.com")

      assert html =~ "example.com"
      refute html =~ "<script"
    end

    test "a footnote degrades instead of raising" do
      html = html("A claim.[^1]\n\n[^1]: the evidence")

      assert html =~ "the evidence"
    end

    test "the fallback still escapes, so unparseable markdown is not an XSS hole" do
      # A footnote forces the fallback; the script tag rides along in the same document.
      html = html("A claim.[^1]\n\n[^1]: note\n\n<script>alert(1)</script>")

      refute html =~ "<script>"
      assert html =~ "&lt;script&gt;"
    end
  end

  # -- references (`docs/design/ui.md` § Documents → References) -------------------------------

  @png %{where: {:ticket, "game", 3}, name: "screenshots/q.png", version: 2, raster?: true}
  @addr "/tickets/game/3/artifacts/screenshots%2Fq.png/2"

  defp drawn(markdown, resolved),
    do: markdown |> Markdown.to_html(resolved) |> Phoenix.HTML.safe_to_string()

  describe "an image that resolved to a raster blob" do
    test "is an image linked to its numbered address, fetched when near" do
      out = drawn("![queue](screenshots/q.png)", %{"screenshots/q.png" => {:ok, @png}})

      assert [{"a", [{"href", @addr}], [{"img", attrs, _}]}] =
               out |> Floki.parse_fragment!() |> Floki.find("a")

      assert Enum.sort(attrs) ==
               [{"alt", "queue"}, {"decoding", "async"}, {"loading", "lazy"}, {"src", @addr}]
    end

    test "inside a link it is not wrapped in a second one, and a figure draws it too" do
      resolved = %{
        "screenshots/q.png" => {:ok, @png},
        "plan.md" => {:ok, %{@png | name: "plan.md", raster?: false}}
      }

      out = drawn("[![in](screenshots/q.png)](plan.md)", resolved)
      assert length(Floki.find(Floki.parse_fragment!(out), "a")) == 1
      assert out =~ ~s(src="#{@addr}")

      figure = drawn("!![caption](screenshots/q.png)", resolved)
      assert figure =~ ~s(<img) and figure =~ "caption"
    end

    test "a chat's address is the chat's" do
      found = %{@png | where: {:chat, "c1"}, name: "n.md", raster?: true}
      assert drawn("![x](n.md)", %{"n.md" => {:ok, found}}) =~ "/chats/c1/artifacts/n.md/2"
    end
  end

  # Criteria 11 and 22: no cap on images, a long name is contained in its note (the CSS wraps it).
  describe "many images and long names" do
    test "every resolved image is drawn, however many, each lazy" do
      out =
        drawn(
          Enum.map_join(1..2_000, "\n\n", fn _ -> "![x](screenshots/q.png)" end),
          %{"screenshots/q.png" => {:ok, @png}}
        )

      html = Floki.parse_fragment!(out)
      assert length(Floki.find(html, "img")) == 2_000
      assert Floki.attribute(Floki.find(html, "img"), "loading") |> Enum.uniq() == ["lazy"]
    end

    test "a 200-character name sits whole in its note" do
      name = String.duplicate("a", 196) <> ".png"
      out = drawn("![](#{name})", %{name => {:error, {:missing, :ticket}}})
      assert [note] = out |> Floki.parse_fragment!() |> Floki.find("span.ref-note code")
      assert Floki.text(note) == name
    end
  end

  describe "every other image is a note and never an <img>" do
    test "whatever it points at, and whatever the caller resolved" do
      svg = %{@png | name: "a.svg", raster?: false}

      for {target, resolved, note} <- [
            {"screenshots/q.png", {:error, {:missing, :ticket}}, "is not on this ticket"},
            {"screenshots/q.png", {:error, {:missing, :chat}}, "is not in this conversation"},
            {"screenshots/q.png", {:error, {:missing, 34}}, "is not on ticket 34"},
            {"screenshots/q.png@5", {:error, {:no_version, 5}}, "has no such version"},
            {"archive/99/q.png", {:error, {:no_ticket, 99}}, "this project has no ticket 99"},
            {"a.svg", {:ok, svg}, "is not drawn as an image"},
            {"https://x.test/a.png", {:error, :outside}, "images from outside the project"},
            {"data:image/png;base64,AAAA", {:error, :outside}, "images from outside"},
            {"//x.test/a.png", {:error, :outside}, "images from outside"},
            {"/tickets/game/1/artifacts/x/1", {:error, :outside}, "images from outside"},
            {"notes.md", {:ok, %{svg | where: {:chat, "c"}}}, "is not drawn as an image"},
            {"shot.png", {:ok, Map.put(@png, :withdrawn?, true)}, "withdrawn"},
            {"never-resolved.png", nil, "is not shown"}
          ] do
        resolved_map = if resolved, do: %{target => resolved}, else: %{}
        out = drawn("![alt](#{target})", resolved_map)

        refute out =~ "<img", target
        assert out =~ ~s(<span class="ref-note">alt — <code>), target
        assert out =~ note, target
      end
    end

    test "even when the caller resolved nothing at all, and with no alt text the name alone" do
      for markdown <- [
            "![](screenshots/q.png)",
            "![x](screenshots/q.png)",
            "!![cap](screenshots/q.png)",
            "![x](<script>)"
          ] do
        refute drawn(markdown, %{}) =~ "<img", markdown
      end

      assert drawn("![](screenshots/q.png)", %{}) =~
               ~s(<span class="ref-note"><code>screenshots/q.png</code>)
    end

    test "when the parser raises the fallback has no image either" do
      # `md` 0.13.1 raises on a footnote; the plain fallback escapes everything.
      out =
        drawn("![x](screenshots/q.png) [^1]\n\n[^1]: note", %{"screenshots/q.png" => {:ok, @png}})

      refute out =~ "<img"
    end

    test "markup in the alt, the name and the link text is text" do
      hostile = ~s|<script>alert(1)</script> & "q" <img src=x onerror=y>|
      out = drawn("![#{hostile}](screenshots/<b>q.png)", %{})
      refute out =~ "<script"
      refute out =~ "<img"
      refute out =~ "<b>"
      assert out =~ "&lt;script"

      link = drawn("[<i>x</i> <script>](plan.md)", %{})
      refute link =~ "<script"
      refute link =~ "<i>"
    end
  end

  describe "links" do
    # A link in a sentence cannot open in place, so it opens the version's page, with Raw one
    # button further; a picture's link is its bytes, which is what an image is read as
    # (`ui.md` § Reading an artifact).
    test "one that resolved goes to the numbered version's page, an image to its bytes" do
      found = %{@png | raster?: false, name: "plan.md"}
      out = drawn("[the plan](plan.md)", %{"plan.md" => {:ok, found}})
      assert out =~ ~s(<a href="/tickets/game/3/artifacts/plan.md/2/read">the plan</a>)

      out = drawn("[the shot](q.png)", %{"q.png" => {:ok, @png}})
      assert out =~ ~s(<a href="#{@addr}">the shot</a>)
    end

    test "one that did not keeps its words and loses its target" do
      for target <- ["plan.md", "docs/design/ui.md", "javascript:alert(1)", "/tickets/p/1/x"] do
        out = drawn("[the words](#{target})", %{target => {:error, :outside}})
        assert out =~ "the words"
        refute out =~ "href", target
      end
    end

    test "https:/path and https:name have no host, so they are not left as they are" do
      for target <- ["https:/oidc/github", "https:plan.md", "http:oidc"] do
        out = drawn("[x](#{target})", %{})
        refute out =~ "href", target
        assert out =~ "x"
      end
    end

    test "http, https, mailto and #fragment are left as they are" do
      out = drawn("[a](https://x.test/a) [b](http://x.test) [c](mailto:a@b.test) [d](#top)", %{})

      for href <- ["https://x.test/a", "http://x.test", "mailto:a@b.test", "#top"],
          do: assert(out =~ ~s(href="#{href}"))
    end
  end

  test "references/1 lists what needs resolving once: images and links but the kept ones" do
    refs = fn markdown -> markdown |> Markdown.parse() |> Markdown.references() end

    assert Enum.sort(refs.("![a](x.png) ![b](x.png) [c](plan.md) [d](https://x.test)")) ==
             ["plan.md", "x.png"]

    assert refs.("[e](#f) [g](mailto:a@b.test) [h](HTTP://x.test)") == []
    assert refs.("[![g](y.png)](z.md)") == ["z.md", "y.png"]
    assert refs.("[^1]\n\n[^1]: n") == []
  end

  # `md` leaves some text raw: double-backtick spans and what follows an unclosed `{{`. The
  # sanitiser's checks are lexical, so a raw `<img>` or `<a>` used to reach the page, and with it
  # a GET to any path of the platform with the reader's cookies (criteria 7, 9, 25, 28).
  describe "raw text md leaves unescaped" do
    test "never becomes an <img> or a link the resolver did not make" do
      for markdown <- [
            ~s|``<img src="/tickets/../oidc/github">``|,
            ~s|hi {{<img src="/tickets/a/1/artifacts/x/1">|,
            ~s|``<img src="/tickets/p/1/artifacts/x/1">``|,
            ~s|``<a href="plan.md">x</a>``|,
            ~s|``<a href="/tickets/p/1/artifacts/x/1">x</a>``|,
            ~s|hi {{<a href="plan.md">x</a>|,
            ~s|``<script>alert(1)</script>``|,
            ~s|`<img src=x onerror=y>`|
          ] do
        out = drawn(markdown, %{})
        refute out =~ "<img", markdown
        refute out =~ "<a ", markdown
        refute out =~ "<script", markdown
        assert out =~ "&lt;", markdown
      end
    end
  end

  describe "the scrubber, behind the renderer" do
    # What the renderer builds is the only `img` and `a` the scrubber lets through, whatever raw
    # HTML reaches it; so it is also tested on raw HTML, where it is the only thing standing.
    defp scrub(html), do: HtmlSanitizeEx.Scrubber.scrub(html, ForgeWeb.Markdown.Scrubber)

    test "keeps an artifact route's img and nothing else" do
      for src <- [
            "/tickets/p/1/artifacts/a/1",
            "/chats/c1/artifacts/n.md/12",
            "/tickets/p/3/artifacts/shots%2Fq.png/2"
          ] do
        assert scrub(~s(<img src="#{src}" loading="lazy" onerror="x">)) =~ ~s(src="#{src}"), src
      end

      for src <- [
            "https://x.test/a.png",
            "http://x.test/a.png",
            "/other",
            "data:image/png;base64,AA",
            "//x.test/a",
            "a.png",
            "/tickets/p/1/artifacts/a/1/extra",
            "/tickets/p/1/artifacts/a/0",
            "/tickets/p/0/artifacts/a/1",
            "/tickets/p/1/artifacts/..\\..\\oidc\\github/1",
            "/tickets/..\\oidc\\github\\x/1/artifacts/n/1",
            "/tickets/p/1/artifacts/a\\b/1",
            "/tickets/p/1/artifacts/a\u0001b/1",
            "/tickets/p\u0001q/1/artifacts/n/1",
            "/tickets/p\u007fq/1/artifacts/n/1",
            "/tickets/p/1/artifacts/a\u007fb/1",
            "/chats/..\\x/artifacts/n/1",
            "/chats/a\\b/artifacts/n/1",
            "/chats/a\u0001b/artifacts/n/1",
            "/chats/a\u007fb/artifacts/n/1",
            "/ticketsx/p/1/artifacts/a/1",
            "/tickets/../oidc/github",
            "/tickets/p/1/artifacts/../1",
            "/tickets/p/1/artifacts/%2e%2e/1",
            "/tickets/%2E%2e/1/artifacts/a/1",
            "/tickets/p/1/artifacts/a/1?x=1"
          ] do
        refute scrub(~s(<img src="#{src}">)) =~ "src=", src
      end

      refute scrub(~s(<img src="/tickets/p/1/artifacts/a/1" onerror="x">)) =~ "onerror"
      assert scrub(~s(<span class="ref-note">x</span>)) =~ "ref-note"
      refute scrub(~s(<span class="other" style="x">x</span>)) =~ "class"
    end

    test "keeps an a's href only when it is a route, a fragment or http, https, mailto" do
      for href <- [
            "/tickets/p/1/artifacts/a/1",
            "/chats/c1/artifacts/n.md/1",
            "/tickets/p/1/artifacts/a/1/read",
            "/chats/c1/artifacts/n.md/1/read",
            "#top",
            "https://x.test/a",
            "HTTP://x.test",
            "mailto:a@b.test"
          ] do
        assert scrub(~s(<a href="#{href}">x</a>)) =~ ~s(href="#{href}"), href
      end

      for href <- [
            "javascript://%0aalert(1)",
            "data://text/html,x",
            "ftp://x.test/a",
            "https:/oidc/github",
            "https:plan.md",
            "plan.md",
            "./plan.md",
            "/tickets/p/1",
            "/oidc/github",
            "//x.test",
            "javascript:alert(1)",
            "data:text/html,x",
            # `/read` is a suffix on an artifact route and on nothing else.
            "/read",
            "/tickets/p/1/read",
            "/tickets/p/1/artifacts/a/0/read",
            "/tickets/p/1/artifacts/../1/read",
            "/tickets/p/1/artifacts/a/1/readx",
            "/tickets/p/1/artifacts/a/1/read/read",
            "/oidc/github/read"
          ] do
        refute scrub(~s(<a href="#{href}">x</a>)) =~ "href", href
      end

      # An image is the version's bytes, never its page.
      refute scrub(~s(<img src="/tickets/p/1/artifacts/a/1/read">)) =~ "src=", "img /read"
    end
  end

  describe "what the parser loses, put back" do
    test "the space after inline code that opens bold, emphasis or a list item" do
      assert html("**`bin/look` is broken**") =~ ~s|bin/look</code> is broken|
      assert html("- `foo` does x") =~ ~s|foo</code> does x|
      assert html("_`a` b_") =~ ~s|a</code> b|
      # Written without a space, it stays without one: the source decides.
      assert html("- `Job`s and more") =~ ~s|Job</code>s and more|
      # Punctuation was never trimmed, and gains nothing.
      assert html("**`a`, b**") =~ ~s|a</code>, b|

      # A source with both, for the same code and text, cannot say which a span was: neither gains.
      both = html("- `a`bc\n\n**`a` bc**")
      assert both =~ ~s|a</code>bc</li>|
    end

    # A list of code-first items is what an agent writes for a file list or a test report, and the
    # space is decided for each from the source, which is read once. How long that takes is not
    # asserted: a timing is not a test's to wait for (`docs/design/testing.md` § Time is not waited
    # for). Review measured it, twice, by hand: reading the source for each item took 43 s for 4,000
    # items with different codes, and scanning what followed a code for each item took 24 s for
    # 4,000 items with the same code and short texts. What a test can say is that every item of both
    # shapes still gets its space, and the second shape is the one that needs a short text looked
    # up among the texts that followed the same code.
    test "every item of a long list of code-first items keeps the space after its code" do
      distinct = Enum.map_join(1..400, "\n", &"- `code_#{&1}` does thing #{&1}")
      out = html(distinct)

      for n <- [1, 200, 400], do: assert(out =~ "code_#{n}</code> does thing #{n}")
      refute out =~ "</code>does"

      same = Enum.map_join(1..400, "\n", &"- `ok` t#{&1}")
      out = html(same)

      # `t1` is a prefix of what follows others (`t10`, `t100`), and `t400` of nothing else: all get it.
      for n <- [1, 10, 100, 399, 400], do: assert(out =~ "ok</code> t#{n}</li>")
      refute out =~ "</code>t"
    end

    test "a list nested in an item is drawn inside that item" do
      assert html("1. one\n   - sub\n2. two") =~
               ~s|<ol><li>one<ul><li>sub</li></ul></li><li>two</li></ol>|
    end

    test "an ordered list keeps the number it starts at" do
      assert html("4. four\n5. five") =~ ~s|<ol start="4"><li>four</li>|
      refute html("1. one\n2. two") =~ "start="
      # The second list of a text, after a paragraph, and a nested one inside a first.
      out = html("1. a\n   3. nested\n   4. more\n2. b\n\nText.\n\n7. seven")
      assert out =~ ~s|<ol start="3"><li>nested</li>|
      assert out =~ ~s|<ol start="7"><li>seven</li>|
      # A numbered line in fenced code is not an item and does not shift the count.
      assert html("```\n9. not a list\n```\n\n2. two") =~ ~s|<ol start="2">|
      # `md` reads `1.` and not `1)`, so a `1)` line is no item and takes no number from the list.
      assert html("1) not a list\n\n3. three\n4. four") =~ ~s|<ol start="3"><li>three</li>|
    end

    test "an item's next line after code stays in the item, and the items after it in the list" do
      assert html("- `mix test`\n  runs it\n- next") ==
               "<ul><li><code class=\"code-inline\">mix test</code>\nruns it</li><li>next</li></ul>"

      # Twice in one list, and numbered: the count goes on across the rejoined items.
      assert html("3. `a`\n   x\n4. `b`\n   y\n5. c") ==
               ~s|<ol start="3"><li><code class="code-inline">a</code>\nx</li><li><code class="code-inline">b</code>\ny</li><li>c</li></ol>|

      # A paragraph after a list with no item after it is a paragraph.
      assert html("- `a`\n\nAfter.") ==
               ~s(<ul><li><code class="code-inline">a</code></li></ul><p>After.</p>)
    end

    test "emphasis and strong as CommonMark has them" do
      assert html("*em* _em_ **strong** __strong__") ==
               "<p><em>em</em> <i>em</i> <strong>strong</strong> <strong>strong</strong></p>"
    end
  end

  # Ticket 126: `md` writes an `li` outside any list after a fenced block or a quote inside an item,
  # and a browser reads such an `li` as the end of the item around it. Everything here is parsed as
  # a browser does (`LazyHTML`, which is what LiveView's test DOM uses): `Floki` is mochiweb, the
  # sanitiser's own parser, and sees nothing wrong with this output.
  describe "a list item is always in a list, so a document stays in its box" do
    defp items(out) do
      doc = LazyHTML.from_fragment(out)

      {doc |> LazyHTML.query("li") |> count(),
       doc |> LazyHTML.query("ul > li, ol > li") |> count()}
    end

    defp count(nodes), do: nodes |> LazyHTML.to_tree() |> length()

    # The place a chat message is drawn: a `div` in an `li` of an `ol`, with a second message and a
    # paragraph after it. Whatever leaves the `div` shows as a changed count or a moved node.
    defp inside_a_message(out) do
      LazyHTML.from_document(
        ~s|<ol id="m"><li id="s0"><div id="d">#{out}</div></li><li id="s1">x</li></ol><p id="after">y</p>|
      )
    end

    defp contained?(out) do
      doc = inside_a_message(out)

      count(LazyHTML.query(doc, "#m > li")) == 2 and
        count(LazyHTML.query(doc, "#m > #s0 > #d")) == 1 and
        count(LazyHTML.query(doc, "#m + #after")) == 1
    end

    test "the attached message's shape: items after code and a nested list are items of a list" do
      out = html("- a\n  ```\n  x\n  ```\n  - n1\n  - n2\n- b\n- c\n")

      assert {total, in_lists} = items(out)
      assert total == in_lists
      assert total == 5
      assert contained?(out)

      # `b` and `c` are bullets of a list, after the nested list's.
      assert out =~ "<li>b</li><li>c</li>"
    end

    test "an item after a quote in an item" do
      out = html("- a\n  > q\n- b\n")
      assert {2, 2} = items(out)
      assert contained?(out)
    end

    test "an item after a first item indented further than it" do
      out = html("  - n\n- a\n")
      assert {2, 2} = items(out)
      assert contained?(out)
    end

    test "Markdown that already draws correctly is not changed, in what it is nor where its items go" do
      assert html("  cont\n1. one\n    - nn\n   1. sub\n- a\n") ==
               "<p>cont</p><ol><li>one<ul><li>nn\n</li><li>sub</li><li>a</li></ul></li></ol>"
    end

    # Every sequence of up to three fragments of an alphabet of the shapes lists are written in.
    # Which of them the parser gets wrong is not known and not the point: the guarantee is on what
    # comes out. It fails with `ForgeWeb.Markdown.Contain` taken out: `  - n` then `- a` alone
    # puts an `li` outside a list.
    test "no combination of lists, code, quotes and tables leaves its box" do
      alphabet = [
        "- a\n",
        "  - n\n",
        "   - m\n",
        "1. o\n",
        "  ```\n  x\n  ```\n",
        "```\nx\n```\n",
        "  > q\n",
        "> q\n",
        "| a | b |\n|---|---|\n| 1 | 2 |\n",
        "### 1. T\n",
        "para\n",
        "\n"
      ]

      sequences =
        for a <- alphabet, b <- ["" | alphabet], c <- ["" | alphabet], do: a <> b <> c

      assert length(sequences) == 12 * 13 * 13

      escaped = Enum.reject(sequences, &contained?(html(&1)))
      assert escaped == []
    end

    test "the rule moves an `li` into a list and nothing else" do
      alias ForgeWeb.Markdown.Contain

      tree = [
        {"ul", [], [{"li", [], ["a"]}]},
        " ",
        {"li", [], ["b"]},
        {"p", [], ["x", {"li", [], ["c"]}]},
        {"li", [], ["d"]},
        "text",
        {"li", [], ["e"]},
        {"ol", [{"start", "3"}], [{"li", [], [{"div", [], [{"li", [], ["f"]}]}]}]}
      ]

      assert Contain.contain(tree) == [
               {"ul", [], [{"li", [], ["a"]}, " ", {"li", [], ["b"]}]},
               {"p", [], ["x", {"ul", [], [{"li", [], ["c"]}]}]},
               {"ul", [], [{"li", [], ["d"]}]},
               "text",
               {"ul", [], [{"li", [], ["e"]}]},
               {"ol", [{"start", "3"}],
                [{"li", [], [{"div", [], [{"ul", [], [{"li", [], ["f"]}]}]}]}]}
             ]

      # A single node and a text are lists, as the writer takes them.
      assert Contain.contain({"li", [], ["z"]}) == [{"ul", [], [{"li", [], ["z"]}]}]
      assert Contain.contain("text") == ["text"]
    end
  end
end
