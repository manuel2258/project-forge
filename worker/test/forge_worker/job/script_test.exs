defmodule ForgeWorker.Job.ScriptTest do
  @moduledoc """
  How a command's script is started on Windows: by its extension, and by nothing else
  (`docs/design/worker-windows.md` § Scripts by extension, criteria 14 and 38 of ticket 101). On Linux
  the script is the executable, as it always was.

  Pure: `Script.launcher/5` takes the operating system and the bash as arguments.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Script

  @script "C:/forge/work/jobs/j1/command"
  @bash "C:/Program Files/Git/bin/bash.exe"

  defp launch(ext, run, args \\ ["a", "b"]),
    do: Script.launcher(:windows, @script <> ext, run, args, @bash)

  describe "on Windows" do
    test ".sh is run by the configured bash, with the script in the form bash reads" do
      assert launch(".sh", "tools/build.sh") ==
               {:ok, {@bash, ["C:/forge/work/jobs/j1/command.sh", "a", "b"]}}

      assert Script.launcher(:windows, "C:\\forge\\j\\command.sh", "x.sh", [], @bash) ==
               {:ok, {@bash, ["C:/forge/j/command.sh"]}}
    end

    test ".sh with no bash on the machine says how to get one" do
      assert {:error, reason} = Script.launcher(:windows, @script <> ".sh", "x.sh", [], nil)
      assert reason =~ "no bash was found"
      assert reason =~ "FORGE_BASH"
    end

    test ".ps1 is run by Windows PowerShell with the flags that keep it from asking anything" do
      assert launch(".ps1", "build-vb.ps1") ==
               {:ok,
                {"powershell.exe",
                 ~w(-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File) ++
                   ["C:\\forge\\work\\jobs\\j1\\command.ps1", "a", "b"]}}
    end

    test ".ps1 is run by the PowerShell that ships with the machine when its system root is known" do
      ForgeTest.Config.put(:forge_worker, :system_env, %{"SystemRoot" => "C:\\Windows"})

      assert {:ok, {powershell, _flags}} = launch(".ps1", "build.ps1")

      assert powershell == "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
    end

    test ".cmd and .bat are run by cmd, /d so that no AutoRun runs and /c so that it ends" do
      for ext <- [".cmd", ".bat"] do
        assert launch(ext, "build" <> ext) ==
                 {:ok,
                  {"cmd.exe", ["/d", "/c", "C:\\forge\\work\\jobs\\j1\\command" <> ext, "a", "b"]}}
      end
    end

    test ".cmd is run by the machine's own ComSpec when it names one" do
      ForgeTest.Config.put(:forge_worker, :system_env, %{"ComSpec" => "D:\\Win\\cmd.exe"})

      assert {:ok, {"D:\\Win\\cmd.exe", ["/d", "/c" | _rest]}} = launch(".cmd", "x.cmd")
    end

    test ".exe is the file itself" do
      assert launch(".exe", "tool.exe") ==
               {:ok, {"C:\\forge\\work\\jobs\\j1\\command.exe", ["a", "b"]}}
    end

    test "the extension is read in any case" do
      assert {:ok, {"powershell.exe", _flags}} = launch(".ps1", "Build.PS1")
      assert {:ok, {@bash, _args}} = launch(".sh", "RUN.SH")
    end

    test "any other extension, or none, ends the command with a reason that names it" do
      assert launch(".py", "run.py") ==
               {:error,
                "cannot start `run.py` on Windows: the extension `.py` is not one of .sh, .ps1, .cmd, .bat, .exe"}

      assert {:error, reason} = launch("", "Makefile")

      assert reason ==
               "cannot start `Makefile` on Windows: it has no extension, and it must be one of .sh, .ps1, .cmd, .bat, .exe"

      # The path is not the name a person reads, and an upper-case extension is shown as it is read.
      assert {:error, reason} = launch("", ".forge/commands/Run.PY")
      assert reason =~ "cannot start `Run.PY` on Windows: the extension `.py` is not one of"
    end
  end

  describe "a .cmd or .bat script's arguments" do
    test "holding one of cmd's metacharacters are refused, naming the argument" do
      for char <- ["\"", "%", "^", "&", "|", "<", ">", "!", "\n", "\r"] do
        arg = "x" <> char <> "y"
        assert Script.metacharacter?(arg), inspect(arg)

        assert {:error, reason} = launch(".cmd", "x.cmd", ["fine", arg])
        assert reason =~ "cannot pass #{inspect(arg)} to a .cmd or .bat script"
        assert reason =~ "metacharacters"
        assert {:error, _reason} = launch(".bat", "x.bat", [arg])
      end
    end

    test "an argument that holds none is passed as it is" do
      refute Script.metacharacter?("--configuration=Release C:\\x y\\z.sln")

      assert {:ok, _launch} =
               launch(".cmd", "x.cmd", ["--configuration=Release", "C:\\x y\\z.sln"])
    end

    test "are passed to .ps1, .sh and .exe as they are, whatever they hold" do
      arg = "a & b | c \"d\" %e% !f!"

      assert {:ok, {_exe, args}} = launch(".ps1", "x.ps1", [arg])
      assert List.last(args) == arg
      assert {:ok, {_exe, args}} = launch(".sh", "x.sh", [arg])
      assert List.last(args) == arg
      assert {:ok, {_exe, [^arg]}} = launch(".exe", "x.exe", [arg])
    end
  end

  describe "an empty argument" do
    test "is refused on Windows for every extension, because the command line drops it" do
      for {ext, run} <- [
            {".sh", "x.sh"},
            {".ps1", "x.ps1"},
            {".cmd", "x.cmd"},
            {".exe", "x.exe"}
          ] do
        assert {:error, reason} = launch(ext, run, ["a", "", "b"])
        assert reason =~ "empty argument to `#{run}`", ext
        assert reason =~ "shifted by one"
      end
    end

    test "is passed as it is on Linux, which keeps it" do
      assert Script.launcher(:linux, "/j/command", "x.py", ["a", "", "b"], nil) ==
               {:ok, {"/j/command", ["a", "", "b"]}}
    end
  end

  describe "on Linux" do
    test "the script is the executable and the arguments are the command's" do
      assert Script.launcher(:linux, "/j/command", "tools/build.py", ["a"], nil) ==
               {:ok, {"/j/command", ["a"]}}

      assert Script.launcher(:linux, "/j/command", nil, [], nil) == {:ok, {"/j/command", []}}
    end

    test "launcher/3 asks the host: Linux by default, the extension's rule on a Windows one" do
      assert Script.launcher("/j/command", "run.py", ["a"]) == {:ok, {"/j/command", ["a"]}}

      ForgeTest.Config.put(:forge_worker, :host_os, :windows)
      ForgeTest.Config.put(:forge_worker, :bash, @bash)

      assert {:error, "cannot start `run.py` on Windows: " <> _rest} =
               Script.launcher("C:/j/command", "run.py", ["a"])

      assert Script.launcher("C:/j/command.sh", "run.sh", ["a"]) ==
               {:ok, {@bash, ["C:/j/command.sh", "a"]}}
    end
  end

  describe "the file the script is written as" do
    test "is `command` on Linux, whatever the extension" do
      assert Script.file_name(:linux, "tools/build.ps1") == "command"
      assert Script.file_name(:linux, nil) == "command"
    end

    test "carries the extension on Windows, because Windows decides by the name" do
      assert Script.file_name(:windows, "tools/build-vb.ps1") == "command.ps1"
      assert Script.file_name(:windows, "x.CMD") == "command.cmd"
      assert Script.file_name(:windows, "x.exe") == "command.exe"
    end

    test "leaves an extension that cannot be started off, so that repository text is never a file name" do
      assert Script.file_name(:windows, "run.py") == "command"
      assert Script.file_name(:windows, "run.a:b") == "command"
      assert Script.file_name(:windows, "Makefile") == "command"
      assert Script.file_name(:windows, nil) == "command"
    end
  end

  describe "the script's bytes" do
    test "are its text, or what `script_base64` carries, which is how an .exe is not UTF-8" do
      assert Script.bytes(%{"script" => "echo hi\n"}) == "echo hi\n"

      exe = <<0x4D, 0x5A, 0x90, 0x00, 0xFF, 0xFE>>
      refute String.valid?(exe)
      assert Script.bytes(%{"script_base64" => Base.encode64(exe)}) == exe
      assert Script.bytes(%{"script" => nil, "script_base64" => Base.encode64(exe)}) == exe
    end

    test "script_base64 wins when both are present" do
      assert Script.bytes(%{"script" => "text", "script_base64" => Base.encode64("bytes")}) ==
               "bytes"
    end
  end
end
