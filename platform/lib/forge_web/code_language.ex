defmodule ForgeWeb.CodeLanguage do
  @moduledoc """
  Which language a piece of code is in, decided on the server and written on the block as
  `data-code-lang` for the browser to colour it with (`ForgeWeb.Code`, `assets/js/code_colour.js`;
  `docs/design/ui.md` § Colour in the browser).

  **The answer is the id of a grammar forge serves**: one of the files in `priv/static/shiki/langs/`
  that `bin/vendor-shiki` vendored, which the browser imports from `/shiki/langs/<id>.mjs` and from
  nowhere else. This module reads that directory when it is compiled, so an id it hands out is an id
  the server has, and `known?/1` is how anything else (a fenced block's info string, a document's
  markup) is checked against the same list.

  - **`for_path/2`** reads a file's name — a whole name first (`Dockerfile`, `Gemfile`), then its
    extension — and, when the name says nothing, the shebang of its first line, as for `bin/check`.
    `.vb`, `.bas`, `.cls`, `.frm` and `.vbs` are Visual Basic, `.cs` is C#, `.heex` and `.eex` are
    HTML, and `.ex` and `.exs` are Elixir.
  - **`for_fence/1`** reads a fenced block's info string: its first word, matched case-blind against
    the grammars' ids and the aliases they declare (`c#`, `sh`, `yml`).

  Neither raises, and neither guesses: a name it does not know, or one that is not UTF-8, is `nil`
  and the code is drawn plain.
  """

  @langs Path.expand("../../priv/static/shiki/langs", __DIR__)
  @files Path.wildcard(Path.join(@langs, "*.mjs"))
  for file <- @files, do: @external_resource(file)

  # `/* Alias cs for csharp */` — a stub that re-exports another grammar, which is the canonical id.
  @stubs for file <- @files,
             {:ok, device} = File.open(file, [:read, :binary]),
             head = IO.binread(device, 120),
             File.close(device),
             [_all, target] <- [Regex.run(~r{\A/\* Alias \S+ for (\S+) \*/}, head)],
             into: %{},
             do: {Path.basename(file, ".mjs"), target}

  @ids for file <- @files, into: MapSet.new(), do: Path.basename(file, ".mjs")

  # The aliases a grammar declares, at the end of its file: `,"aliases":["c#","cs"]}`.
  @aliases Enum.reduce(@files, %{}, fn file, found ->
             id = Path.basename(file, ".mjs")
             text = File.read!(file)
             tail = binary_part(text, max(byte_size(text) - 400, 0), min(byte_size(text), 400))

             with false <- Map.has_key?(@stubs, id),
                  [_all, list] <- Regex.run(~r/\\"aliases\\":\[(.*?)\]/, tail) do
               for [_all, alias_name] <- Regex.scan(~r/\\"([^"\\]+)\\"/, list), into: found do
                 {String.downcase(alias_name), id}
               end
             else
               _none -> found
             end
           end)

  @by_name %{
    "dockerfile" => "docker",
    "containerfile" => "docker",
    "makefile" => "makefile",
    "gnumakefile" => "makefile",
    "cmakelists.txt" => "cmake",
    "gemfile" => "ruby",
    "rakefile" => "ruby",
    "guardfile" => "ruby",
    "podfile" => "ruby",
    "vagrantfile" => "ruby",
    "brewfile" => "ruby",
    "mix.lock" => "elixir",
    "flake.lock" => "json",
    ".bashrc" => "shellscript",
    ".bash_profile" => "shellscript",
    ".zshrc" => "shellscript",
    ".profile" => "shellscript",
    ".envrc" => "shellscript",
    ".gitattributes" => "properties",
    ".editorconfig" => "ini",
    ".babelrc" => "json",
    ".eslintrc" => "json"
  }

  @by_extension %{
    # C family and the .NET languages
    "c" => "c",
    "h" => "c",
    "cc" => "cpp",
    "cpp" => "cpp",
    "cxx" => "cpp",
    "hh" => "cpp",
    "hpp" => "cpp",
    "hxx" => "cpp",
    "ino" => "cpp",
    "m" => "objective-c",
    "mm" => "objective-cpp",
    "cs" => "csharp",
    "csx" => "csharp",
    "vb" => "vb",
    "bas" => "vb",
    "cls" => "vb",
    "frm" => "vb",
    "vbs" => "vb",
    "fs" => "fsharp",
    "fsx" => "fsharp",
    "fsi" => "fsharp",
    "razor" => "razor",
    "cshtml" => "razor",
    # JVM and other compiled languages
    "java" => "java",
    "kt" => "kotlin",
    "kts" => "kotlin",
    "scala" => "scala",
    "groovy" => "groovy",
    "gradle" => "groovy",
    "swift" => "swift",
    "go" => "go",
    "rs" => "rust",
    "zig" => "zig",
    "dart" => "dart",
    "nim" => "nim",
    "d" => "d",
    "v" => "v",
    "gleam" => "gleam",
    "odin" => "odin",
    "sol" => "solidity",
    # Scripting languages
    "py" => "python",
    "pyi" => "python",
    "pyw" => "python",
    "rb" => "ruby",
    "rake" => "ruby",
    "gemspec" => "ruby",
    "php" => "php",
    "pl" => "perl",
    "pm" => "perl",
    "lua" => "lua",
    "r" => "r",
    "jl" => "julia",
    "tcl" => "tcl",
    "awk" => "awk",
    # BEAM, functional
    "ex" => "elixir",
    "exs" => "elixir",
    "heex" => "html",
    "eex" => "html",
    "leex" => "html",
    "erl" => "erlang",
    "hrl" => "erlang",
    "hs" => "haskell",
    "ml" => "ocaml",
    "mli" => "ocaml",
    "clj" => "clojure",
    "cljs" => "clojure",
    "cljc" => "clojure",
    "lisp" => "lisp",
    "el" => "emacs-lisp",
    "rkt" => "racket",
    "scm" => "scheme",
    "elm" => "elm",
    "purs" => "purescript",
    "cr" => "crystal",
    "lean" => "lean",
    # The web
    "js" => "javascript",
    "mjs" => "javascript",
    "cjs" => "javascript",
    "jsx" => "jsx",
    "ts" => "typescript",
    "mts" => "typescript",
    "cts" => "typescript",
    "tsx" => "tsx",
    "vue" => "vue",
    "svelte" => "svelte",
    "astro" => "astro",
    "html" => "html",
    "htm" => "html",
    "css" => "css",
    "scss" => "scss",
    "sass" => "sass",
    "less" => "less",
    "styl" => "stylus",
    "coffee" => "coffee",
    "pug" => "pug",
    "haml" => "haml",
    "erb" => "erb",
    "hbs" => "handlebars",
    "twig" => "twig",
    "liquid" => "liquid",
    "j2" => "jinja",
    "jinja" => "jinja",
    # Data and configuration
    "json" => "json",
    "jsonc" => "jsonc",
    "json5" => "json5",
    "yaml" => "yaml",
    "yml" => "yaml",
    "toml" => "toml",
    "xml" => "xml",
    "xsd" => "xml",
    "xsl" => "xml",
    "xslt" => "xml",
    "svg" => "xml",
    "csproj" => "xml",
    "vbproj" => "xml",
    "fsproj" => "xml",
    "props" => "xml",
    "targets" => "xml",
    "resx" => "xml",
    "plist" => "xml",
    "ini" => "ini",
    "cfg" => "ini",
    "properties" => "properties",
    "csv" => "csv",
    "tf" => "terraform",
    "tfvars" => "terraform",
    "hcl" => "hcl",
    "proto" => "protobuf",
    "graphql" => "graphql",
    "gql" => "graphql",
    "prisma" => "prisma",
    "sql" => "sql",
    "bicep" => "bicep",
    "nix" => "nix",
    "cmake" => "cmake",
    "mk" => "makefile",
    "reg" => "reg",
    # Shells, text
    "sh" => "shellscript",
    "bash" => "shellscript",
    "zsh" => "shellscript",
    "fish" => "fish",
    "ps1" => "powershell",
    "psm1" => "powershell",
    "psd1" => "powershell",
    "bat" => "bat",
    "cmd" => "bat",
    "md" => "markdown",
    "markdown" => "markdown",
    "mdx" => "mdx",
    "tex" => "latex",
    "diff" => "diff",
    "patch" => "diff",
    "vim" => "viml",
    "log" => "log",
    "glsl" => "glsl",
    "hlsl" => "hlsl",
    "wgsl" => "wgsl",
    "gd" => "gdscript"
  }

  @by_interpreter %{
    "bash" => "shellscript",
    "sh" => "shellscript",
    "zsh" => "shellscript",
    "dash" => "shellscript",
    "ksh" => "shellscript",
    "python" => "python",
    "python2" => "python",
    "python3" => "python",
    "node" => "javascript",
    "nodejs" => "javascript",
    "deno" => "typescript",
    "elixir" => "elixir",
    "mix" => "elixir",
    "escript" => "erlang",
    "ruby" => "ruby",
    "perl" => "perl",
    "php" => "php",
    "lua" => "lua",
    "pwsh" => "powershell"
  }

  @doc "Every id the server has a grammar for."
  @spec ids() :: [String.t()]
  def ids, do: @ids |> MapSet.to_list() |> Enum.sort()

  @doc false
  # Every language the tables name, so that a test can hold each to a grammar the server has: a
  # name in a table that no grammar answers to would draw plain for ever, and say nothing.
  @spec mapped() :: [String.t()]
  def mapped do
    Enum.uniq(Map.values(@by_name) ++ Map.values(@by_extension) ++ Map.values(@by_interpreter))
  end

  @doc "Whether `id` is a grammar the server has, which is the only thing the browser is told to load."
  @spec known?(term()) :: boolean()
  def known?(id) when is_binary(id), do: MapSet.member?(@ids, id)
  def known?(_other), do: false

  @doc """
  The language the file at `path` is in, or nil. `content` — the file's first line or the whole
  text, only the first line of which is read — settles a name that says nothing by its shebang.
  """
  @spec for_path(String.t() | nil, String.t() | nil) :: String.t() | nil
  def for_path(path, content \\ nil)

  def for_path(path, content) when is_binary(path) do
    # A path git holds need not be UTF-8: it is decided from the content alone, as a name that says
    # nothing is.
    name = if String.valid?(path), do: path |> Path.basename() |> String.downcase()

    (name && (by_name(name) || by_extension(name))) || shebang(content)
  end

  def for_path(_path, content), do: shebang(content)

  defp by_name(name), do: resolve(Map.get(@by_name, name))

  defp by_extension(name) do
    case Path.extname(name) do
      "." <> extension -> resolve(Map.get(@by_extension, extension))
      "" -> nil
    end
  end

  # `#!/usr/bin/env bash`, `#!/bin/sh -e`, `#!/usr/bin/env -S python3 -u`: the interpreter is the
  # first word that is not `env` or a flag.
  defp shebang("#!" <> rest) do
    line = rest |> String.split("\n", parts: 2) |> hd()

    with true <- String.valid?(line),
         [interpreter | _] <-
           line
           |> String.split(~r/\s+/, trim: true)
           |> Enum.map(&Path.basename/1)
           |> Enum.reject(&(&1 == "env" or String.starts_with?(&1, "-"))) do
      resolve(Map.get(@by_interpreter, interpreter))
    else
      _none -> nil
    end
  end

  defp shebang(_content), do: nil

  @doc """
  The language a fenced block's info string names, or nil: its first word, matched without regard
  to case against the grammars' ids and the aliases they declare. Whatever else the info string
  holds (`elixir title="x"`) is not read.
  """
  @spec for_fence(String.t() | nil) :: String.t() | nil
  def for_fence(info) when is_binary(info) do
    with true <- String.valid?(info),
         [word | _] <- String.split(info, ~r/[\s{]/, trim: true) do
      word = String.downcase(word)
      resolve(Map.get(@aliases, word) || if(known?(word), do: word))
    else
      _none -> nil
    end
  end

  def for_fence(_info), do: nil

  # A stub's canonical id, and nothing that is not a grammar the server has.
  defp resolve(nil), do: nil

  defp resolve(id) do
    id = Map.get(@stubs, id, id)
    if known?(id), do: id
  end
end
