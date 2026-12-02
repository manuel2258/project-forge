defmodule ForgeTest.Tier do
  @moduledoc """
  What a test module's `use` line says, and what is done with it.

  A case template (`ForgeTest.Case`, and the platform's `Forge.DataCase`, `ForgeWeb.ConnCase`,
  `ForgeWeb.ChannelCase`) hands its options to `using/3`, which

  - **refuses at compile time** a missing or unknown `tier:`, a tier the template cannot be (a
    database template is never `:unit`), `group:`, a second tiered `use` in one module, and
    `async: false`;
  - returns the code that makes the module run `async: true`, tags it with its tier and defines
    `__forge_tier__/0`, which `ForgeTest.Formatter` checks.

  There is no list of modules exempt from this: the one that held the suite's last sync modules
  (`test/legacy_modules.txt`, ticket 86) was emptied and deleted by ticket 95, so every module is
  async and is held to its tier.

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
      def __forge_tier__, do: unquote(tier)

      setup context do
        ForgeTest.Case.begin(context, unquote(tier))
      end

      unquote(extra)
    end
  end

  @doc false
  def parse!(opts, caller, allowed) do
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

    {tier, async!(opts, fail)}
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

  defp async!(opts, fail) do
    case Keyword.get(opts, :async, true) do
      true ->
        true

      false ->
        fail.(
          "`async: false` is not allowed: every test module is async (docs/design/testing.md)"
        )
    end
  end
end
