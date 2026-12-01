defmodule ForgeTest.SourceCheck do
  @moduledoc """
  What must not be written in a test at all, read from the test files (`docs/design/testing.md` §
  The source scan).

  `ForgeTest.Guard` sees what a test does; this reads what it says, for the forms that need no
  running to refuse: a sync module, a write to global state, a sleep in a unit or integration test,
  an e2e module that does not say why it is e2e. One unit test per project calls `scan/1` **at
  compile time** and asserts there is nothing to report, so the files read are the ones compiled,
  every run, and the test itself touches no file.

  A file that holds a module on the project's legacy list (`test/legacy_modules.txt`) is exempt: it
  is a module still waiting to be migrated, and the list is meant only to get shorter (nothing refuses
  an added name; the review lens does).

  **What it does not see:** a write made in a support module a test calls — which is what the guard
  is for — and anything built by metaprogramming.
  """

  # Every way to write the node's settings that Elixir and Erlang offer, and the other global
  # things a test must not touch: the persistent term table, the logger's configuration, a telemetry
  # handler, the Mix shell. (Registering a name is not scanned.)
  @writes ~r/\b(Application\.(put|delete|put_all)_env|System\.(put|delete)_env|Logger\.configure|Mix\.shell\()|:os\.(put|unset)env\b|:application\.(set|unset)_env\b|:persistent_term\.(put|erase)\b|:telemetry\.(attach|attach_many|detach)\b|:logger\.(set_primary_config|set_handler_config|add_handler|remove_handler|set_application_level|set_module_level)\b/

  @async_false ~r/\basync:\s*false\b|\bgroup:|\buse\s+ExUnit\.Case\b/
  @sleep ~r/\bProcess\.sleep\b|:timer\.sleep\b/
  @refute_receive ~r/\brefute_receive\b/
  @tier ~r/^\s*use\s+[\w.]+,[^\n]*\btier:\s*:(unit|integration|e2e)\b/m
  @override ~r/^\s*@tag\s+tier:\s*:e2e\b/
  @override_why ~r/#\s*Why end to end:/
  @outside ~r/#\s*outside:/
  # Debt, written where it is: a wait the test does not drive, not yet converted to a sync point
  # (`docs/design/testing.md` § Time is not waited for). The scan counts nothing and refuses nothing
  # on such a line; `ForgeTest.SourceCheck.debt/1` lists them.
  @debt ~r/#\s*to be converted:/
  @why ~r/\*\*Why end to end\.\*\*/

  @doc "The patterns, for the test of the scan itself."
  def writes, do: @writes
  def async_false, do: @async_false
  def sleep, do: @sleep

  @doc """
  The offences in every `*_test.exs` under `test_root`, as `"path:line: what"` strings.

  `legacy` is the project's legacy module names; a file declaring one is skipped.
  """
  @spec scan(String.t()) :: [String.t()]
  def scan(test_root) do
    legacy = read_legacy(test_root)

    for path <- Path.wildcard(Path.join(test_root, "**/*_test.exs")),
        source = File.read!(path),
        not Enum.any?(legacy, &String.contains?(source, "defmodule #{&1} do")),
        offence <- check(source),
        do: "#{Path.relative_to(path, test_root)}:#{offence}"
  end

  @doc """
  The offences in one file's text, each `"line: what"`. A line that starts with `#` is a comment.
  """
  @spec check(String.t()) :: [String.t()]
  def check(source) do
    lines = source |> String.split("\n") |> Enum.with_index(1) |> without_heredocs()
    tier = lines |> Enum.map_join("\n", fn {line, _} -> line end) |> tier_of()

    overridden = overridden_lines(lines)

    by_line =
      for {line, number} <- lines,
          code = line |> String.split(" #", parts: 2) |> hd(),
          not String.starts_with?(String.trim_leading(line), "#"),
          line_tier <- [if(MapSet.member?(overridden, number), do: :e2e, else: tier)],
          rule <-
            line_rules(
              code,
              line_tier,
              previous_comment(lines, number),
              previous_debt(lines, number),
              line
            ),
          do: "#{number}: #{rule}: #{String.trim(line)}"

    by_line ++ override_rules(lines) ++ module_rules(source, tier)
  end

  # The lines of the tests that carry `@tag tier: :e2e`: from the `test` line to the `end` at its
  # indent. Those tests are judged by the e2e rules (they may wait for something outside the BEAM,
  # and say what).
  defp overridden_lines(lines) do
    {set, _state} =
      Enum.reduce(lines, {MapSet.new(), :none}, fn {line, number}, {set, state} ->
        override_step(state, line, number, set)
      end)

    set
  end

  defp override_step(:none, line, _number, set),
    do: {set, if(Regex.match?(@override, line), do: :pending, else: :none)}

  defp override_step(:pending, line, number, set) do
    case Regex.run(~r/^(\s*)test\b/, line) do
      [_, indent] -> {MapSet.put(set, number), {:inside, indent}}
      nil -> {set, :pending}
    end
  end

  defp override_step({:inside, indent} = state, line, number, set) do
    set = MapSet.put(set, number)
    if line == indent <> "end", do: {set, :none}, else: {set, state}
  end

  # `@tag tier: :e2e` in a lower module: one test that needs the real thing says why, in the
  # comment above it, and the scan refuses the override with none.
  defp override_rules(lines) do
    for {{line, number}, index} <- Enum.with_index(lines),
        Regex.match?(@override, line),
        not Enum.any?(Enum.slice(lines, max(index - 6, 0), min(index, 6)), fn {before, _} ->
          Regex.match?(@override_why, before)
        end),
        do: "#{number}: a `@tag tier: :e2e` has a comment above it starting `# Why end to end:`"
  end

  # What is between a pair of `\"\"\"` is data: a module's documentation, or the source of the suite
  # a test hands to a child BEAM. Its lines are blanked, so the line numbers stay the file's.
  defp without_heredocs(lines) do
    {lines, _inside} =
      Enum.map_reduce(lines, false, fn {line, number}, inside ->
        delimiters = length(String.split(line, ~s("""))) - 1
        toggled = if rem(delimiters, 2) == 1, do: not inside, else: inside
        {{if(inside or delimiters > 0, do: "", else: line), number}, toggled}
      end)

    lines
  end

  defp line_rules(code, tier, previous, previous_debt, whole) do
    []
    |> add(
      Regex.match?(@async_false, code),
      "a test module is async: no `async: false`, `group:` or `use ExUnit.Case`"
    )
    |> add(
      Regex.match?(@writes, code),
      "writes global state: configure it for the test's own processes"
    )
    |> Kernel.++(
      wait_rules(code, tier, previous, Regex.match?(@debt, whole) or previous_debt, whole)
    )
  end

  # A wait is refused in unit and integration, and in e2e unless it says what outside the BEAM it
  # waits for; one marked as still to be converted (`@debt`) is counted, not refused.
  defp wait_rules(code, tier, previous, debt?, whole) do
    lower? = tier in [:unit, :integration]
    outside? = Regex.match?(@outside, whole) or previous

    []
    |> add(
      lower? and Regex.match?(@sleep, code) and not debt?,
      "sleeps in a #{tier} test: drive the timing from the test"
    )
    |> add(
      lower? and Regex.match?(@refute_receive, code) and not debt?,
      "refute_receive waits for nothing: sync, then refute_received"
    )
    |> add(
      tier == :e2e and Regex.match?(@sleep, code) and not (outside? or debt?),
      "sleeps in an e2e test with no `# outside:` saying what outside the BEAM it waits for"
    )
  end

  defp module_rules(source, :e2e) do
    if Regex.match?(@why, source),
      do: [],
      else: ["1: an e2e module's @moduledoc has a paragraph starting `**Why end to end.**`"]
  end

  defp module_rules(source, nil) do
    if source =~ ~r/\buse\s+(ForgeTest|Forge|ForgeWeb)\.\w*Case\b/,
      do: ["1: no tier declared"],
      else: []
  end

  defp module_rules(_source, _tier), do: []

  defp add(rules, true, rule), do: [rule | rules]
  defp add(rules, false, _rule), do: rules

  defp tier_of(source) do
    case Regex.run(@tier, source) do
      [_, tier] -> String.to_atom(tier)
      nil -> nil
    end
  end

  # Whether the line before `number` is a comment naming what the wait is for.
  defp previous_comment(lines, number) when number > 1 do
    {line, _} = Enum.at(lines, number - 2)
    Regex.match?(@outside, line)
  end

  defp previous_comment(_lines, _number), do: false

  defp previous_debt(lines, number) when number > 1 do
    {line, _} = Enum.at(lines, number - 2)
    Regex.match?(@debt, line)
  end

  defp previous_debt(_lines, _number), do: false

  @doc "The lines that say a wait is still to be converted, as `\"path:line\"`, for the notes' count."
  @spec debt(String.t()) :: [String.t()]
  def debt(test_root) do
    for path <- Path.wildcard(Path.join(test_root, "**/*_test.exs")),
        {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
        Regex.match?(@debt, line),
        do: "#{Path.relative_to(path, test_root)}:#{number}"
  end

  defp read_legacy(test_root) do
    case File.read(Path.join(test_root, "legacy_modules.txt")) do
      {:ok, text} ->
        for line <- String.split(text, "\n"),
            line = String.trim(line),
            line != "",
            not String.starts_with?(line, "#"),
            do: line

      {:error, _} ->
        []
    end
  end
end
