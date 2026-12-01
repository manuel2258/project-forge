defmodule ForgeTest.Tier do
  @moduledoc """
  What a test module's `use` line says, and what is done with it.

  A case template (`ForgeTest.Case`, and the platform's `Forge.DataCase`, `ForgeWeb.ConnCase`,
  `ForgeWeb.ChannelCase`) hands its options to `using/3`, which

  - **refuses at compile time** a missing or unknown `tier:`, a tier the template cannot be (a
    database template is never `:unit`), `group:`, a second tiered `use` in one module, and
    `async: false` — unless the module is listed in the project's `test/legacy_modules.txt`;
  - returns the code that makes the module run `async: true`, tags it with its tier and defines
    `__forge_tier__/0`, which `ForgeTest.Formatter` checks.

  The legacy list is how a suite that was written sync is moved a module at a time (ticket 86): a
  listed module is `:e2e`, may stay `async: false` and may write global state, and the list is meant
  only to get shorter (nothing refuses an added name; the review lens does). The ticket's last phase
  would delete it and this reading; that phase is not done.

  See `docs/design/testing.md` § Declaring a tier.
  """

  @tiers [:unit, :integration, :e2e]

  @doc "The tiers there are."
  def tiers, do: @tiers

  @doc """
  The quoted code a case template's `__using__` returns for `opts`, called from the macro.

  `allowed` is the tiers the template may be. `extra` is quoted code the template adds (its own
  `import`s and `setup`), placed after the module is registered with ExUnit.
  """
  def using(opts, caller, allowed, extra \\ nil) do
    module = caller.module
    {tier, async} = parse!(opts, caller, allowed)
    legacy = legacy?(module)

    if Module.get_attribute(module, :forge_tier) do
      raise CompileError,
        file: caller.file,
        line: caller.line,
        description: "#{inspect(module)} declares a tier twice; a test module has exactly one"
    end

    Module.put_attribute(module, :forge_tier, tier)

    quote do
      use ExUnit.Case, async: unquote(async)
      @moduletag tier: unquote(tier)
      @moduletag legacy: unquote(legacy)
      def __forge_tier__, do: unquote(tier)

      setup context do
        ForgeTest.Case.begin(context, unquote(tier), unquote(legacy))
      end

      unquote(extra)
    end
  end

  @doc false
  def parse!(opts, caller, allowed), do: parse!(opts, caller, allowed, legacy?(caller.module))

  @doc false
  def parse!(opts, caller, allowed, legacy) do
    opts = Macro.expand(opts, caller)

    fail = fn why ->
      raise CompileError, file: caller.file, line: caller.line, description: why
    end

    unless Keyword.keyword?(opts), do: fail.("`use` takes keyword options: `tier: :unit`")
    check_keys!(opts, fail)

    tier = tier!(opts, caller, fail)

    unless tier in allowed do
      fail.(
        "this case template cannot be tier #{inspect(tier)}: it is one of #{inspect(allowed)}"
      )
    end

    {tier, async!(opts, legacy, fail)}
  end

  defp check_keys!(opts, fail) do
    case Keyword.keys(opts) -- [:tier, :async] do
      [] ->
        :ok

      [:group | _] ->
        fail.("`group:` is not allowed: every test module runs in the one async pool")

      keys ->
        fail.("unknown option(s) #{inspect(keys)}: a test module takes `tier:` and nothing else")
    end
  end

  defp tier!(opts, caller, fail) do
    case Keyword.fetch(opts, :tier) do
      {:ok, tier} when tier in @tiers ->
        tier

      {:ok, other} ->
        fail.("unknown tier #{inspect(other)}: one of #{inspect(@tiers)}")

      :error ->
        fail.(
          "#{inspect(caller.module)} declares no tier: `use #{inspect(caller.module)}, tier: :unit | :integration | :e2e`"
        )
    end
  end

  defp async!(opts, legacy, fail) do
    case Keyword.get(opts, :async, true) do
      true ->
        true

      false when legacy ->
        false

      false ->
        fail.(
          "`async: false` is not allowed: every test module is async (docs/design/testing.md)"
        )
    end
  end

  @doc "Whether `module` is on the project's legacy list (`test/legacy_modules.txt`)."
  def legacy?(module), do: inspect(module) in legacy_modules()

  @doc """
  The legacy list of the project being compiled; none if there is no file.

  The test run reads the list once, when the guard starts (`ForgeTest.Owner.start/0`, with the
  project as the working directory), and keeps it in the owner table, so that a test which compiles
  a module asks no file system question. The compiler of the test files finds the table empty at
  the first file and reads `test/legacy_modules.txt` itself.
  """
  def legacy_modules do
    case ForgeTest.Owner.legacy() do
      nil -> read_legacy()
      list -> list
    end
  end

  @doc false
  def read_legacy do
    path = Path.join(File.cwd!(), "test/legacy_modules.txt")

    case File.read(path) do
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
