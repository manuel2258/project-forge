defmodule ForgeWorker.CoresTest do
  @moduledoc """
  The core limit of a Windows worker (`docs/design/worker-windows.md` § The core limit, criterion
  13 of ticket 101): applied to the worker's own process by `forge-job.exe affinity`, and a limit
  that could not be set becomes a prerequisite that failed, so the machine takes no job rather than
  reporting a number it does not keep. The helper and the processor count are given, so nothing
  here starts a program.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Cores

  # `nil` is no setting at all: a key set to nil would send the lookup to the system's environment.
  defp windows(cores \\ nil) do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    if cores, do: ForgeTest.Config.put(:forge_worker, :cores, cores)
  end

  test "a Linux machine has nothing to apply, whatever FORGE_CORES says" do
    ForgeTest.Config.put(:forge_worker, :cores, 2)

    assert Cores.apply(run: fn _exe, _args -> flunk("nothing is started on Linux") end) == []
  end

  test "a Windows machine with no limit set has no entry" do
    windows()

    assert Cores.apply(run: fn _exe, _args -> flunk("no limit, no helper") end) == []
  end

  test "a limit that the helper sets is an entry with no problem, asking for this process and N" do
    windows(2)
    test = self()

    run = fn exe, args ->
      send(test, {:ran, exe, args})
      {"", 0}
    end

    assert [%{"name" => "core limit", "version" => "2", "problem" => nil}] =
             Cores.apply(run: run, logical: 8)

    assert_received {:ran, exe, ["affinity", pid, "2"]}
    assert pid == System.pid()
    assert Path.basename(exe) == "forge-job.exe"
  end

  test "a limit written with spaces is the number it says, in the entry too" do
    windows(" 2 ")

    assert [%{"version" => "2", "problem" => nil}] =
             Cores.apply(run: fn _exe, _args -> {"", 0} end, logical: 8)
  end

  test "a helper that refuses is a failed prerequisite with its words" do
    windows(2)
    run = fn _exe, _args -> {"forge-job: could not set the mask\n", 1} end

    assert [%{"problem" => "failed", "detail" => detail}] = Cores.apply(run: run, logical: 8)
    assert detail =~ "exited 1"
    assert detail =~ "could not set the mask"
  end

  test "a helper that cannot be started is a failed prerequisite that names it" do
    windows(2)

    assert [%{"problem" => "failed", "detail" => detail}] =
             Cores.apply(run: fn _exe, _args -> :error end, logical: 8)

    assert detail =~ "could not be started"
  end

  test "a limit above the machine's own count is refused, and the helper is not asked" do
    windows(16)

    assert [%{"problem" => "failed", "detail" => detail}] =
             Cores.apply(run: fn _exe, _args -> flunk("not asked") end, logical: 8)

    assert detail =~ "16 is above the machine's 8"
  end

  test "a limit that is not a whole number above zero is refused" do
    for bad <- ["many", "0", "-1", "2.5"] do
      windows(bad)

      assert [%{"problem" => "failed", "detail" => detail}] =
               Cores.apply(run: fn _exe, _args -> flunk("not asked") end, logical: 8)

      assert detail =~ "whole number", bad
    end
  end
end
