defmodule ForgeWorker.Programs do
  @moduledoc """
  A small program, written once and run two ways: as an `sh` script by `ForgeWorker.Job.Proc.Port`,
  and as Elixir by `ForgeWorker.Job.Proc.Memory` (`docs/design/testing.md` § Seams). `script/1` takes
  a list of steps and returns the text of the script, which carries the steps in a
  `# forge-steps:` line that the stand-in reads and `sh` ignores. **The two must say the same
  thing**, which `ForgeWorker.Job.ProcContract` holds them to: it is run against both.

  Steps (a `$NAME` in a text, a path or an echo is the variable's value, as `sh` would expand it,
  and an unset one is empty; texts hold no quote, backslash or backtick):

    * `{:echo, text}`, `{:echo_n, text}` (no newline), `{:stderr, text}` — written to the log
    * `:echo_args` — each argument on a line of its own
    * `:cat_stdin` — what it is given on stdin, to its end, on stdout (a command's stdin is empty)
    * `{:write, path, text}` — a file, its parents made; `{:write_env, path, name}` — a file
      holding a variable's value, byte for byte
    * `{:exit, status}` — ends with it; a program that does not say ends with 0
    * `:wait` — until it is signalled: TERM ends it with 143, KILL with 137
    * `:wait_ignoring_term` — the same, but TERM does nothing; only KILL ends it
  """

  @marker "# forge-steps: "

  @type step ::
          {:echo, String.t()}
          | {:echo_n, String.t()}
          | {:stderr, String.t()}
          | :echo_args
          | :cat_stdin
          | {:write, String.t(), String.t()}
          | {:write_env, String.t(), String.t()}
          | {:exit, non_neg_integer()}
          | :wait
          | :wait_ignoring_term

  @doc "The text of the script that does `steps`."
  @spec script([step()]) :: String.t()
  def script(steps) do
    "#!/bin/sh\n" <>
      @marker <>
      Base.encode64(:erlang.term_to_binary(steps)) <>
      "\n" <>
      Enum.map_join(steps, "", &sh/1) <> "exit 0\n"
  end

  @doc "The steps a script carries, or `:error` for a text that is not one of this module's."
  @spec steps(String.t()) :: {:ok, [step()]} | :error
  def steps(text) do
    with [_, encoded] <- Regex.run(~r/^# forge-steps: (\S+)$/m, text),
         {:ok, binary} <- Base.decode64(encoded) do
      {:ok, :erlang.binary_to_term(binary, [:safe])}
    else
      _ -> :error
    end
  end

  @doc "`text` with each `$NAME` replaced by its value in `env` (a map), as `sh` does inside quotes."
  @spec expand(String.t(), %{String.t() => String.t()}) :: String.t()
  def expand(text, env) do
    Regex.replace(~r/\$([A-Za-z_][A-Za-z0-9_]*)/, text, fn _all, name ->
      Map.get(env, name, "")
    end)
  end

  defp sh({:echo, text}), do: "printf '%s\\n' \"#{text}\"\n"
  defp sh({:echo_n, text}), do: "printf '%s' \"#{text}\"\n"
  defp sh({:stderr, text}), do: "printf '%s\\n' \"#{text}\" >&2\n"
  defp sh(:echo_args), do: "for a in \"$@\"; do printf '%s\\n' \"$a\"; done\n"

  defp sh(:cat_stdin), do: "cat\n"

  defp sh({:write, path, text}),
    do: "mkdir -p \"$(dirname \"#{path}\")\"; printf '%s' '#{text}' > \"#{path}\"\n"

  defp sh({:write_env, path, name}),
    do: "mkdir -p \"$(dirname \"#{path}\")\"; printf '%s' \"$#{name}\" > \"#{path}\"\n"

  defp sh({:exit, status}), do: "exit #{status}\n"
  defp sh(:wait), do: "exec sleep 300\n"
  defp sh(:wait_ignoring_term), do: "trap '' TERM; while :; do sleep 1; done\n"
end
