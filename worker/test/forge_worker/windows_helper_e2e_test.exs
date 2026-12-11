defmodule ForgeWorker.WindowsHelperE2ETest do
  @moduledoc """
  What a Windows worker asks of `forge-job.exe` and of the tools it finds, run against programs of
  this machine that answer as those do (`docs/design/worker-windows.md`): the helper's `stats`,
  `affinity` and `run`, `git`, `bash` and `claude` printing their versions, and the real `git` asked
  where its bash is. The host is set to Windows for the test's own processes (`ForgeTest.Config`),
  so the Windows branches are the ones taken; the helper is a shell script written here that does
  what the C helper does for the arguments the worker passes (it reads `run`'s options up to `--`
  and runs the rest). **It is not `forge-job.exe` and says nothing of it**: the real helper has
  never run on Windows (`worker-windows.md` § Not verified here), and what these tests hold is the
  worker's side of the conversation.

  **Why end to end.** Each of these starts a program and reads what it printed or exited with — a
  Task around `System.cmd` for a tool's version, a port for a job, the real `git` for its exec path
  — which the lower tiers may not do, and a stand-in for the call would answer for what the worker
  believes it asks.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.{Config, Cores, Prerequisites, Stats}
  alias ForgeWorker.Job.Proc.Windows

  @helper """
  #!/bin/sh
  case "$1" in
    stats) echo "100 1000 500 8000000 2000000 50000000 20000000" ;;
    affinity) exit 0 ;;
    run)
      shift
      out=""
      while [ "$1" != "--" ]; do
        case "$1" in
          --stdout) out="$2"; shift 2 ;;
          --stderr|--stdin|--parent|--cores) shift 2 ;;
          *) shift ;;
        esac
      done
      shift
      if [ -n "$out" ]; then exec "$@" > "$out" 2>&1; fi
      exec "$@" ;;
    *) exit 2 ;;
  esac
  """

  @refusing "#!/bin/sh\necho denied\nexit 3\n"

  setup do
    {:ok, dir: ForgeTest.Case.tmp_dir()}
  end

  # The host is Windows for the tests that ask for it. A job's process is not one of them: with the
  # host set, every path is given in backslashes (`Host.native_path/1`), which this machine's
  # programs cannot read.
  defp windows, do: ForgeTest.Config.put(:forge_worker, :host_os, :windows)

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp helper(dir, body \\ @helper) do
    path = script(dir, "forge-job", body)
    ForgeTest.Config.put(:forge_worker, :system_env, %{"FORGE_JOB_EXE" => path})
    path
  end

  describe "the helper's stats" do
    test "a sample is the figures of its line, and the CPU from the second one", %{dir: dir} do
      windows()
      helper(dir)

      assert {first, {1400, 1500}} = Stats.sample(dir, nil)

      assert %{
               "memory_total" => 8_000_000,
               "memory_used" => 6_000_000,
               "disk_total" => 50_000_000,
               "disk_used" => 30_000_000
             } = first

      refute Map.has_key?(first, "cpu")

      assert {%{"cpu" => cpu}, _sample} = Stats.sample(dir, {1000, 1000})
      assert cpu > 0

      assert Stats.disk(dir) == %{"disk_total" => 50_000_000, "disk_used" => 30_000_000}
      assert Stats.windows_memory_total() == 8_000_000
    end

    test "a helper that fails or is not there is no figures, and no memory", %{dir: dir} do
      windows()

      for exe <- [script(dir, "refusing", @refusing), Path.join(dir, "not-there")] do
        ForgeTest.Config.put(:forge_worker, :system_env, %{"FORGE_JOB_EXE" => exe})

        assert Stats.sample(dir, nil) == {%{}, nil}
        assert Stats.disk(dir) == %{}
        assert Stats.windows_memory_total() == 0
      end
    end
  end

  describe "the disk report" do
    test "has no nix_store kind on Windows, which has no store, and is not zero for it",
         %{dir: dir} do
      windows()
      helper(dir)
      File.mkdir_p!(Path.join([dir, "jobs", "j1"]))
      File.write!(Path.join([dir, "jobs", "j1", "a.txt"]), "abc")

      assert %{"kinds" => kinds} = ForgeWorker.Disk.measure(dir, %{})

      refute Map.has_key?(kinds, "nix_store")
      assert %{"jobs" => 3, "volumes" => 0, "seeds" => 0} = kinds
      assert Map.has_key?(kinds, "rest")
    end
  end

  describe "the core limit" do
    setup do
      windows()
      ForgeTest.Config.put(:forge_worker, :cores, 2)
      :ok
    end

    test "is set when the helper says it is", %{dir: dir} do
      helper(dir)

      assert [%{"name" => "core limit", "version" => "2", "problem" => nil}] =
               Cores.apply(logical: 8)
    end

    test "a helper that refuses is a failed limit with its words", %{dir: dir} do
      helper(dir, @refusing)

      assert [%{"problem" => "failed", "detail" => detail}] = Cores.apply(logical: 8)
      assert detail == "forge-job affinity exited 3: denied"
    end

    test "a helper that is not there is a failed limit", %{dir: dir} do
      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "FORGE_JOB_EXE" => Path.join(dir, "not-there")
      })

      assert [%{"problem" => "failed", "detail" => detail}] = Cores.apply(logical: 8)
      assert detail =~ "could not be started"
    end
  end

  describe "the tools" do
    setup do
      windows()
      :ok
    end

    defp tools(dir) do
      git =
        script(dir, "git", """
        #!/bin/sh
        case "$1" in
          --version) echo "git version 2.47.1.windows.1" ;;
          lfs) echo "git-lfs/3.6.1 (GitHub; windows amd64; go 1.23)" ;;
        esac
        """)

      bash = script(dir, "bash", "#!/bin/sh\necho 'GNU bash, version 5.2.37(1)-release'\n")
      claude = script(dir, "claude", "#!/bin/sh\necho '2.1.100 (Claude Code)'\n")
      %{git: git, bash: bash, claude: claude}
    end

    defp entry(entries, name), do: Enum.find(entries, &(&1["name"] == name))

    test "each is asked for its version, in a program of its own", %{dir: dir} do
      t = tools(dir)

      entries =
        Prerequisites.probe(which: fn "git" -> t.git end, bash: t.bash, claude: t.claude)

      assert %{"version" => "2.47.1", "problem" => nil} = entry(entries, "git")
      assert %{"version" => "3.6.1", "problem" => nil} = entry(entries, "git lfs")
      assert %{"version" => "5.2.37", "problem" => nil} = entry(entries, "bash")
      assert %{"version" => "2.1.100", "problem" => nil} = entry(entries, "claude")
    end

    test "a tool that is not there is missing and one that exits badly has failed", %{dir: dir} do
      t = tools(dir)
      broken = script(dir, "broken-bash", "#!/bin/sh\nexit 1\n")

      entries =
        Prerequisites.probe(
          which: fn "git" -> t.git end,
          bash: broken,
          claude: Path.join(dir, "no-claude.exe")
        )

      assert %{"problem" => "failed", "detail" => "exited with status 1"} =
               entry(entries, "bash")

      assert %{"problem" => "missing"} = entry(entries, "claude")
    end

    test "start/0 probes, remembers what it found and report/0 says it", %{dir: dir} do
      t = tools(dir)
      ForgeTest.Config.put(:forge_worker, :bash, t.bash)
      ForgeTest.Config.put(:forge_worker, :harness_opts, executable: t.claude)

      assert Prerequisites.report() == nil
      entries = Prerequisites.start()

      assert %{"version" => "5.2.37", "problem" => nil} = entry(entries, "bash")
      assert %{"version" => "2.1.100", "problem" => nil} = entry(entries, "claude")
      assert Prerequisites.report() == entries
    end

    test "bash is the one that came with the machine's git, found by asking it" do
      {exec_path, 0} = System.cmd("git", ["--exec-path"])
      ForgeTest.Config.put(:forge_worker, :system_env, %{})

      found = Config.bash()
      assert found == Config.bash_in_git_root(exec_path)
      # Asked once: the second answer is the remembered one.
      assert Config.remembered(:bash, :unknown) == found
      assert Config.bash() == found
    end
  end

  describe "a job's process through the helper" do
    defp launch(dir, overrides) do
      Map.merge(
        %{
          executable: System.find_executable("sh"),
          args: ["-c", "echo hi; echo $FORGE_X"],
          env: [{"FORGE_X", "from the job"}],
          cwd: dir,
          log: Path.join(dir, "command.log")
        },
        overrides
      )
    end

    test "a command runs, with the job's variables, and its log is the helper's file", %{dir: dir} do
      helper(dir)

      port = Windows.start(launch(dir, %{}))

      assert_receive {^port, {:exit_status, 0}}
      assert File.read!(Path.join(dir, "command.log")) == "hi\nfrom the job\n"
    end

    test "the owner's core limit is passed to the helper, and the job still runs", %{dir: dir} do
      helper(dir)
      ForgeTest.Config.put(:forge_worker, :cores, 2)

      port = Windows.start(launch(dir, %{}))

      assert_receive {^port, {:exit_status, 0}}
    end

    test "a harness's lines come back as lines, and what is written goes in", %{dir: dir} do
      helper(dir)

      lines = {:lines, 1000, Path.join(dir, "stderr.log")}

      port =
        Windows.start(
          launch(dir, %{executable: System.find_executable("cat"), args: [], output: lines})
        )

      assert Windows.write(port, "hello\n") == :ok
      assert_receive {^port, {:data, {:eol, "hello"}}}

      assert Windows.close_input(port) == :ok
      assert_receive {^port, {:data, {:eol, "__FORGE_CLOSE__"}}}

      Port.close(port)
      # Nothing is left to signal once the port is closed.
      assert Windows.signal(port, "KILL") == :ok
    end
  end

  describe "the self test on a machine that can start nothing" do
    test "every check that needs a program fails with a line of its own, and the status says so",
         %{dir: dir} do
      windows()

      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "FORGE_JOB_EXE" => Path.join(dir, "not-there")
      })

      assert {text, 1} = ForgeWorker.SelfTest.run()

      for name <- [
            "start a .ps1 script",
            "start a .cmd script",
            "start an .exe",
            "close the tree when a job ends",
            "close the tree when a job is cancelled",
            "core limit"
          ] do
        assert text =~ "FAILED #{name}: ", name
      end

      assert text =~ ~r/(ok|FAILED) prerequisite git/
      assert text =~ ~r/\d+ checks, \d+ failed\n\z/
    end
  end

  describe "the self test on a machine whose Windows programs answer" do
    # `powershell.exe`, `cmd.exe`, `hostname.exe` and the helper's `alive` and `mask`, as shell
    # scripts on a PATH of their own: the script a check writes is read by the stand-in, which does
    # what the check says Windows does (a program started by the script is gone when the job ends).
    @powershell """
    #!/bin/sh
    for a; do f=$a; done
    f=$(printf '%s' "$f" | tr '\\\\' '/')
    if grep -q Start-Process "$f"; then
      pidfile=$(sed -n "s/.*Out-File -Encoding ascii -NoNewline '\\(.*\\)'.*/\\1/p" "$f")
      sleep 300 &
      child=$!
      printf %s "$child" > "$pidfile"
      if grep -q Start-Sleep "$f"; then wait; else kill "$child" 2>/dev/null; fi
    else
      sed -n "s/.*Write-Output '\\(.*\\)'.*/\\1/p" "$f"
    fi
    """

    @job_exe """
    #!/bin/sh
    case "$1" in
      alive)
        state=$(cut -d' ' -f3 "/proc/$2/stat" 2>/dev/null)
        case "$state" in ""|Z) echo dead ;; *) echo alive ;; esac ;;
      mask) echo "0x1 1" ;;
    esac
    """

    test "each check is run to its end and says ok", %{dir: dir} do
      windows()
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      script(bin, "powershell.exe", @powershell)
      script(bin, "cmd.exe", "#!/bin/sh\necho ran-cmd\n")
      script(bin, "hostname.exe", "#!/bin/sh\necho a-machine\n")
      job_exe = script(bin, "forge-job", @job_exe)

      ForgeTest.Config.put(:forge_worker, :proc, ForgeWorker.Job.Proc.Port)
      ForgeTest.Config.put(:forge_worker, :bash, System.find_executable("bash"))

      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "PATH" => bin <> ":" <> System.get_env("PATH"),
        "ComSpec" => Path.join(bin, "cmd.exe"),
        "FORGE_JOB_EXE" => job_exe
      })

      entries = [%{"name" => "git", "version" => "2.47.1", "minimum" => "2.47", "problem" => nil}]
      checks = ForgeWorker.SelfTest.checks(prerequisites: entries)
      assert {text, status} = ForgeWorker.SelfTest.run(checks: checks)

      assert text =~ "ok prerequisite git 2.47.1\n"

      for name <- [
            "start a .sh script",
            "start a .sh script as a harness does, stdout as lines and stderr in a file",
            "start a .ps1 script",
            "start a .cmd script",
            "close the tree when a job ends",
            "close the tree when a job is cancelled",
            "core limit"
          ] do
        assert text =~ "ok #{name}\n", "#{name}\n#{text}"
      end

      # `.exe` is given to the process as a Windows path, which this machine cannot start.
      assert text =~ ~r/(ok|FAILED) start an \.exe/
      assert status in [0, 1]
    end
  end

  describe "the self test on a machine whose programs answer wrongly" do
    # The same stand-ins as above, each replaceable, so that every way a check can fail is read:
    # the status, the words, the helper's `mask` and a machine without bash.
    defp wrong_machine(dir, programs) do
      windows()
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      script(bin, "powershell.exe", Map.get(programs, :powershell, @powershell))
      script(bin, "cmd.exe", Map.get(programs, :cmd, "#!/bin/sh\necho ran-cmd\n"))
      script(bin, "hostname.exe", "#!/bin/sh\necho a-machine\n")
      job_exe = script(bin, "forge-job", Map.get(programs, :job_exe, @job_exe))

      ForgeTest.Config.put(:forge_worker, :proc, ForgeWorker.Job.Proc.Port)

      ForgeTest.Config.put(
        :forge_worker,
        :bash,
        Map.get(programs, :bash, System.find_executable("bash"))
      )

      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "PATH" => bin <> ":" <> System.get_env("PATH"),
        "ComSpec" => Path.join(bin, "cmd.exe"),
        "FORGE_JOB_EXE" => job_exe
      })

      {text, 1} = ForgeWorker.SelfTest.run(checks: ForgeWorker.SelfTest.checks(prerequisites: []))
      text
    end

    test "a script that exits badly says its status and what it wrote", %{dir: dir} do
      # Refuses the `.ps1` check's script only: the tree checks' scripts still run as they do above.
      refusing =
        String.replace(
          @powershell,
          "#!/bin/sh\n",
          "#!/bin/sh\nfor a; do f=$a; done\nf=$(printf '%s' \"$f\" | tr '\\\\' '/')\n" <>
            "grep -q Start-Process \"$f\" || { echo denied; exit 3; }\n",
          global: false
        )

      text = wrong_machine(dir, %{powershell: refusing})

      assert text =~ "FAILED start a .ps1 script: exited 3: denied\n"
    end

    test "a script that runs and writes something else says what it wrote", %{dir: dir} do
      text = wrong_machine(dir, %{cmd: "#!/bin/sh\necho something-else\n"})

      assert text =~ ~s(FAILED start a .cmd script: it ran and wrote "something-else\\n"\n)
    end

    test "a limit that a program does not see is a failed check, as is a helper that says nothing sensible",
         %{dir: dir} do
      ForgeTest.Config.put(:forge_worker, :cores, 2)

      text = wrong_machine(dir, %{})
      assert text =~ "FAILED core limit: a program under a limit of 2 saw 1 processors\n"

      text = wrong_machine(dir, %{job_exe: @job_exe |> String.replace("0x1 1", "garbage")})
      assert text =~ ~s(FAILED core limit: forge-job mask said "garbage\\n"\n)

      text =
        wrong_machine(dir, %{job_exe: @job_exe |> String.replace("echo \"0x1 1\"", "exit 1")})

      assert text =~ "FAILED core limit: forge-job mask exited 1\n"
    end

    test "a machine with no bash fails its .sh check with the advice", %{dir: dir} do
      ForgeWorker.Config.remember(:bash, nil)

      text = wrong_machine(dir, %{bash: nil})

      assert text =~ "FAILED start a .sh script: cannot start a .sh script: no bash was found"
    end
  end
end
