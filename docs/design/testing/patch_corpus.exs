# Compares Forge.Git.Memory.Patch with real git on 14 changes (ticket 86). Run from the repository root:
#   elixir docs/design/testing/patch_corpus.exs      (needs git; prints ok or FAIL with both texts)
# Not part of the gate: the contract suite holds some of these, this is the record of the rest.
defmodule Forge.Git.Memory.Unsupported do
  defexception [:message]
end
Code.require_file("platform/test/support/git/patch.ex")
alias Forge.Git.Memory.Patch

git = fn args, dir -> {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true); out end
corpus = [
  {"modify one line", %{"a.txt" => "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"}, %{"a.txt" => "one\ntwo\nthree\nfour\nFIVE\nsix\nseven\neight\nnine\nten\n"}},
  {"append", %{"a.txt" => "one\n"}, %{"a.txt" => "one\ntwo\nthree\n"}},
  {"new file and delete", %{"a.txt" => "one\n", "d/b.txt" => "x\ny\n"}, %{"a.txt" => "one\n", "new.txt" => "n1\nn2\n"}},
  {"delete only", %{"a.txt" => "one\n", "d/b.txt" => "x\ny\n"}, %{"a.txt" => "one\n"}},
  {"two hunks far apart", %{"a.txt" => Enum.map_join(1..30, "", &"l#{&1}\n")}, %{"a.txt" => Enum.map_join(1..30, "", &(if &1 in [3, 25], do: "X#{&1}\n", else: "l#{&1}\n"))}},
  {"two hunks merged", %{"a.txt" => Enum.map_join(1..30, "", &"l#{&1}\n")}, %{"a.txt" => Enum.map_join(1..30, "", &(if &1 in [10, 15], do: "X#{&1}\n", else: "l#{&1}\n"))}},
  {"no newline at end", %{"a.txt" => "one\ntwo\n"}, %{"a.txt" => "one\ntwo"}},
  {"binary", %{"a.txt" => "one\n"}, %{"a.txt" => "one\n", "bin.dat" => <<0, 1, 2, 3>>}},
  {"binary modify", %{"bin.dat" => <<0, 1, 2>>}, %{"bin.dat" => <<0, 1, 2, 3>>}},
  {"empty new file", %{"a.txt" => "one\n"}, %{"a.txt" => "one\n", "empty.txt" => ""}},
  {"function context", %{"a.rb" => "def foo\n  a\n  b\n  c\n  d\n  e\n  f\n  g\n  h\nend\n"}, %{"a.rb" => "def foo\n  a\n  b\n  c\n  d\n  e\n  f\n  g\n  H\nend\n"}},
  {"replace first and last", %{"a.txt" => "a\nb\nc\n"}, %{"a.txt" => "A\nb\nC\n"}},
  {"into empty", %{"a.txt" => "a\nb\n"}, %{"a.txt" => ""}},
  {"unicode path", %{"résumé.md" => "r\n"}, %{"résumé.md" => "s\n"}},
]
for {name, a, b} <- corpus do
  dir = Path.join(System.tmp_dir!(), "patchcmp-#{System.unique_integer([:positive])}")
  File.mkdir_p!(dir)
  git.(["init", "-q", "-b", "main"], dir)
  git.(["config", "user.email", "a@b"], dir); git.(["config", "user.name", "n"], dir)
  write = fn files -> 
    for f <- Path.wildcard(Path.join(dir, "**/*"), match_dot: false), File.regular?(f), do: File.rm!(f)
    for {p, c} <- files, do: (File.mkdir_p!(Path.dirname(Path.join(dir, p))); File.write!(Path.join(dir, p), c))
    git.(["add", "-A"], dir); git.(["commit", "-q", "--allow-empty", "-m", "c"], dir)
  end
  write.(a); base = String.trim(git.(["rev-parse", "HEAD"], dir))
  write.(b); head = String.trim(git.(["rev-parse", "HEAD"], dir))
  expected = git.(["-c", "core.quotePath=false", "diff", "#{base}..#{head}"], dir)
  side = fn files, p -> case files[p] do nil -> nil; c -> {"100644", :crypto.hash(:sha, "blob #{byte_size(c)}\0" <> c) |> Base.encode16(case: :lower), c} end end
  changes = (Map.keys(a) ++ Map.keys(b)) |> Enum.uniq() |> Enum.sort() |> Enum.map(&%{path: &1, old: side.(a, &1), new: side.(b, &1)}) |> Enum.reject(&(&1.old == &1.new))
  got = try do Patch.render(changes) rescue e -> "RAISED: " <> Exception.message(e) end
  if got == expected, do: IO.puts("ok   #{name}"), else: IO.puts("FAIL #{name}\n--- expected\n#{expected}\n--- got\n#{got}")
end
