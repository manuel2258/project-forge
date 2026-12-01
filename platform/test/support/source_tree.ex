defmodule Forge.SourceTree do
  @moduledoc """
  Files of the checkout, read when the test that names them **compiles** and embedded in it, for a
  test that reads source (a scan of `lib/`, of the tests themselves, of `.forge/`).

  A unit or integration test may touch no file but its own directory (`ForgeTest.Guard`, `docs/design/testing.md`
  § The guard), and reading the checkout at run time is exactly that. Reading it while the module
  compiles is outside every test, and the file is as current as the compile: `mix test` compiles each
  test file it runs, so an edit to what is scanned is seen by the next run.

  Paths are relative to the project's directory (`platform/`), where Mix compiles from; the
  checkout's other projects are `../core/…`, `../.forge/…`.
  """

  @doc "`[{path, text}]` for every file the globs match, sorted by path."
  defmacro sources(globs) do
    {globs, _binding} = Code.eval_quoted(globs, [], __CALLER__)

    globs
    |> read_all()
    |> Macro.escape()
  end

  @doc "The text of one file."
  defmacro file(path) do
    {path, _binding} = Code.eval_quoted(path, [], __CALLER__)
    File.read!(path)
  end

  @doc "`%{path => text}` for every file the globs match."
  defmacro tree(globs) do
    {globs, _binding} = Code.eval_quoted(globs, [], __CALLER__)

    globs
    |> read_all()
    |> Map.new()
    |> Macro.escape()
  end

  # A glob that matches nothing is refused: a scan of no files finds no offence, so it would pass
  # for every rule, and a renamed directory would switch a guard off without a sound.
  defp read_all(globs) do
    globs
    |> Enum.flat_map(fn glob ->
      case Path.wildcard(glob, match_dot: true) do
        [] -> raise "Forge.SourceTree: #{glob} matches no file (read from #{File.cwd!()})"
        found -> found
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reject(&File.dir?/1)
    |> Enum.map(&{&1, File.read!(&1)})
  end
end
