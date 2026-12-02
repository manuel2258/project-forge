defmodule ForgeTest.Mutation do
  @moduledoc """
  The mutation runner (`docs/design/testing.md` § Mutation runner): a mutation of the code under
  test, applied to the **VM that runs the tests and written nowhere**, and a campaign that runs the
  tests that guard each one and says which survived.

  A campaign is `test/mutations/<area>.exs`, a list of maps:

      %{id: "claims-order", file: "lib/x.ex", find: "a < b", replace: "a <= b",
        tests: ["test/x_test.exs"], equivalent: nil}

  - `find` occurs **exactly once** in `file`; an entry that matches nothing, or twice, is an error in
    the campaign, never a mutation that did nothing.
  - `tests` are the test files that must fail with it applied (paths from the project's root).
  - `equivalent: "<why>"` says the mutation changes nothing observable. It must survive, and
    `file` must carry a comment saying `equivalent mutant` within a few lines of `find`, so that the
    next person does not write a test that cannot fail (`CLAUDE.md` § Testing).

  ## How a mutation is applied

  `apply_from_env!/0`, the first thing in a project's `test_helper.exs`, reads
  `FORGE_MUTATE=<area>#<id>`, takes the entry, and compiles the mutated text of `file` with
  `Code.compile_string/2` over the loaded module. **Nothing is written to disk**, so a run that is
  killed at any point leaves the checkout exactly as it found it (a mutation left in the tree is how
  a reviewer's hand-made one once became a ticket's changeset).

  Limits: code evaluated when it compiles (a macro, an attribute read from a file) is not mutated
  by this, and needs a commit and a plain run; a process that is already running the old module
  keeps it until its next call through the module's name.

  ## How a campaign runs

  `run_entry/2` runs `mix test <tests>` as a child with `FORGE_MUTATE` in **its** environment only
  and a `TMPDIR` of its own: *killed* when it ran and reported failures, *survived* when it ran and
  passed, *invalid* when it did not run (a compile error, no test executed, a timeout): that is an
  error in the campaign and is never counted as killed. A driver module (`ForgeTest.Mutation.Campaign`)
  makes one test of each entry, and exists only when a campaign is asked for.
  """

  @keys [:id, :file, :find, :replace, :tests]

  @type entry :: %{
          required(:id) => String.t(),
          required(:file) => String.t(),
          required(:find) => String.t(),
          required(:replace) => String.t(),
          required(:tests) => [String.t()],
          optional(:equivalent) => String.t() | nil
        }

  ## Reading a campaign

  @doc "The entries of `test/mutations/<area>.exs` under `root`, checked."
  @spec entries!(String.t(), String.t()) :: [entry()]
  def entries!(area, root \\ File.cwd!()) do
    path = Path.join([root, "test", "mutations", area <> ".exs"])
    {entries, _} = Code.eval_file(path)

    unless is_list(entries) and entries != [],
      do: raise(ArgumentError, "#{path} is not a list of entries")

    for entry <- entries, do: check_entry!(entry, path)
    ids = Enum.map(entries, & &1.id)

    if ids != Enum.uniq(ids),
      do: raise(ArgumentError, "#{path} has two entries with one id")

    entries
  end

  defp check_entry!(entry, path) do
    missing = for key <- @keys, not is_map_key(entry, key), do: key

    if missing != [],
      do: raise(ArgumentError, "an entry of #{path} lacks #{inspect(missing)}: #{inspect(entry)}")

    if entry.tests == [] or not Enum.all?(entry.tests, &is_binary/1),
      do: raise(ArgumentError, "entry #{entry.id} of #{path} names no test file")

    if entry.find == entry.replace,
      do: raise(ArgumentError, "entry #{entry.id} of #{path} changes nothing")

    entry
  end

  @doc """
  What a run is asked to mutate: `FORGE_MUTATE=<area>#<id>` of the environment. `nil` when it is not
  a mutated run.
  """
  @spec requested() :: {String.t(), String.t()} | nil
  def requested do
    with spec when is_binary(spec) <- System.get_env("FORGE_MUTATE"),
         [area, id] <- String.split(spec, "#", parts: 2) do
      {area, id}
    else
      nil -> nil
      _ -> raise ArgumentError, "FORGE_MUTATE is `<area>#<id>`"
    end
  end

  @doc """
  The campaign a compile of the driver is asked for: `FORGE_MUTATION=<area>[#<id>,<id>…]` of the
  environment, or the same in `test/mutation.flag` (a run whose environment cannot be set, which is
  how a forge command is invoked, reads the file). `:all` or the ids chosen for `area`; `nil` when
  the campaign of another area, or none, is asked for.
  """
  @spec selection(String.t(), String.t()) :: :all | [String.t()] | nil
  def selection(area, root \\ File.cwd!()) do
    spec =
      System.get_env("FORGE_MUTATION") ||
        case File.read(Path.join([root, "test", "mutation.flag"])) do
          {:ok, text} -> String.trim(text)
          {:error, _} -> nil
        end

    parse_selection(spec, area)
  end

  @doc false
  @spec parse_selection(String.t() | nil, String.t()) :: :all | [String.t()] | nil
  def parse_selection(spec, area) do
    case spec && String.split(spec, "#", parts: 2) do
      [^area] -> :all
      [^area, ids] -> String.split(ids, ",", trim: true)
      _ -> nil
    end
  end

  ## Applying a mutation

  @doc """
  The text with `find` replaced, when it occurs exactly once: `{:ok, text}`, or `{:error, :not_found}`
  or `{:error, :ambiguous}`.
  """
  @spec mutate(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :not_found | :ambiguous}
  def mutate(text, find, replace) do
    case :binary.matches(text, find) do
      [] ->
        {:error, :not_found}

      [{at, len}] ->
        {:ok,
         binary_part(text, 0, at) <>
           replace <> binary_part(text, at + len, byte_size(text) - at - len)}

      _ ->
        {:error, :ambiguous}
    end
  end

  @doc """
  Recompiles `entry.file` (under `root`) with the mutation, in this VM. Returns the modules it
  defined. Raises when `find` is not found exactly once.
  """
  @spec apply_entry!(entry(), String.t()) :: [module()]
  def apply_entry!(entry, root \\ File.cwd!()) do
    path = Path.expand(entry.file, root)
    text = File.read!(path)

    case mutate(text, entry.find, entry.replace) do
      {:ok, mutated} ->
        for {module, _binary} <- Code.compile_string(mutated, path), do: module

      {:error, why} ->
        raise ArgumentError,
              "mutation #{entry.id}: `find` was #{why} in #{entry.file}; it must occur exactly once"
    end
  end

  @doc """
  `test_helper.exs` calls this first: with `FORGE_MUTATE` set, the entry it names is applied to this
  VM before any test runs. Does nothing otherwise.
  """
  @spec apply_from_env!() :: :ok
  def apply_from_env! do
    case requested() do
      nil ->
        :ok

      {area, id} ->
        # `FORGE_MUTATE_ROOT` is where the project is, for a run whose working directory is not it:
        # the child suites of `ForgeTest.ChildSuiteTest`, which load the kit from the project's build.
        root = System.get_env("FORGE_MUTATE_ROOT") || File.cwd!()

        entry =
          Enum.find(entries!(area, root), &(&1.id == id)) || raise "no entry #{id} in #{area}"

        # Redefining a module is the point; the compiler would warn about each one.
        Code.put_compiler_option(:ignore_module_conflict, true)
        apply_entry!(entry, root)
        :ok
    end
  end

  ## Running one

  @doc """
  Runs `mix test <entry.tests>` in `root` with the mutation applied in the child, and says what
  happened: `:killed`, `:survived` or `{:invalid, output}`.

  Options: `:cmd` (the program and the arguments before `test`, `{"mix", []}`), `:tmp` (a directory
  for the child's `TMPDIR`, which it makes), `:timeout` in milliseconds (a child that runs longer is
  killed and the entry is invalid), `:env` (more variables for the child).
  """
  @spec run_entry(String.t(), entry(), keyword()) :: :killed | :survived | {:invalid, String.t()}
  def run_entry(area, entry, opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())
    {program, before} = Keyword.get(opts, :cmd, {"mix", []})
    tmp = Keyword.fetch!(opts, :tmp)
    File.mkdir_p!(tmp)

    env = [
      {"FORGE_MUTATE", "#{area}##{entry.id}"},
      {"TMPDIR", tmp},
      {"MIX_ENV", "test"}
      | Keyword.get(opts, :env, [])
    ]

    exe = System.find_executable(program) || raise "no #{program} on the PATH"

    {output, status} =
      spawn_child(
        exe,
        before ++ ["test" | entry.tests],
        root,
        env,
        Keyword.get(opts, :timeout, 900_000)
      )

    classify(output, status)
  end

  # A port and not `System.cmd/3`, which has no timeout: a child that hangs is killed by its OS pid.
  defp spawn_child(exe, args, root, env, timeout) do
    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
        cd: root,
        env: for({k, v} <- env, do: {String.to_charlist(k), String.to_charlist(v)})
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    collect(port, os_pid, "", System.monotonic_time(:millisecond) + timeout)
  end

  defp collect(port, os_pid, acc, deadline) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, os_pid, acc <> data, deadline)
      {^port, {:exit_status, status}} -> {acc, status}
    after
      wait ->
        System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
        {acc <> "\n[timed out: the child was killed]", :timeout}
    end
  end

  @doc false
  @spec classify(String.t(), non_neg_integer() | :timeout) ::
          :killed | :survived | {:invalid, String.t()}
  def classify(output, status) do
    summary = Regex.scan(~r/(\d+) tests?, (\d+) failures?/, output)

    case {status, List.last(summary)} do
      {:timeout, _} -> {:invalid, output}
      {_, nil} -> {:invalid, output}
      {_, [_, "0", _]} -> {:invalid, output}
      {0, [_, _, "0"]} -> :survived
      {_, [_, _, failures]} when failures != "0" -> :killed
      _ -> {:invalid, output}
    end
  end

  @doc """
  Asserts one entry as its campaign says: killed, or (when it says `equivalent`) survived with the
  comment at the code. Raises `ExUnit.AssertionError` otherwise. The driver's one test calls it.
  """
  @spec verify!(String.t(), entry(), keyword()) :: :ok
  def verify!(area, entry, opts) do
    result = run_entry(area, entry, opts)

    case verdict(result, entry, Keyword.get(opts, :root, File.cwd!())) do
      :ok -> :ok
      {:fail, message} -> fail!(message)
    end
  end

  @doc """
  What the campaign says of one entry's result: `:ok`, or `{:fail, message}`. A survivor fails unless
  the entry says it is equivalent *and* the code says so too; a kill fails an entry that says it is
  equivalent; a child that did not run is never a kill.
  """
  @spec verdict(:killed | :survived | {:invalid, String.t()}, entry(), String.t()) ::
          :ok | {:fail, String.t()}
  def verdict(result, entry, root) do
    case {result, Map.get(entry, :equivalent)} do
      {:killed, nil} ->
        :ok

      {:survived, nil} ->
        {:fail,
         "#{entry.id} SURVIVED: no test of #{inspect(entry.tests)} fails with `#{entry.find}` → `#{entry.replace}` in #{entry.file}. Strengthen a test until it fails, or mark the code as an equivalent mutant and say why in the entry."}

      {{:invalid, output}, _} ->
        {:fail,
         "#{entry.id} did not run (a compile error, no test executed, or a timeout): an error in the campaign, not a kill.\n#{tail(output)}"}

      {:survived, why} ->
        if marked_equivalent?(entry, root),
          do: :ok,
          else:
            {:fail,
             "#{entry.id} survives as it says (#{why}), but #{entry.file} has no `equivalent mutant` comment within a few lines of `#{entry.find}`"}

      {:killed, why} ->
        {:fail,
         "#{entry.id} is marked equivalent (#{why}) but a test killed it: it is not equivalent. Remove the mark."}
    end
  end

  @doc "Whether `entry.file` says `equivalent mutant` within six lines of `find`."
  @spec marked_equivalent?(entry(), String.t()) :: boolean()
  def marked_equivalent?(entry, root) do
    text = root |> Path.join(entry.file) |> File.read!()

    case :binary.match(text, entry.find) do
      {at, _} ->
        line = text |> binary_part(0, at) |> String.split("\n") |> length()
        lines = String.split(text, "\n")
        window = Enum.slice(lines, max(line - 7, 0), 13)
        Enum.any?(window, &(&1 =~ ~r/equivalent mutant/i))

      :nomatch ->
        false
    end
  end

  defp fail!(message), do: raise(ExUnit.AssertionError, message: message)

  defp tail(output) do
    output |> String.split("\n") |> Enum.take(-25) |> Enum.join("\n")
  end
end

defmodule ForgeTest.Mutation.Campaign do
  @moduledoc """
  The driver of a campaign: `use`d by an e2e module, it makes one test of each entry of
  `test/mutations/<area>.exs`, **only when that campaign is asked for** (`ForgeTest.Mutation.selection/2`).
  The decision is made when the module compiles, not by a tag: an `--include tier:e2e` beats any
  `--exclude`, so a tag would have the gate run a campaign (the `:root` tests decide the same way).

      defmodule ForgeWorker.MutationCampaignTest do
        @moduledoc "**Why end to end.** …"
        use ForgeTest.Case, tier: :e2e
        use ForgeTest.Mutation.Campaign, area: "worker"
      end
  """

  defmacro __using__(opts) do
    area = Keyword.fetch!(opts, :area)

    tests =
      case ForgeTest.Mutation.selection(area) do
        nil ->
          []

        selected ->
          entries = ForgeTest.Mutation.entries!(area)

          entries =
            if selected == :all, do: entries, else: Enum.filter(entries, &(&1.id in selected))

          for entry <- entries do
            quote do
              test unquote(entry.id) do
                ForgeTest.Mutation.verify!(
                  unquote(area),
                  unquote(Macro.escape(entry)),
                  tmp: Path.join(ForgeTest.Case.tmp_dir(), "mutant"),
                  timeout: 1_500_000
                )
              end
            end
          end
      end

    quote do
      @moduletag mutation: unquote(area)
      @moduletag timeout: 1_800_000
      unquote_splicing(tests)
    end
  end
end
