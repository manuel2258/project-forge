defmodule ForgeTest.SourceCheckTest do
  @moduledoc """
  The source scan's patterns, each shown to refuse what it is for and to leave alone what it is not
  for (`docs/design/testing.md` § The source scan). The scan of the project's own tests is
  `ForgeCore.AsyncStateTest`'s.

  The patterns are spelt in two pieces so that this file does not offend against itself.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.SourceCheck

  defp offences(source), do: SourceCheck.check(source)
  defp unit(code), do: "use ForgeTest.Case, tier: :unit\n" <> code
  defp integration(code), do: "use Forge.DataCase, tier: :integration\n" <> code

  defp e2e(code),
    do:
      "@moduledoc \"**Why end to end.** it shells out\"\nuse ForgeTest.Case, tier: :e2e\n" <> code

  test "every way to write the node's settings is refused" do
    for write <- [
          "Application." <> "put_env(:forge, :x, 1)",
          "Application." <> "delete_env(:forge, :x)",
          "Application." <> "put_all_env(forge: [])",
          "System." <> "put_env(\"A\", \"b\")",
          "System." <> "delete_env(\"A\")",
          ":os." <> "putenv(~c\"A\", ~c\"b\")",
          ":application." <> "set_env(:forge, :x, 1)",
          ":persistent_term." <> "put(:x, 1)",
          ":telemetry." <> "attach(\"a\", [:x], &f/4, nil)",
          "Logger." <> "configure(level: :debug)",
          ":logger." <> "set_primary_config(:level, :debug)",
          "Mix." <> "shell(Mix.Shell.Process)"
        ] do
      assert [_] = offences(unit("  " <> write <> "\n")), write
    end
  end

  test "a test that overrides its module's tier to e2e says why in a comment above it" do
    tag = "@" <> "tag tier: :e2e\n"
    assert [_] = offences(unit(tag <> "test \"x\", do: :ok\n"))

    assert [] =
             offences(
               unit("# Why end to end: a hook refuses.\n" <> tag <> "test \"x\", do: :ok\n")
             )
  end

  test "an e2e test in a lower module may wait for something outside, and say what" do
    tag = "@" <> "tag tier: :e2e\n"
    why = "# Why end to end: a window.\n"
    sleep = "Process." <> "sleep(10)\n"
    waiting = "refute_" <> "receive :x, 50\n"
    body = fn inner -> why <> tag <> "test \"x\" do\n  " <> inner <> "end\n" end

    assert [_] = offences(integration("test \"x\" do\n  " <> waiting <> "end\n"))
    assert [] = offences(integration(body.(waiting)))
    assert [_] = offences(integration(body.(sleep)))
    assert [] = offences(integration(body.("# outside: a socket\n  " <> sleep)))
  end

  test "a wait marked as still to be converted is counted, not refused" do
    waiting = "refute_" <> "receive :x, 50\n"
    sleep = "Process." <> "sleep(10)\n"
    mark = "# to be converted: a window\n"

    assert [_] = offences(integration(waiting))
    assert [] = offences(integration(mark <> waiting))
    assert [] = offences(integration(mark <> sleep))
    assert [_] = offences(integration(mark <> "\n" <> sleep))
    assert [_] = offences(e2e(sleep))
    assert [] = offences(e2e(mark <> sleep))
  end

  test "reading is not writing, and a comment is not code" do
    assert offences(unit("Application.get_env(:forge, :x)\n")) == []
    assert offences(unit("# " <> "Application." <> "put_env(:forge, :x, 1)\n")) == []
  end

  test "a sync module, a group and ExUnit.Case itself are refused" do
    assert [_] = offences("use ForgeTest.Case, tier: :unit, " <> "async:" <> " false\n")
    assert [_] = offences(unit("@x [gro" <> "up: :a]\n"))
    assert [_] = offences("use " <> "ExUnit.Case, async: true\n")
  end

  test "sleeping and waiting for nothing are refused in unit and integration tests" do
    for tier <- [&unit/1, &integration/1] do
      assert [_] = offences(tier.("Process." <> "sleep(10)\n"))
      assert [_] = offences(tier.(":timer." <> "sleep(10)\n"))
      assert [_] = offences(tier.("refute_" <> "receive :x\n"))
    end
  end

  test "an e2e test may sleep when it says what outside the BEAM it waits for" do
    sleep = "Process." <> "sleep(10)"
    assert [_] = offences(e2e(sleep <> "\n"))
    assert offences(e2e(sleep <> " # outside: git's lock\n")) == []
    assert offences(e2e("# outside: chromium paints\n" <> sleep <> "\n")) == []
  end

  test "an e2e module says why it is e2e" do
    assert [message] = offences("use ForgeTest.Case, tier: :e2e\n")
    assert message =~ "Why end to end"
    assert offences(e2e("")) == []
  end

  test "a module with a case template and no tier is refused" do
    assert ["1: no tier declared"] = offences("use ForgeTest.Case\n")
    assert offences("defmodule X do\nend\n") == []
  end
end
