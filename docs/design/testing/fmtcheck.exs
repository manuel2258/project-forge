# usage: elixir fmtcheck.exs files... ; compares Code.format_string! with the file, using the project's formatter options
{opts, _} = Code.eval_file(".formatter.exs")
locals = Keyword.get(opts, :locals_without_parens, [])
line_length = Keyword.get(opts, :line_length, 98)
for f <- System.argv() do
  src = File.read!(f)
  out = IO.iodata_to_binary([Code.format_string!(src, locals_without_parens: locals ++ [plug: 1, plug: 2, get: 2, get: 3, post: 3, post: 2, live: 2, live: 3, pipe_through: 1, scope: 2, scope: 3, field: 2, field: 3, belongs_to: 2, belongs_to: 3, has_many: 3, has_many: 2, attr: 2, attr: 3, slot: 1, slot: 2, slot: 3], line_length: line_length), "\n"])
  if out != src do
    File.write!("/tmp/fmt_out.ex", out)
    IO.puts("DIFF #{f}")
    {d, _} = System.cmd("diff", [f, "/tmp/fmt_out.ex"])
    IO.puts(String.slice(d, 0, 1500))
  end
end
