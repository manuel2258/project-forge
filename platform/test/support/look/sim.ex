defmodule Forge.Look.Sim do
  @moduledoc """
  A page that simulates a change to what a person sees, before it is built
  (`docs/design/look.md` § Simulating a change): each option a screen's real markup on the
  platform's real stylesheet, drawn in frames of a phone's, a short phone's, a keyboard's, a
  portrait's and a wide screen's size, each with *Choose this* and a comment kept in the page's store.

  `write!/2` puts the page's files in a directory a job publishes as a page (`out/<name>/`):

  - `forge.css` — the built stylesheet, with its two fonts **inlined as `data:` URIs**. A page is
    sandboxed with an opaque origin and loads only its own files (`docs/design/pages.md`): the
    stylesheet's `/fonts/…` would be another address, and a font is fetched in CORS mode, which a
    page file's response does not answer; the page's CSP allows `data:` fonts.
  - `sim.js` and `sim.css` — what draws the frames and keeps the choice; always rewritten.
  - `index.html` — the skeleton to fill in; **never overwritten**, since it holds the options.

  Test support, compiled with the look and run by `bin/look-sim`.
  """

  # The template's files, read when this module compiles: a page is written from them, never from
  # the source tree at run time.
  @template Path.expand("sim", __DIR__)
  @files Map.new(~w(index.html sim.js sim.css), fn name ->
           path = Path.join(@template, name)
           @external_resource path
           {name, File.read!(path)}
         end)
  @fonts ~w(instrument-sans-var.woff2 jetbrains-mono-var.woff2)

  @doc """
  Writes the page's files into `dir`, reading the built stylesheet and fonts from `static` (the
  app's `priv/static`). Returns the files written. Raises when the stylesheet has not been built.
  """
  @spec write!(Path.t(), Path.t()) :: [String.t()]
  def write!(dir, static \\ Application.app_dir(:forge, "priv/static")) do
    File.mkdir_p!(dir)
    css = File.read!(Path.join(static, "assets/css/app.css"))
    File.write!(Path.join(dir, "forge.css"), inline_fonts(css, Path.join(static, "fonts")))

    for file <- ~w(sim.js sim.css), do: File.write!(Path.join(dir, file), @files[file])

    index = Path.join(dir, "index.html")
    fresh? = not File.exists?(index)
    if fresh?, do: File.write!(index, @files["index.html"])

    ~w(forge.css sim.js sim.css) ++ if(fresh?, do: ["index.html"], else: [])
  end

  @doc """
  The stylesheet with every `url("/fonts/<name>")` of the two fonts replaced by the font as a
  `data:` URI. A font the stylesheet names that is not one of them is left as it is, and so is
  not loaded in a page.
  """
  @spec inline_fonts(String.t(), Path.t()) :: String.t()
  def inline_fonts(css, fonts) do
    Enum.reduce(@fonts, css, fn name, css ->
      data = "data:font/woff2;base64," <> Base.encode64(File.read!(Path.join(fonts, name)))

      String.replace(
        css,
        ~r{url\(\s*["']?/fonts/#{Regex.escape(name)}["']?\s*\)},
        ~s|url("#{data}")|
      )
    end)
  end
end
