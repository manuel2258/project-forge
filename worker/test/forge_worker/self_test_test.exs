defmodule ForgeWorker.SelfTestTest do
  @moduledoc """
  The self test's report (`docs/design/worker-windows.md` § The self test): one line per check,
  `ok` or `FAILED` and why, then a count, and a status that is non-zero when any check failed.
  Held here with checks the test makes up; the real ones run in `ForgeWorker.SelfTestE2ETest`
  (the ones that apply on Linux) and on a Windows PC (`selftest.cmd`).
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.SelfTest

  defp check(name, result), do: %{name: name, windows_only: false, run: fn -> result end}

  test "every check is a line, then the count, and the status is zero when none failed" do
    checks = [check("first", :ok), check("second", :ok)]

    assert {"ok first\nok second\n2 checks, 0 failed\n", 0} = SelfTest.run(checks: checks)
  end

  test "a failure says why on its own line, on one line, and the status is not zero" do
    checks = [
      check("first", :ok),
      check("second", {:error, "git lfs 3.1.4\nis below   3.4"})
    ]

    assert {text, 1} = SelfTest.run(checks: checks)

    assert text ==
             "ok first\nFAILED second: git lfs 3.1.4 is below 3.4\n2 checks, 1 failed\n"
  end

  test "a check that raises, or exits, is a failed check and not a dead self test" do
    checks = [
      %{name: "raises", windows_only: false, run: fn -> raise "boom" end},
      %{name: "exits", windows_only: false, run: fn -> exit(:gone) end},
      check("after", :ok)
    ]

    assert {text, 1} = SelfTest.run(checks: checks)
    assert text =~ "FAILED raises: boom"
    assert text =~ "FAILED exits: exit: :gone"
    assert text =~ "ok after"
    assert text =~ "3 checks, 2 failed"
  end

  test "a report with no checks is no failure and says so" do
    assert {"0 checks, 0 failed\n", 0} = SelfTest.run(checks: [])
  end

  test "on Linux the checks are the ones that are not Windows-only: two scripts and a repository" do
    names = Enum.map(SelfTest.checks(), & &1.name)

    assert names == [
             "start a .sh script",
             "start a .sh script as a harness does, stdout as lines and stderr in a file",
             "check out and copy a repository with umlauts, CRLF and Windows-1252"
           ]
  end

  test "on Windows every check is listed, the prerequisites first" do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    entries = [%{"name" => "git", "problem" => nil}]
    names = Enum.map(SelfTest.checks(prerequisites: entries), & &1.name)

    assert hd(names) == "prerequisite git"
    assert "start a .ps1 script" in names
    assert "start a .sh script as a harness does, stdout as lines and stderr in a file" in names
    assert "start a .cmd script" in names
    assert "start an .exe" in names
    assert "close the tree when a job ends" in names
    assert "close the tree when a job is cancelled" in names
    assert "core limit" in names
  end

  test "a prerequisite's line carries its version when it has one, so the output says what it saw" do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    entries = [
      %{"name" => "git", "version" => "2.47.1", "problem" => nil},
      %{"name" => "bash", "version" => nil, "problem" => "missing", "minimum" => "5.2"}
    ]

    names = SelfTest.checks(prerequisites: entries) |> Enum.take(2) |> Enum.map(& &1.name)

    assert names == ["prerequisite git 2.47.1", "prerequisite bash"]
  end
end
