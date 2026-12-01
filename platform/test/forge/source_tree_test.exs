defmodule Forge.SourceTreeTest do
  @moduledoc """
  `Forge.SourceTree`: the checkout's files read when a test module compiles, and a glob that
  matches nothing refused rather than read as an empty scan.

  **Why end to end.** The macros read the real checkout while a module compiles, and the test
  compiles modules.
  """

  use ForgeTest.Case, tier: :e2e

  require Forge.SourceTree

  @here Forge.SourceTree.file("test/support/source_tree.ex")
  @sources Forge.SourceTree.sources(["test/support/source_tree.ex", "test/support/source_t*.ex"])
  @tree Forge.SourceTree.tree(["test/support/source_tree.ex"])

  test "file/1 is the text of the file" do
    assert @here =~ "defmodule Forge.SourceTree do"
  end

  test "sources/1 is the files the globs match, once each, by path" do
    assert [{"test/support/source_tree.ex", text}] = @sources
    assert text == @here
  end

  test "tree/1 is a map from path to text" do
    assert @tree == %{"test/support/source_tree.ex" => @here}
  end

  test "a glob that matches no file is refused when the module compiles" do
    error =
      catch_error(
        Code.compile_string("""
        defmodule Forge.SourceTreeTest.Nothing do
          require Forge.SourceTree
          def all, do: Forge.SourceTree.sources(["test/support/no_such_file_anywhere_*.zzz"])
        end
        """)
      )

    assert Exception.message(error) =~ "matches no file"
  end
end
