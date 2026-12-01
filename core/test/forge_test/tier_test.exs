defmodule ForgeTest.TierTest do
  @moduledoc """
  What a `use` line is refused for at compile time (`docs/design/testing.md` § Declaring a tier).
  `ForgeTest.Tier.parse!/4` is called as the template's macro calls it, with the caller's module and
  position, so nothing is compiled and no module is registered with ExUnit.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.Tier

  @caller %{module: Some.TestModule, file: "some_test.exs", line: 3}
  @all [:unit, :integration, :e2e]

  defp parse(opts, allowed \\ @all, legacy \\ false),
    do: Tier.parse!(opts, @caller, allowed, legacy)

  test "a declared tier is async by default" do
    assert parse(tier: :unit) == {:unit, true}
    assert parse(tier: :e2e) == {:e2e, true}
  end

  test "no tier is refused, and the message says which module" do
    error = assert_raise CompileError, fn -> parse([]) end
    assert error.description =~ "Some.TestModule declares no tier"
  end

  test "an unknown tier is refused" do
    error = assert_raise CompileError, fn -> parse(tier: :fast) end
    assert error.description =~ "unknown tier :fast"
  end

  test "a tier the template cannot be is refused: a database template is never unit" do
    error = assert_raise CompileError, fn -> parse([tier: :unit], [:integration, :e2e]) end
    assert error.description =~ "cannot be tier :unit"
  end

  # `bin/check` runs core as unit and e2e only: a core file of a tier no step runs would be counted
  # and never run.
  test "core has no integration tier, and the other projects have all three" do
    assert ForgeTest.Case.allowed_tiers(:forge_core) == [:unit, :e2e]
    assert ForgeTest.Case.allowed_tiers(:forge_worker) == @all
    assert ForgeTest.Case.allowed_tiers(:forge) == @all

    error =
      assert_raise CompileError, fn ->
        parse([tier: :integration], ForgeTest.Case.allowed_tiers(:forge_core))
      end

    assert error.description =~ "cannot be tier :integration"
  end

  test "a sync module is refused unless it is on the legacy list" do
    error = assert_raise CompileError, fn -> parse([{:tier, :e2e}, {:async, false}]) end
    assert error.description =~ "async:" <> " false"
  end

  test "a legacy module may stay sync" do
    assert parse([{:tier, :e2e}, {:async, false}], @all, true) == {:e2e, false}
  end

  test "async: true is the same as no option" do
    assert parse(tier: :unit, async: true) == {:unit, true}
  end

  test "a group is refused whoever asks" do
    for legacy <- [false, true] do
      error =
        assert_raise CompileError, fn ->
          parse([{:tier, :unit}, {String.to_atom("gro" <> "up"), :x}], @all, legacy)
        end

      assert error.description =~ "gro" <> "up:"
    end
  end

  test "an option nobody knows is refused" do
    error = assert_raise CompileError, fn -> parse(tier: :unit, register: false) end
    assert error.description =~ "register"
  end

  test "a second tiered use in one module is refused" do
    module = ForgeTest.TierTest.Twice

    Module.create(
      module,
      quote do
        Module.put_attribute(__MODULE__, :forge_tier, :unit)

        error =
          try do
            ForgeTest.Tier.using([tier: :unit], __ENV__, [:unit])
          rescue
            e in CompileError -> e
          end

        @error error
        def error, do: @error
      end,
      __ENV__
    )

    assert %CompileError{description: description} = module.error()
    assert description =~ "declares a tier twice"
  end

  test "the legacy list is read as a list of module names" do
    assert is_list(Tier.legacy_modules())
  end
end
