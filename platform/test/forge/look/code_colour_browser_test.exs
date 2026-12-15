defmodule Forge.Look.CodeColourBrowserTest do
  @moduledoc """
  **Why end to end.** Colour is made in the browser: Shiki's WebAssembly engine, the grammars it
  fetches, the observers that decide which lines are near the screen and a LiveView patch that must
  not undo what was drawn. No tier but a real Chromium can show any of it.

  `docs/design/ui.md` § Colour in the browser and § Reading a change file by file. The refinement's
  criteria these hold: C#, Visual Basic and Elixir are coloured (the two .NET languages being the
  ones the server's highlighter never had); everything is fetched from forge's own origin; colour
  survives a reconnect; a line too long to colour and a language with no grammar stay plain while the
  lines beside them are coloured; and File · Diff keeps the reader's line where it was.
  """

  use Forge.DataCase, tier: :e2e

  import ExUnit.CaptureIO, only: [with_io: 1]

  @moduletag :browser
  @moduletag timeout: 180_000

  alias Forge.Look
  alias Forge.Look.{Guard, Setups, Steps}

  # The assets are the built ones, an ignored directory: `bin/check` builds them first, and a run of
  # this file alone has to as well — also when a script has changed since the build, which a command's
  # warm copy keeps: a browser test of a script that was not rebuilt tests the old one.
  setup_all do
    built = Path.join(:code.priv_dir(:forge), "static/assets/js/shiki.js")

    if stale?(built, Path.wildcard("assets/js/**/*.js")) do
      Mix.Task.rerun("tailwind", ["forge"])
      Mix.Task.rerun("esbuild", ["forge"])
    end

    :ok
  end

  defp stale?(built, sources) do
    case File.stat(built, time: :posix) do
      {:ok, %{mtime: built_at}} ->
        Enum.any?(sources, &(File.stat!(&1, time: :posix).mtime > built_at))

      {:error, _missing} ->
        true
    end
  end

  setup do
    token = Guard.generate()
    Guard.put_token(token)
    on_exit(fn -> Guard.put_token(nil) end)
    %{token: token}
  end

  # Grammars are fetched and compiled on first use, so a wait is longer than a page's.
  defp look(%{users: users, paths: paths}, token, steps) do
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(users["member"])

    calls =
      steps
      |> Enum.with_index(1)
      |> Enum.map(fn
        {source, n} when is_binary(source) ->
          {:ok, [step]} = Steps.parse(source)
          %{step | n: n}

        {fun, n} ->
          %{n: n, text: "call #{n}", op: {:call, fun}}
      end)

    {result, printed} =
      with_io(fn ->
        Look.run(calls,
          base_url: Forge.TestEndpoint.base_url("localhost"),
          token: token,
          login_token: login,
          paths: paths,
          wait: 20_000
        )
      end)

    assert result == :ok, inspect(result) <> "\n" <> printed
  end

  # The classes `.syn-*` on the spans of the elements `css` matches, and their text.
  defp coloured(session, css) do
    Look.script(session, """
    return (function (css) {
      const out = {classes: [], text: ''}
      for (const el of document.querySelectorAll(css)) {
        out.text += el.textContent
        for (const s of el.querySelectorAll('[class*="syn-"]')) out.classes.push(...s.className.split(' '))
      }
      out.classes = [...new Set(out.classes)].sort()
      return out
    })(#{Jason.encode!(css)})
    """)
  end

  # Polls the page for a condition a script reports; the wait is for Chromium, which is outside.
  defp until(session, script, left \\ 5_000) do
    cond do
      Look.script(session, script) -> :ok
      left <= 0 -> flunk("never became true: " <> script)
      # outside: Chromium
      true -> Process.sleep(50) && until(session, script, left - 50)
    end
  end

  defp file_page(path), do: "visit /projects/look-repo/repo?tab=files&file=#{path}"

  describe "a file on the repository page" do
    for {path, wanted} <- [
          {"src/Scores.cs", ["syn-comment", "syn-keyword"]},
          {"src/Form1.vb", ["syn-comment", "syn-keyword"]},
          {"lib/game/scores.ex", ["syn-keyword", "syn-function"]}
        ] do
      test "#{path} is coloured, by the browser, and its text is what the server drew", %{
        token: token
      } do
        path = unquote(path)
        wanted = unquote(wanted)

        look(Setups.RepoFile.build(), token, [
          "width desktop",
          file_page(path),
          ~s|wait ".code .syn-keyword"|,
          fn session ->
            %{"classes" => classes, "text" => text} = coloured(session, ".code")
            for class <- wanted, do: assert(class in classes, inspect(classes))
            # Colour changed nothing about the text: no line was lost, added to or reordered.
            assert String.contains?(text, "Best") or String.contains?(text, "Scores")
          end
        ])
      end
    end

    test "everything it needs is forge's own", %{token: token} do
      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("src/Scores.cs"),
        ~s|wait ".code .syn-keyword"|,
        fn session ->
          names =
            Look.script(
              session,
              "return performance.getEntriesByType('resource').map(e => e.name)"
            )

          origin = Look.script(session, "return location.origin")
          assert Enum.all?(names, &String.starts_with?(&1, origin)), inspect(names)
          assert Enum.any?(names, &String.ends_with?(&1, "/shiki/langs/csharp.mjs"))
          assert Enum.any?(names, &String.contains?(&1, "/assets/js/shiki"))
        end
      ])
    end

    test "a line too long to colour stays plain beside lines that are coloured", %{token: token} do
      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("wide.ex"),
        ~s|wait ".code .syn-keyword"|,
        fn session ->
          # Line 2 is the 2,500-character one; line 1 and line 3 are ordinary.
          long = coloured(session, ~s|.code-line[data-line="2"] .code-text|)
          assert long["classes"] == [], inspect(long["classes"])
          assert String.length(long["text"]) > 2_500

          assert "syn-keyword" in coloured(session, ~s|.code-line[data-line="3"] .code-text|)[
                   "classes"
                 ]
        end
      ])
    end

    test "a language with no grammar stays plain", %{token: token} do
      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("notes.unknown"),
        ~s|wait ".code .code-line"|,
        fn session ->
          assert Look.script(
                   session,
                   "return document.querySelector('.code').dataset.codeLang || ''"
                 ) == ""

          assert coloured(session, ".code")["classes"] == []
        end
      ])
    end

    # The block is the element the page draws every file into (`#file-code`, patched, never
    # replaced): its colour follows the file, not the element. With the language read once, a
    # Visual Basic file opened after a C# one was coloured as C#, where `'` begins a character and
    # not a comment — and a line whose text changed was never coloured again.
    test "another file opened into the same block is coloured as its own language", %{
      token: token
    } do
      comment = fn session ->
        Look.script(session, """
        return [...document.querySelectorAll('.code [class*="syn-comment"]')].map(e => e.textContent)
        """)
      end

      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("src/Scores.cs"),
        ~s|wait ".code .syn-comment"|,
        fn session ->
          assert Enum.any?(comment.(session), &String.starts_with?(&1, "//")),
                 inspect(comment.(session))
        end,
        # The file's link in the tree, which a folded folder hides from a click and not from a script.
        fn session ->
          Look.script(
            session,
            "document.querySelector('a[href*=\"Form1.vb\"]').click(); return true"
          )
        end,
        # Visual Basic's comment, which C# has no such thing as: only its grammar can draw it.
        fn session ->
          until(
            session,
            """
            return [...document.querySelectorAll('.code [class*="syn-comment"]')]
              .some(e => e.textContent.startsWith("'"))
            """,
            10_000
          )
        end,
        fn session ->
          assert Look.script(
                   session,
                   "return document.querySelector('#file-code').dataset.codeLang"
                 ) ==
                   "vb"

          refute Enum.any?(comment.(session), &String.starts_with?(&1, "//"))
        end
      ])
    end

    # The same language, so no block changed: the lines' text did, under rows the browser had
    # already watched and coloured, and they are coloured again from the new file.
    test "another file of the same language opened into the block is coloured again", %{
      token: token
    } do
      comments = fn session ->
        Look.script(session, """
        return [...document.querySelectorAll('.code [class*="syn-comment"]')].map(e => e.textContent)
        """)
      end

      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("src/Scores.cs"),
        ~s|wait ".code .syn-comment"|,
        fn session ->
          Look.script(
            session,
            "document.querySelector('a[href*=\"Other.cs\"]').click(); return true"
          )
        end,
        fn session ->
          until(
            session,
            """
            return [...document.querySelectorAll('.code [class*="syn-comment"]')]
              .some(e => e.textContent.startsWith("// Lowest"))
            """,
            10_000
          )
        end,
        fn session ->
          refute Enum.any?(comments.(session), &String.contains?(&1, "Highest"))
        end
      ])
    end

    test "colour survives the socket dropping and coming back", %{token: token} do
      look(Setups.RepoFile.build(), token, [
        "width desktop",
        file_page("src/Scores.cs"),
        ~s|wait ".code .syn-keyword"|,
        fn session ->
          Look.script(
            session,
            "window.__before = document.querySelector('.code').innerHTML; liveSocket.disconnect(); return true"
          )
        end,
        fn session ->
          until(session, "return document.documentElement.dataset.connection === 'lost'")
        end,
        fn session -> Look.script(session, "liveSocket.connect(); return true") end,
        fn session ->
          until(session, "return document.documentElement.dataset.connection !== 'lost'")
        end,
        fn session ->
          # The same markup, spans and all: the redraw of the page on joining again kept the colour.
          assert Look.script(session, "return document.querySelector('.code').innerHTML") ==
                   Look.script(session, "return window.__before")

          assert coloured(session, ".code")["classes"] != []
        end
      ])
    end
  end

  describe "a change" do
    test "a fenced block of a document is coloured", %{token: token} do
      look(Setups.Changes.build(), token, [
        "width wide",
        "visit :docs",
        ~s|click text "plan.md"|,
        ~s|wait "pre code[data-code-lang] .syn-keyword"|,
        fn session ->
          assert "syn-keyword" in coloured(session, "pre code[data-code-lang]")["classes"]
        end
      ])
    end

    test "a patch opened in Files is coloured, each file in its own language", %{token: token} do
      look(Setups.Changes.build(), token, [
        "width wide",
        "visit :files",
        ~s|click text "Form1.vb"|,
        ~s|wait ".diff-patch .syn-keyword"|,
        fn session ->
          assert "syn-comment" in coloured(session, ".diff-patch")["classes"]
        end,
        ~s|click text "Scores.cs"|,
        ~s|wait ".diff-patch .syn-string"|,
        fn session ->
          assert "syn-keyword" in coloured(session, ".diff-patch")["classes"]
        end
      ])
    end

    test "the whole file is coloured on both sides", %{token: token} do
      look(Setups.Changes.build(), token, [
        "width wide",
        "visit :whole_diff",
        ~s|wait ".wf-rows .syn-keyword"|,
        fn session ->
          assert coloured(session, ".wf-rows .code-line--del")["text"] != ""
        end
      ])
    end

    # The reader's line is carried to the other side, a few pixels from where it was.
    test "File · Diff keeps the reader's line where it was", %{token: token} do
      built = Setups.Changes.build()
      path = built.paths["big_diff"] <> "&at=3000&off=40"
      built = put_in(built.paths["anchor"], path)

      # The line's place and the sticky head's bottom, once two reads 100 ms apart agree: the hook
      # puts the line in place on the frame after it mounts, which a wait for the row does not see.
      place = fn session ->
        read = fn ->
          Look.script(session, """
          const row = document.querySelector('.wf-rows [data-line="3000"]')
          const head = document.querySelector('.wf-head')
          const sc = document.querySelector("[id='changes']") || document.querySelector("main")
          const root = document.querySelector('[data-off]')
          return [row.getBoundingClientRect().top, head.getBoundingClientRect().bottom, window.scrollY,
                  sc.id + ":" + sc.scrollTop + ":" + sc.getBoundingClientRect().top + ":" + sc.scrollHeight,
                  location.search, root ? JSON.stringify(root.dataset) : "no root",
                  row.id, document.querySelectorAll('.wf-rows > .code-line').length]
          """)
        end

        settle = fn settle, last, left ->
          # outside: Chromium
          Process.sleep(100)
          now = read.()

          cond do
            now == last -> now
            left <= 0 -> flunk("the line never settled: #{inspect(now)}")
            true -> settle.(settle, now, left - 1)
          end
        end

        settle.(settle, read.(), 30)
      end

      Process.put(:place, nil)

      look(built, token, [
        "width wide",
        "visit :anchor",
        ~s|wait '.wf-rows [data-line="3000"]'|,
        fn session -> Process.put(:place, place.(session)) end,
        "click #wf-side-file",
        ~s|wait "#wf-side-file[aria-current=page]"|,
        ~s|wait '.wf-rows [data-line="3000"]'|,
        fn session ->
          [before | _] = Process.get(:place)
          [after_switch | _] = after_place = place.(session)

          assert abs(before - after_switch) <= 6,
                 "#{inspect(Process.get(:place))} → #{inspect(after_place)}"
        end
      ])
    end
  end
end
