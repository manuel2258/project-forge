defmodule ForgeTest.Machine do
  @moduledoc """
  Which failures of a test run are the machine's and not the change's, and the exit status that
  says so (`docs/design/testing.md` § The gate's exit status).

  **A test is the machine's when it failed *because* it was handed `{:could_not_run, reason}`** —
  what `Forge.Look.run/2` returns for a browser that would not start. The failure's own value is the
  evidence, not the test's name or its output: an `ExUnit.AssertionError` whose *actual* value (the
  right operand, which is where `assert expected == actual` and `assert pattern = actual` both put
  it) is that tuple, or a `MatchError` whose term is. A test that expects a could-not-run and then
  fails a later assertion is not excused by having seen one: that assertion's operands are
  something else, and it stays the change's.

  **What is not recognised fails the safe way.** `assert result, "message"` and
  `assert result == :ok` (the actual value on the left) leave no tuple on the right, and the run is
  the change's.

  The run's status is 2 only when **every** failure ExUnit counted is such a test. One failed
  `setup_all`, one test that timed out, one assertion on anything else, and the run is the change's:
  `bin/check` runs `mix test --exit-status 1` and turns Mix's status into the gate's.
  """

  @status 2

  @doc "The exit status of a run whose every failure is the machine's."
  @spec status() :: 2
  def status, do: @status

  @doc """
  True when `failures` — the list a failed test carries, `{kind, reason, stacktrace}` — is not empty
  and holds nothing but a could-not-run.
  """
  @spec machine_failures?([{atom, term, list}]) :: boolean
  def machine_failures?([_ | _] = failures), do: Enum.all?(failures, &could_not_run?/1)
  def machine_failures?(_), do: false

  @doc "The reason the machine gave, for the report; `\"\"` when there is none."
  @spec reason([{atom, term, list}]) :: String.t()
  def reason(failures) do
    Enum.find_value(failures, "", fn failure ->
      case actual(failure) do
        {:could_not_run, reason} -> reason
        _ -> nil
      end
    end)
  end

  @doc "What the run says on standard error when it ends as the machine's."
  @spec report([{module, atom | String.t(), String.t()}]) :: String.t()
  def report(tests) do
    lines =
      for {module, name, reason} <- tests,
          do: "  * #{inspect(module)}: #{name} — #{reason}"

    """

    The machine could not run #{length(tests)} test#{if length(tests) == 1, do: "", else: "s"}, and nothing else failed (exit #{@status}):

    #{Enum.join(lines, "\n")}

    This is the machine, not the change: nothing it could say about these tests was checked.
    """
  end

  defp could_not_run?(failure), do: match?({:could_not_run, r} when is_binary(r), actual(failure))

  defp actual({:error, %ExUnit.AssertionError{right: right}, _stacktrace}), do: right
  defp actual({:error, %MatchError{term: term}, _stacktrace}), do: term
  defp actual(_failure), do: nil
end
