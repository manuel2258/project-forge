defmodule ForgeWorker.RelayFilterE2ETest do
  @moduledoc """
  The line filter of `forge-job.exe run --relay` (`worker/native/relay_filter.h`,
  `docs/design/worker-windows.md` § The process tree): the worker ends a conversation's input by
  writing the line `__FORGE_CLOSE__`, which the Linux wrapper's read loop stops on and the relay
  must not pass to the child (a line that is not JSON would reach Claude Code, whose input would
  never end). The filter is plain C with no Win32 in it, so it is built here for this machine with
  `zig cc` (the devshell's compiler, which the gate already needs for the helper) and run on
  inputs cut into reads of every size.

  **Why end to end.** It is a real C program compiled by a real compiler and run as a process on
  the bytes of a file: nothing lower may start one, and a copy of the logic in Elixir would test
  the copy. **It says nothing of `forge-job.exe` itself**, which has never run on Windows; the
  relay's use of the filter is read, not run.
  """

  use ForgeTest.Case, tier: :e2e

  # A cold zig cache builds its runtime for the target first, which on a busy machine takes minutes.
  @moduletag timeout: 600_000

  @sizes [1, 2, 3, 7, 4096]

  setup_all do
    dir = Path.join(System.tmp_dir!(), "relay-filter-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    exe = Path.join(dir, "relay_filter_test")
    native = Path.expand("../../native", __DIR__)

    env = [
      {"ZIG_GLOBAL_CACHE_DIR", Path.join(dir, "zig-global")},
      {"ZIG_LOCAL_CACHE_DIR", Path.join(dir, "zig-local")}
    ]

    {out, status} =
      System.cmd(
        "zig",
        [
          "cc",
          "-O1",
          "-Wall",
          "-Wextra",
          "-Werror",
          Path.join(native, "relay_filter_test.c"),
          "-o",
          exe
        ],
        env: env,
        stderr_to_stdout: true
      )

    assert status == 0, "zig cc: #{out}"
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, exe: exe, dir: dir}
  end

  # What the filter passes on and whether it saw the close line, for the input cut into reads of
  # `size` bytes.
  defp filter(ctx, input, size) do
    file = Path.join(ctx.dir, "in-#{System.unique_integer([:positive])}")
    File.write!(file, input)
    {out, status} = System.cmd("sh", ["-c", "#{ctx.exe} #{size} < #{file}"])
    File.rm!(file)
    {out, status == 3}
  end

  defp every_size(ctx, input, expected_out, expected_closed) do
    for size <- @sizes do
      assert filter(ctx, input, size) == {expected_out, expected_closed},
             "input #{inspect(input)} in reads of #{size}"
    end
  end

  test "the close line ends the input and is not passed on, whatever the reads", ctx do
    every_size(ctx, ~s({"a":1}\n__FORGE_CLOSE__\n), ~s({"a":1}\n), true)
  end

  test "a close line with a CR and an LF ends it too", ctx do
    every_size(ctx, "x\r\n__FORGE_CLOSE__\r\n", "x\r\n", true)
  end

  test "bytes after the close line are not read on", ctx do
    every_size(ctx, "__FORGE_CLOSE__\nmore\n", "", true)
  end

  test "a line that only begins like it, or goes on from it, is passed on whole", ctx do
    every_size(ctx, "__FORGE_CLOSEX\n", "__FORGE_CLOSEX\n", false)
    every_size(ctx, "__FORGE\nnext\n", "__FORGE\nnext\n", false)
    every_size(ctx, "__FORGE_CLOSE__ \n", "__FORGE_CLOSE__ \n", false)
  end

  test "the sentinel in the middle of a line, or after a CR that is not a line end, is data",
       ctx do
    every_size(ctx, "x__FORGE_CLOSE__\n", "x__FORGE_CLOSE__\n", false)
    every_size(ctx, "__FORGE_CLOSE__\rX\n", "__FORGE_CLOSE__\rX\n", false)
  end

  test "a close line that is the second one is looked for as the first is", ctx do
    every_size(ctx, "__FORGE_CLOSEX\n__FORGE_CLOSE__\n", "__FORGE_CLOSEX\n", true)
  end

  # The close line is looked for from the start of a line, and a line that has gone past a whole
  # sentinel is data to its end: the sentinel again after it, in the same line, is not a line.
  test "a sentinel that follows a whole one in the same line does not end the input", ctx do
    # A whole sentinel and one more byte, then the sentinel again.
    every_size(
      ctx,
      "__FORGE_CLOSE__X__FORGE_CLOSE__\n",
      "__FORGE_CLOSE__X__FORGE_CLOSE__\n",
      false
    )

    # The same after a partial one.
    every_size(ctx, "__FORGE_CLOSEX__FORGE_CLOSE__\n", "__FORGE_CLOSEX__FORGE_CLOSE__\n", false)

    every_size(
      ctx,
      "__FORGE_CLOSE__\rX__FORGE_CLOSE__\n",
      "__FORGE_CLOSE__\rX__FORGE_CLOSE__\n",
      false
    )
  end

  # A partial match that ends the line (`__FORGE` and a newline) leaves the next line to be looked at
  # as a first one.
  test "a close line after a line that began like it and ended early still ends the input",
       ctx do
    every_size(ctx, "__FORGE\n__FORGE_CLOSE__\n", "__FORGE\n", true)
  end

  test "what is held when the input ends is passed on, and nothing was closed", ctx do
    every_size(ctx, "ok\n__FORGE_CL", "ok\n__FORGE_CL", false)
    every_size(ctx, "__FORGE_CLOSE__", "__FORGE_CLOSE__", false)
    every_size(ctx, "__FORGE_CLOSE__\r", "__FORGE_CLOSE__\r", false)
  end

  test "ordinary input, binary bytes included, goes through unchanged", ctx do
    input = <<0, 255, 10, "{\"type\":\"user\"}", 10, 13, 10, "__", 0>>
    every_size(ctx, input, input, false)
  end
end
