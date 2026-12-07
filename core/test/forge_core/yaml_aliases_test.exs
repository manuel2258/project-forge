defmodule ForgeCore.YamlAliasesTest do
  @moduledoc """
  EEF-CVE-2026-140436 (GHSA-598v-rvxm-fcp8): yaml_elixir before 2.13.0 expanded nested aliases
  without a bound, so a few hundred bytes of front matter, a question block or a workflow file
  grew the parsing process until the node's memory was gone.

  Each test runs one call in a process with a heap limit and fails if the process is killed. The
  limit is 32 Mi words, 256 MiB: far above what any document forge reads needs, and far below what
  the unbounded expansion takes: on 2.12.2 each of these tests is killed at it.

  `ForgeCore.Workflow.Imports` (its read of an imported file) and `declares_release?/1` call
  `YamlElixir.read_from_string/1` with the same default options, so the same pin covers them; each
  further test would cost a few seconds of the unit tier.
  """
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Document
  alias ForgeCore.Error
  alias ForgeCore.Workflow.Parser

  @heap_words div(256 * 1024 * 1024, 8)

  # Block style, because an anchor on a flow collection (`&l0 [a, b]`) binds to its first scalar in
  # yamerl 0.10 and so does not expand (tried when this was written). Nine levels (`l0` to `l8`) of
  # nine items are 9^9, about 387 million leaf nodes, in 719 bytes: far past the million nodes that
  # 2.13.0 allows an expansion.
  defp bomb do
    first = "l0: &l0\n" <> String.duplicate("  - lol\n", 9)

    levels =
      for i <- 1..8 do
        "l#{i}: &l#{i}\n" <> String.duplicate("  - *l#{i - 1}\n", 9)
      end

    String.trim_trailing(first <> Enum.join(levels))
  end

  # Runs `fun` in a process that the VM kills when its heap passes the limit, and returns what it
  # sent back. Being killed fails the test, which is the point.
  defp bounded(fun) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: @heap_words, kill: true, error_logger: false})
        send(parent, {:result, self(), fun.()})
      end)

    receive do
      {:result, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        flunk("the parse was stopped (#{inspect(reason)}) by a #{@heap_words}-word heap limit")
    after
      60_000 -> flunk("the parse did not answer in a minute")
    end
  end

  test "a front matter of nested aliases is refused, not expanded" do
    assert {:error, [%Error{path: "front_matter", message: "invalid YAML: " <> _}]} =
             bounded(fn -> Document.parse("---\n" <> bomb() <> "\n---\nbody\n") end)
  end

  test "a question block of nested aliases is refused, not expanded" do
    assert {:error,
            [%Error{path: "question[0]", message: "block at line 1: invalid YAML: " <> _}]} =
             bounded(fn ->
               Document.parse("```question\n" <> bomb() <> "\n```\n", blocking: :always)
             end)
  end

  test "a workflow file of nested aliases is refused, not expanded" do
    assert {:error, [%Error{path: "", message: "invalid YAML: " <> _}]} =
             bounded(fn -> Parser.parse(bomb()) end)
  end
end
