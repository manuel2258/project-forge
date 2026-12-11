defmodule ForgeWorker.PrerequisitesTest do
  @moduledoc """
  What a Windows machine must have before it takes a job, judged without a Windows machine
  (`docs/design/worker-windows.md` § Prerequisites and their minimums): each tool's version parsed from what it
  prints, held to its minimum component by component, a missing or failed tool saying so, and the
  npm `.cmd` wrapper of Claude Code refused. `probe/1` is given the way it runs and finds, so
  nothing here starts a program.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Prerequisites

  describe "parse_version/2" do
    test "reads the version each tool prints, and not a later number in the same line" do
      assert {:ok, "2.47.1"} =
               Prerequisites.parse_version("git", "git version 2.47.1.windows.1\n")

      assert {:ok, "3.4.0"} =
               Prerequisites.parse_version(
                 "git lfs",
                 "git-lfs/3.4.0 (GitHub; windows amd64; go 1.21.1)\n"
               )

      assert {:ok, "5.2.26"} =
               Prerequisites.parse_version(
                 "bash",
                 "GNU bash, version 5.2.26(1)-release (x86_64-pc-msys)\nCopyright"
               )

      assert {:ok, "2.1.3"} = Prerequisites.parse_version("claude", "2.1.3 (Claude Code)\n")
    end

    test "is an error for text that holds no version" do
      for name <- ["git", "git lfs", "bash", "claude"] do
        assert :error = Prerequisites.parse_version(name, "command not found")
      end
    end
  end

  describe "compare/2" do
    test "is by number, component by component: 3.10 is above 3.4" do
      assert :ok = Prerequisites.compare("3.10", "3.4")
      assert :old = Prerequisites.compare("3.1.4", "3.4")
      assert :old = Prerequisites.compare("2.46.9", "2.47")
    end

    test "the minimum itself passes, and a missing component counts as zero" do
      assert :ok = Prerequisites.compare("2.47", "2.47")
      assert :ok = Prerequisites.compare("2.47.0", "2.47")
      assert :old = Prerequisites.compare("2.47", "2.47.1")
    end

    test "text that is not a dotted number is an error" do
      assert :error = Prerequisites.compare("two", "2.47")
      assert :error = Prerequisites.compare("2.47", "")
    end
  end

  describe "judge/3" do
    test "a tool at or above its minimum has no problem" do
      assert %{"name" => "git", "version" => "2.47.1", "minimum" => "2.47", "problem" => nil} =
               Prerequisites.judge("git", "2.47", {:ok, "2.47.1"})
    end

    test "a tool below it is old, and says which version it is" do
      assert %{"version" => "3.1.4", "problem" => "old"} =
               Prerequisites.judge("git lfs", "3.4", {:ok, "3.1.4"})
    end

    test "a tool that is not there is missing, and one that could not be asked has failed" do
      assert %{"version" => nil, "problem" => "missing"} =
               Prerequisites.judge("bash", "5.2", :missing)

      assert %{"problem" => "failed", "detail" => "crashed"} =
               Prerequisites.judge("bash", "5.2", {:failed, "crashed"})
    end

    test "a detail is clipped to one line of at most 120 characters" do
      entry =
        Prerequisites.judge("git", "2.47", {:failed, "a\nb\r\n" <> String.duplicate("x", 300)})

      assert entry["detail"] =~ ~r/\Aa b x+\z/
      assert String.length(entry["detail"]) == 120
    end
  end

  describe "judge/3, a version that is not a number" do
    test "has failed as unreadable rather than passing or being old" do
      assert %{"version" => "two", "problem" => "failed", "detail" => "unreadable version"} =
               Prerequisites.judge("git", "2.47", {:ok, "two"})
    end
  end

  describe "minimums/0" do
    test "names the four tools of the design note" do
      assert Enum.map(Prerequisites.minimums(), &elem(&1, 0)) ==
               ["git", "git lfs", "bash", "claude"]
    end
  end

  describe "find_claude/2" do
    test "a claude.exe on the PATH is the program" do
      exists? = &(&1 == "C:/Users/me/.local/bin/claude.exe")

      assert {:ok, "C:/Users/me/.local/bin/claude.exe"} =
               Prerequisites.find_claude("C:/Windows;C:/Users/me/.local/bin", exists?)
    end

    test "only the npm wrapper is a wrapper, which is reported and not used" do
      exists? = &(&1 == "C:/npm/claude.cmd")

      assert {:wrapper, "C:/npm/claude.cmd"} = Prerequisites.find_claude("C:/npm", exists?)
    end

    test "a native build wins over a wrapper that comes first on the PATH" do
      exists? = &(&1 in ["C:/npm/claude.cmd", "C:/native/claude.exe"])

      assert {:ok, "C:/native/claude.exe"} =
               Prerequisites.find_claude("C:/npm;C:/native", exists?)
    end

    test "nothing on the PATH is missing, and quotes around a folder are not part of it" do
      assert :missing = Prerequisites.find_claude("C:/Windows;;", fn _path -> false end)

      assert {:ok, "C:/my tools/claude.exe"} =
               Prerequisites.find_claude("\"C:/my tools\"", &(&1 == "C:/my tools/claude.exe"))
    end
  end

  describe "probe/1" do
    defp runner(answers) do
      fn exe, args -> Map.get(answers, {Path.basename(exe), hd(args)}, :missing) end
    end

    defp probe(answers, extra \\ []) do
      Prerequisites.probe(
        Keyword.merge(
          [
            run: runner(answers),
            which: fn "git" -> "C:/Git/cmd/git.exe" end,
            bash: "C:/Git/bin/bash.exe",
            path: "C:/native",
            exists?: &(&1 == "C:/native/claude.exe")
          ],
          extra
        )
      )
    end

    defp all_good do
      %{
        {"git.exe", "--version"} => {:ok, "git version 2.47.1.windows.1"},
        {"git.exe", "lfs"} => {:ok, "git-lfs/3.6.1 (GitHub; windows amd64; go 1.23)"},
        {"bash.exe", "--version"} => {:ok, "GNU bash, version 5.2.37(1)-release"},
        {"claude.exe", "--version"} => {:ok, "2.1.100 (Claude Code)"}
      }
    end

    test "all four in order is four entries with no problem, in the order the note lists them" do
      entries = probe(all_good())

      assert Enum.map(entries, & &1["name"]) == ["git", "git lfs", "bash", "claude"]
      assert Enum.all?(entries, &(&1["problem"] == nil))
      refute Prerequisites.blocked?(entries)
    end

    test "a Git LFS below its minimum blocks the machine and the entry says so" do
      answers = Map.put(all_good(), {"git.exe", "lfs"}, {:ok, "git-lfs/3.1.4 (GitHub)"})
      entries = probe(answers)

      assert %{"version" => "3.1.4", "minimum" => "3.4", "problem" => "old"} =
               Enum.find(entries, &(&1["name"] == "git lfs"))

      assert Prerequisites.blocked?(entries)
    end

    test "a git that does not know lfs is a git lfs that is missing, not broken" do
      answers = Map.put(all_good(), {"git.exe", "lfs"}, {:error, "exited with status 1"})

      assert %{"problem" => "missing"} =
               answers |> probe() |> Enum.find(&(&1["name"] == "git lfs"))
    end

    test "no git is no git and no git lfs" do
      entries =
        Prerequisites.probe(
          run: runner(all_good()),
          which: fn "git" -> nil end,
          bash: "C:/Git/bin/bash.exe",
          path: "C:/native",
          exists?: &(&1 == "C:/native/claude.exe")
        )

      assert %{"problem" => "missing"} = Enum.find(entries, &(&1["name"] == "git"))
      assert %{"problem" => "missing"} = Enum.find(entries, &(&1["name"] == "git lfs"))
    end

    test "Claude Code found only as the npm wrapper has failed, and says to install the native build" do
      entries = probe(all_good(), exists?: &(&1 == "C:/native/claude.cmd"))

      assert %{"problem" => "failed", "detail" => detail} =
               Enum.find(entries, &(&1["name"] == "claude"))

      assert detail =~ "npm wrapper"
      assert detail =~ "native build"
    end

    test "a configured Claude Code that is the wrapper is refused as well" do
      entries = probe(all_good(), claude: "C:/npm/claude.cmd")

      assert %{"problem" => "failed"} = Enum.find(entries, &(&1["name"] == "claude"))
    end

    test "a tool that prints no version has failed" do
      answers = Map.put(all_good(), {"bash.exe", "--version"}, {:ok, "hello"})

      assert %{"problem" => "failed", "detail" => detail} =
               answers |> probe() |> Enum.find(&(&1["name"] == "bash"))

      assert detail =~ "no version"
    end
  end

  describe "describe/1" do
    test "says what is wrong with a tool in a line, and what is right in another" do
      assert Prerequisites.describe(%{
               "name" => "git lfs",
               "version" => "3.1.4",
               "minimum" => "3.4",
               "problem" => "old"
             }) == "git lfs old (3.1.4) (needs 3.4)"

      assert Prerequisites.describe(%{
               "name" => "git",
               "version" => "2.47.1",
               "minimum" => "2.47",
               "problem" => nil
             }) == "git 2.47.1 ok (needs 2.47)"
    end

    test "a tool with no minimum names none, and a failure carries its detail" do
      assert Prerequisites.describe(%{
               "name" => "x",
               "version" => "1.0",
               "minimum" => nil,
               "problem" => nil
             }) == "x 1.0 ok"

      assert Prerequisites.describe(%{
               "name" => "bash",
               "version" => nil,
               "minimum" => "5.2",
               "problem" => "failed",
               "detail" => "no version"
             }) == "bash failed (needs 5.2): no version"
    end
  end

  test "a Linux worker never probes: start/0 does nothing and report/0 is nil" do
    assert Prerequisites.start() == nil
    assert Prerequisites.report() == nil
  end
end
