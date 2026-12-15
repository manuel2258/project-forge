defmodule ForgeWeb.CodeLanguageTest do
  @moduledoc """
  Which language the browser colours a block in (`ForgeWeb.CodeLanguage`). The guard is that an id
  it answers is one the server has a grammar for — it is what the browser is told to fetch — and
  that nothing a person typed (a file name, a fence's info string) becomes one that is not.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.CodeLanguage

  describe "the tables" do
    test "name only grammars the server has" do
      assert CodeLanguage.mapped() != []
      assert Enum.reject(CodeLanguage.mapped(), &CodeLanguage.known?/1) == []
    end

    test "ids are the grammars forge serves, sorted" do
      ids = CodeLanguage.ids()
      assert ids == Enum.sort(ids)
      assert "csharp" in ids and "vb" in ids and "elixir" in ids
      assert Enum.all?(ids, &File.exists?(Path.join("priv/static/shiki/langs", &1 <> ".mjs")))
    end

    test "known?/1 is false for what is not an id" do
      refute CodeLanguage.known?("../../etc/passwd")
      refute CodeLanguage.known?(nil)
      refute CodeLanguage.known?("CSharp")
      refute CodeLanguage.known?("csharp.mjs")
    end
  end

  describe "for_path/2" do
    test "C# and Visual Basic, which a reviewer of a .NET project reads" do
      assert CodeLanguage.for_path("src/Program.cs") == "csharp"
      assert CodeLanguage.for_path("src/Form1.vb") == "vb"
      assert CodeLanguage.for_path("Module1.BAS") == "vb"
      assert CodeLanguage.for_path("a/Thing.CS") == "csharp"
    end

    test "Elixir, templates and a name with no extension" do
      assert CodeLanguage.for_path("lib/a.ex") == "elixir"
      assert CodeLanguage.for_path("test/a_test.exs") == "elixir"
      assert CodeLanguage.for_path("lib/a.html.heex") == "html"
      assert CodeLanguage.for_path("Dockerfile") == "docker"
      assert CodeLanguage.for_path("mix.lock") == "elixir"
    end

    test "a name that says nothing is decided by its shebang" do
      assert CodeLanguage.for_path("bin/check", "#!/usr/bin/env bash\necho hi\n") == "shellscript"
      assert CodeLanguage.for_path("bin/tool", "#!/bin/sh -e\nx\n") == "shellscript"
      assert CodeLanguage.for_path("bin/tool", "#!/usr/bin/env -S python3 -u\n") == "python"
      assert CodeLanguage.for_path("bin/tool", "no shebang\n") == nil
      assert CodeLanguage.for_path("bin/tool", nil) == nil
    end

    test "an unknown extension, and a path that is not UTF-8, are nil rather than a raise" do
      assert CodeLanguage.for_path("notes.unknown-extension") == nil
      assert CodeLanguage.for_path("caf" <> <<0xE9>> <> ".cs") == nil
      assert CodeLanguage.for_path("caf" <> <<0xE9>> <> ".sh", "#!/bin/bash\n") == "shellscript"
      assert CodeLanguage.for_path(nil, "#!/bin/bash\n") == "shellscript"
    end
  end

  describe "for_fence/1" do
    test "an id, an alias and a stub alias all come back as the grammar's id" do
      assert CodeLanguage.for_fence("elixir") == "elixir"
      assert CodeLanguage.for_fence("cs") == "csharp"
      assert CodeLanguage.for_fence("C#") == "csharp"
      assert CodeLanguage.for_fence("vb") == "vb"
      assert CodeLanguage.for_fence("sh") == "shellscript"
      assert CodeLanguage.for_fence("yml") == "yaml"
    end

    test "only the first word is read" do
      assert CodeLanguage.for_fence("elixir title=\"x\"") == "elixir"
      assert CodeLanguage.for_fence("js {1,3}") == "javascript"
    end

    test "what names no grammar is nil, and so is what is not text" do
      assert CodeLanguage.for_fence("") == nil
      assert CodeLanguage.for_fence("no-such-language") == nil
      assert CodeLanguage.for_fence("\" onload=\"x") == nil
      assert CodeLanguage.for_fence("../../x") == nil
      assert CodeLanguage.for_fence(<<0xFF, 0xFE>>) == nil
      assert CodeLanguage.for_fence(nil) == nil
    end
  end
end
