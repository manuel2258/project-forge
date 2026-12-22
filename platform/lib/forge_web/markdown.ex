defmodule ForgeWeb.Markdown do
  @moduledoc """
  Renders a document's Markdown for the browser. Agents wrote it, so nothing they typed may
  reach the page as HTML: every text `md` leaves raw (inline code, double-backtick spans, text
  after an unclosed `{{`) is escaped at the AST level, and the whole result is sanitised. Front
  matter is stripped textually since the page shows its fields itself.

  **The result never leaves its container**: every `li` it writes is inside a `ul` or an `ol`,
  because a browser reads an `li` with no list as the end of the `li` around the document (a chat
  message is one) and the rest of the page falls out of its place. `md` writes such items, and the
  sanitiser's parser does not see them, so the rule is applied to the tree the sanitiser writes out
  (`ForgeWeb.Markdown.Contain`, `docs/design/ui.md` § Documents).

  **References** (`docs/design/ui.md` § Documents → References): `![alt](name)` and `[text](name)`
  point at artifacts. `references/1` lists the targets, `Forge.References.resolve/2` answers them,
  and `to_html/2` / `render/2` draw the answers: the only `img` the page ever gets is one this
  module built from a resolved raster blob, and every other image is a note.
  """

  use Phoenix.VerifiedRoutes, endpoint: ForgeWeb.Endpoint, router: ForgeWeb.Router

  alias Forge.References

  @front_matter ~r/\A\x{FEFF}?---\r?\n.*?\r?\n---\r?\n/su

  # Left as they are, because they name something outside the product that a reader can follow.
  #
  # Requiring `//` is an equivalent mutant through `to_html/2`: a looser pattern keeps
  # `https:/oidc/github` here and the scrubber, which also requires it, drops the `href`. It is
  # tight here so that the two agree and neither is a lone defence.
  @kept ~r{\A(?:https?://|mailto:|#)}i

  @typedoc "What `Forge.References.resolve/2` answered for the references of one text."
  @type resolved :: %{String.t() => {:ok, References.found()} | {:error, References.reason()}}

  @type parsed :: {:md, String.t(), term()} | {:plain, String.t()}

  @doc """
  The Markdown parsed, or the text alone when the parser raises. Split from drawing so that a page
  with many paragraphs can parse each once, ask `references/1` of every one, resolve them all
  together and `render/2` them.
  """
  @spec parse(String.t() | nil) :: parsed()
  def parse(nil), do: {:plain, ""}

  def parse(markdown) when is_binary(markdown) do
    text = strip_front_matter(markdown)

    try do
      state = Md.parse(text)

      # What the parser loses — a space after code, a nested list's place, a list's first number —
      # is put back first, against the source (`ForgeWeb.Markdown.Repair`).
      ast =
        state.ast
        |> ForgeWeb.Markdown.Repair.repair(text)
        |> Enum.map(&escape_inline_code(&1, nil))

      {:md, text, %{state | ast: ast}}
    rescue
      # The renderer is a dependency and its parser raises on markdown people actually write:
      # `md` 0.13.1 dies on reference links (`[a][1]`) and on footnotes (`[^1]`), which is what
      # a citation-heavy verification report is made of. Every call site renders at mount, so
      # one such document used to make the ticket, review and chat pages raise for ever — an
      # agent could deny the operator the surfaces where merges are approved and money is spent,
      # by writing an ordinary footnote.
      #
      # Degrading is the right answer rather than a parser fix: the content is agent-written and
      # unbounded, so the next construct that raises should cost legibility and not the page.
      # The fallback escapes, so it is not a way around the sanitiser either.
      _error -> {:plain, text}
    end
  end

  @doc """
  The targets of the images and links in `parsed` that need resolving: every image's, and every
  link's but those left as they are (`http:`, `https:`, `mailto:`, `#fragment`). Unique.
  """
  @spec references(parsed()) :: [String.t()]
  def references({:plain, _text}), do: []

  def references({:md, _text, state}),
    do: state.ast |> Enum.reduce([], &collect/2) |> Enum.reverse() |> Enum.uniq()

  defp collect({:img, %{src: src}, _children}, acc) when is_binary(src), do: [src | acc]

  defp collect({:a, %{href: href}, children}, acc) when is_binary(href) do
    acc = if href =~ @kept, do: acc, else: [href | acc]
    Enum.reduce(children, acc, &collect/2)
  end

  defp collect({_tag, _attrs, children}, acc) when is_list(children),
    do: Enum.reduce(children, acc, &collect/2)

  defp collect(_other, acc), do: acc

  @doc """
  Draws Markdown. `resolved` is what `Forge.References.resolve/2` answered for
  `references/1`'s targets, and there is deliberately no way to leave it out: an image the caller
  did not resolve is a note and is never emitted as an `<img>`, so a caller that forgets gets
  notes where it wanted pictures and not a request to an address an agent chose.
  """
  @spec to_html(String.t() | nil, resolved()) :: Phoenix.HTML.safe()
  def to_html(nil, _resolved), do: Phoenix.HTML.raw("")
  def to_html(markdown, resolved), do: markdown |> parse() |> render(resolved)

  @doc "Resolves `markdown`'s own references against `scope` at `moment`, and draws it."
  @spec draw(
          String.t() | nil,
          References.scope(),
          References.moment() | Forge.Artifacts.Version.t()
        ) :: Phoenix.HTML.safe()
  def draw(nil, _scope, _moment), do: Phoenix.HTML.raw("")

  def draw(markdown, scope, moment) do
    parsed = parse(markdown)
    %{0 => resolved} = References.resolve(scope, [{0, moment, references(parsed)}])
    render(parsed, resolved)
  end

  @spec render(parsed(), resolved()) :: Phoenix.HTML.safe()
  def render({:plain, text}, _resolved), do: plain(text)

  def render({:md, text, state}, resolved) do
    ast = Enum.flat_map(state.ast, &walk(&1, resolved, false))

    %{state | ast: ast}
    |> Md.generate(format: :none)
    |> sanitise()
    |> Phoenix.HTML.raw()
  rescue
    # `Md.generate/2` is the same dependency, and the fallback is the same.
    _error -> plain(text)
  end

  # `HtmlSanitizeEx.Scrubber.scrub/2` with one step more, between scrubbing and writing out: every
  # `li` is put in a list (`ForgeWeb.Markdown.Contain`). Its own steps, in its own order.
  #
  # **Two equivalent mutants, so no test can fail on them (ticket 126's review).** The `""` clause
  # is `scrub/2`'s own and is kept for it: without it `""` goes through the steps and comes out
  # `""`. And `contain()` before `traverse` instead of after it changes no output for anything `md`
  # writes (11,638 Markdown sequences were run both ways); it differs only on HTML `md` never writes,
  # where the scrubber unwraps a tag around an `li` (`<ul><foo><li>b</li></foo></ul>`), because `md`
  # escapes raw HTML. The order is kept because it is the one that holds for every tree. Do not write
  # a rendering test for either: through `md`, none can fail.
  defp sanitise(""), do: ""

  defp sanitise(html) do
    html
    |> ForgeWeb.Markdown.Scrubber.before_scrub()
    |> HtmlSanitizeEx.Parser.parse()
    |> HtmlSanitizeEx.Traverser.traverse(ForgeWeb.Markdown.Scrubber)
    |> ForgeWeb.Markdown.Contain.contain()
    |> HtmlSanitizeEx.Parser.to_html()
  end

  # -- references --------------------------------------------------------------------------

  defp walk({:img, attrs, _children}, resolved, in_link?) do
    src = Map.get(attrs, :src)
    alt = Map.get(attrs, :title)
    [image(src, alt, Map.get(resolved, src), in_link?)]
  end

  defp walk({:a, %{href: href} = attrs, children}, resolved, _in_link?) when is_binary(href) do
    inner = Enum.flat_map(children, &walk(&1, resolved, true))

    case {href =~ @kept, Map.get(resolved, href)} do
      {true, _} ->
        [{:a, attrs, inner}]

      # A link to a file the archive took keeps its words, and says what became of it after them.
      {false, {:ok, %{archived: {state, _at}} = found}} when state in [:packed, :removed] ->
        inner ++ [{:span, %{class: "ref-note"}, [" (" <> archived_words(found) <> ")"]}]

      {false, {:ok, found}} ->
        [{:a, %{href: link(found)}, inner}]

      # A link that does not resolve keeps its words and loses its target.
      {false, _} ->
        inner
    end
  end

  # A fenced block's info string (`md` keeps it as the `code`'s class) becomes the language the
  # browser colours it in (`ForgeWeb.CodeLanguage.for_fence/1`, `docs/design/ui.md` § Colour in the
  # browser): the id of a grammar forge serves, or nothing. What the author typed is never a class.
  defp walk({:pre, attrs, [{:code, %{class: info} = code, children}]}, resolved, in_link?)
       when is_list(children) do
    code = Map.delete(code, :class)

    code =
      case ForgeWeb.CodeLanguage.for_fence(info) do
        nil -> code
        id -> Map.put(code, :"data-code-lang", id)
      end

    [{:pre, attrs, Enum.flat_map([{:code, code, children}], &walk(&1, resolved, in_link?))}]
  end

  defp walk({tag, attrs, children}, resolved, in_link?) when is_list(children),
    do: [{tag, attrs, Enum.flat_map(children, &walk(&1, resolved, in_link?))}]

  defp walk(other, _resolved, _in_link?), do: [other]

  # The only place an `img` is made: a raster blob that resolved. Its address is the numbered one
  # of the ticket or chat it is on, and a tap on it opens that version.
  # **A withdrawn file is a note before it is an image**: its bytes are gone, and the address
  # answers that it was withdrawn (`docs/design/attachments.md` § Withdrawing).
  defp image(src, alt, {:ok, %{withdrawn?: true}}, _in_link?), do: note(src, alt, "withdrawn")

  # **A file the archive took is a note too, in its words** (`docs/design/storage.md` § Retention and
  # archiving): a removed image says it was removed and when, a packed file that it is packed and
  # what to do. Never an `<img>`, since its bytes are not where the address would read them.
  defp image(src, alt, {:ok, %{archived: {state, _at}} = found}, _in_link?)
       when state in [:packed, :removed],
       do: note(src, alt, archived_words(found))

  defp image(_src, alt, {:ok, %{raster?: true} = found}, in_link?) do
    address = address(found)

    img =
      {:img, %{src: address, alt: alt || "", loading: "lazy", decoding: "async"}, []}

    if in_link?, do: img, else: {:a, %{href: address}, [img]}
  end

  defp image(src, alt, {:ok, _found}, _in_link?),
    do: note(src, alt, "is not drawn as an image")

  defp image(src, alt, {:error, reason}, _in_link?), do: note(src, alt, why(reason))
  defp image(src, alt, nil, _in_link?), do: note(src, alt, "is not shown")

  # The words a row says too (`ForgeWeb.ArchiveViews.row_words/1`); plain text here, as a document's
  # references are never links into the app's own screens.
  defp archived_words(%{archived: {:packed, _at}} = found),
    do: "packed · unpack the #{subject(found)} to read it"

  defp archived_words(%{archived: {:removed, at}} = found),
    do: "removed when the #{subject(found)} was archived on #{ForgeWeb.ArchiveViews.long(at)}"

  defp subject(%{where: {:chat, _id}}), do: "chat"
  defp subject(%{where: {:ticket, _project, _number}}), do: "ticket"

  defp why({:missing, :ticket}), do: "is not on this ticket"
  defp why({:missing, :chat}), do: "is not in this conversation"
  defp why({:missing, number}), do: "is not on ticket #{number}"
  defp why({:no_version, _n}), do: "has no such version"
  defp why({:no_ticket, number}), do: "— this project has no ticket #{number}"
  defp why(:outside), do: "— images from outside the project are not shown"

  # Everything here is escaped exactly once: the alt and the name are raw (the parser keeps
  # attribute values as typed), and the reason is ours. The result is a node of the AST, which
  # `Md.generate/2` writes as it is.
  defp note(src, alt, reason) do
    name = [{:code, nil, [escape_text(to_string(src))]}, " " <> reason]
    lead = if alt in [nil, ""], do: [], else: [escape_text(alt), " — "]
    {:span, %{class: "ref-note"}, lead ++ name}
  end

  # A link in prose opens the version read in the frame (`ForgeWeb.ArtifactLive`, `ui.md`
  # § Reading an artifact), where its bytes are one button further; a link to an image is the image.
  defp link(%{raster?: true} = found), do: address(found)
  defp link(found), do: address(found) <> "/read"

  defp address(%{where: {:ticket, project, number}, name: name, version: version}),
    do: ~p"/tickets/#{project}/#{number}/artifacts/#{name}/#{version}"

  defp address(%{where: {:chat, id}, name: name, version: version}),
    do: ~p"/chats/#{id}/artifacts/#{name}/#{version}"

  # Escaped, with paragraphs kept, and nothing else. Deliberately not a second parser.
  defp plain(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.map_join("<br>", &(&1 |> Plug.HTML.html_escape_to_iodata() |> IO.iodata_to_binary()))
    |> then(&Phoenix.HTML.raw("<p>" <> &1 <> "</p>"))
  end

  @doc "The Markdown without its leading YAML front matter, whether or not it parses."
  @spec strip_front_matter(String.t()) :: String.t()
  #
  # Asked of the first bytes before the expression: this runs on every paragraph of a presentation,
  # and a regular expression in a module attribute costs about four times a compiled one's match
  # on OTP 28 (31 µs against 7, measured on Elixir 1.18.6), where a binary match is under one.
  def strip_front_matter(markdown) do
    if String.starts_with?(markdown, ["---", "\uFEFF---"]),
      do: Regex.replace(@front_matter, markdown, "", global: false),
      else: markdown
  end

  # `md` escapes text nodes and fenced blocks but not inline code; do it here. Fenced code
  # arrives as {:pre, _, [{:code, _, [already_escaped]}]} and must not be escaped twice.
  defp escape_inline_code({:code, attrs, children}, parent) when parent != :pre do
    {:code, attrs, Enum.map(children, &escape_text/1)}
  end

  defp escape_inline_code({tag, attrs, children}, _parent) when is_list(children) do
    {tag, attrs, Enum.map(children, &escape_inline_code(&1, tag))}
  end

  # **Raw text is escaped wherever `md` leaves it raw**, not only in `code`: a double-backtick
  # span arrives as a `span`'s child and an unclosed `{{` as a paragraph's, both with their `<`
  # intact, and the sanitiser's `img src` and `a href` checks are lexical, so a raw
  # `<img src="/tickets/../oidc/x">` was an `<img>` the resolver never made. Text `md` escaped has
  # no `<` left, so this changes nothing for it.
  defp escape_inline_code(text, _parent) when is_binary(text),
    do: String.replace(text, "<", "&lt;")

  defp escape_inline_code(other, _parent), do: other

  defp escape_text(text) when is_binary(text),
    do: text |> Plug.HTML.html_escape_to_iodata() |> IO.iodata_to_binary()

  defp escape_text(other), do: escape_inline_code(other, :code)
end
