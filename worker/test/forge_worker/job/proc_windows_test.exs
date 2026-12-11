defmodule ForgeWorker.Job.Proc.WindowsTest do
  @moduledoc """
  What a job's process is opened with on a Windows machine: `forge-job.exe run …`, never a shell
  (`docs/design/worker-windows.md` § The process tree and § What a job here can reach, criteria 13,
  15 to 17 of ticket 101).

  **`port_spec/2` is pure**, and is what is held here: the arguments the helper is given, the port's
  options, and above all the environment: the worker's own variables *unset* (so a job cannot read
  its token from its environment block), the user's profile otherwise inherited whole, and a
  project's secrets carried in the environment block and in no argument. Starting a real helper
  needs Windows: the self test (`ForgeWorker.SelfTest`) does it on the machine.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Proc
  alias ForgeWorker.Job.Proc.Windows

  @helper "C:/forge/forge-worker/forge-job.exe"

  setup do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    ForgeTest.Config.put(:forge_worker, :release_root, "C:/forge/forge-worker")
    :ok
  end

  defp command(overrides \\ %{}) do
    Map.merge(
      %{
        executable: "powershell.exe",
        args: ["-NoProfile", "-File", "C:\\forge\\work\\jobs\\j\\command.ps1", "one"],
        env: [{"FORGE_JOB", "C:/forge/work/jobs/j"}, {"FORGE_OUT", "C:/forge/work/jobs/j/out"}],
        cwd: "C:/forge/work/worktrees/w",
        log: "C:/forge/work/jobs/j/.forge/command.log"
      },
      overrides
    )
  end

  defp options(opts), do: Enum.filter(opts, &is_atom/1)

  defp env_of(opts), do: opts |> List.keyfind(:env, 0) |> elem(1)

  describe "a command" do
    test "is started by the helper, its output in one file and nothing on its stdin" do
      {exe, args, opts} = Windows.port_spec(command(), [])

      assert exe == @helper

      assert args ==
               [
                 "run",
                 "--stdout",
                 "C:\\forge\\work\\jobs\\j\\.forge\\command.log",
                 "--parent",
                 System.pid(),
                 "--",
                 "powershell.exe",
                 "-NoProfile",
                 "-File",
                 "C:\\forge\\work\\jobs\\j\\command.ps1",
                 "one"
               ]

      refute "--relay" in args
      refute "--stdin" in args
      assert Enum.sort(options(opts)) == Enum.sort([:binary, :exit_status, :hide])
      assert {:args, ^args} = List.keyfind(opts, :args, 0)
      assert {:cd, ~c"C:\\forge\\work\\worktrees\\w"} = List.keyfind(opts, :cd, 0)
      refute List.keyfind(opts, :line, 0)
    end

    test "an empty argument is the worker's own mistake and is raised, not left to be dropped" do
      assert_raise ArgumentError, ~r/empty argument/, fn ->
        Windows.port_spec(command(%{args: ["-File", ""]}), [])
      end
    end

    test "the helper is the one the owner names, when they name one" do
      ForgeTest.Config.put(:forge_worker, :system_env, %{
        "FORGE_JOB_EXE" => "D:/tools/forge-job.exe"
      })

      assert {"D:/tools/forge-job.exe", _args, _opts} = Windows.port_spec(command(), [])
    end

    test "the program is given as a Windows path" do
      {_exe, args, _opts} =
        Windows.port_spec(
          command(%{executable: "C:/forge/work/jobs/j/command.exe", args: []}),
          []
        )

      assert Enum.drop_while(args, &(&1 != "--")) == [
               "--",
               "C:\\forge\\work\\jobs\\j\\command.exe"
             ]
    end
  end

  describe "the core limit" do
    test "is given to the helper when the owner set one, and not otherwise" do
      {_exe, args, _opts} = Windows.port_spec(command(%{cores: 3}), [])
      assert Enum.take(args, 3) == ["run", "--cores", "3"]

      {_exe, args, _opts} = Windows.port_spec(command(), [])
      refute "--cores" in args
    end
  end

  describe "an agent" do
    @lines {:lines, 65_536, "C:/forge/work/jobs/j/.forge/stderr.log"}

    test "reads its prompt from a file, and its lines come through the port" do
      launch = command(%{output: @lines, stdin: {:file, "C:/forge/work/jobs/j/prompt.md"}})
      {_exe, args, opts} = Windows.port_spec(launch, [])

      assert args |> Enum.take_while(&(&1 != "--parent")) ==
               [
                 "run",
                 "--stderr",
                 "C:\\forge\\work\\jobs\\j\\.forge\\stderr.log",
                 "--stdin",
                 "C:\\forge\\work\\jobs\\j\\prompt.md"
               ]

      assert :eof in opts
      assert {:line, 65_536} in opts
      refute "--stdout" in args
    end

    test "a conversation keeps its stdin as a pipe the helper relays" do
      {_exe, args, opts} = Windows.port_spec(command(%{output: @lines, stdin: :pipe}), [])

      assert "--relay" in args
      refute "--stdin" in args
      assert {:line, 65_536} in opts
    end

    test "the pipe is the default" do
      {_exe, args, _opts} = Windows.port_spec(command(%{output: @lines}), [])
      assert "--relay" in args
    end
  end

  describe "the environment" do
    test "the worker's own variables are unset, and the user's are left alone" do
      names = ~w(PATH TEMP APPDATA NUGET_PACKAGES FORGE_WORKER_TOKEN FORGE_PLATFORM_URL
                 RELEASE_COOKIE RELEASE_NODE ERL_AFLAGS BINDIR ROOTDIR EMU PROGNAME forge_root)

      env = env_of(elem(Windows.port_spec(command(), names) |> Tuple.delete_at(0), 1))

      for gone <- ~w(FORGE_WORKER_TOKEN FORGE_PLATFORM_URL RELEASE_COOKIE RELEASE_NODE ERL_AFLAGS
                     BINDIR ROOTDIR EMU PROGNAME forge_root) do
        assert {String.to_charlist(gone), false} in env, gone
      end

      for kept <- ~w(PATH TEMP APPDATA NUGET_PACKAGES) do
        refute List.keyfind(env, String.to_charlist(kept), 0), kept
      end
    end

    test "what the job sets is set, and wins over a worker name it shares" do
      {_exe, _args, opts} =
        Windows.port_spec(command(), ["FORGE_JOB", "FORGE_OUT", "FORGE_WORKER_TOKEN"])

      env = env_of(opts)

      assert {~c"FORGE_JOB", ~c"C:/forge/work/jobs/j"} in env
      assert {~c"FORGE_OUT", ~c"C:/forge/work/jobs/j/out"} in env
      assert {~c"FORGE_WORKER_TOKEN", false} in env
    end

    test "a variable named in a different case is the same variable, and the job's wins" do
      launch = command(%{env: [{"Path", "C:/old"}, {"PATH", "C:/new"}]})
      {_exe, _args, opts} = Windows.port_spec(launch, [])

      assert env_of(opts) == [{~c"PATH", ~c"C:/new"}]
    end

    test "a credential that must be absent is unset in the user's environment" do
      launch = command(%{env: [{"ANTHROPIC_API_KEY", false}]})
      {_exe, _args, opts} = Windows.port_spec(launch, [])

      assert env_of(opts) == [{~c"ANTHROPIC_API_KEY", false}]
    end

    test "a project's secrets ride in the environment block, and in no argument" do
      launch = command(%{secret_env: [{"DB_PASSWORD", "s3cr3t-value"}, {"API_KEY", "k-9x"}]})
      {exe, args, opts} = Windows.port_spec(launch, ["FORGE_WORKER_TOKEN"])

      assert {~c"DB_PASSWORD", ~c"s3cr3t-value"} in env_of(opts)
      assert {~c"API_KEY", ~c"k-9x"} in env_of(opts)

      for secret <- ["s3cr3t-value", "k-9x"] do
        refute Enum.any?(args, &String.contains?(&1, secret))
        refute String.contains?(exe, secret)
      end
    end

    test "is sorted, so that the same launch is the same spec" do
      launch = command(%{env: [{"ZED", "1"}, {"ALPHA", "2"}], secret_env: [{"MID", "3"}]})
      {_exe, _args, opts} = Windows.port_spec(launch, [])

      assert env_of(opts) == [{~c"ALPHA", ~c"2"}, {~c"MID", ~c"3"}, {~c"ZED", ~c"1"}]
    end
  end

  describe "worker_name?/1" do
    test "is the worker's own: FORGE_*, RELEASE_*, ERL_* and what the release sets, in any case" do
      for name <-
            ~w(FORGE_WORKER_TOKEN forge_x RELEASE_COOKIE ERL_FLAGS erl_libs BINDIR ROOTDIR EMU PROGNAME) do
        assert Windows.worker_name?(name), name
      end

      for name <- ~w(PATH Path TEMP USERPROFILE FORGEX DOTNET_ROOT CLAUDE_CONFIG_DIR) do
        refute Windows.worker_name?(name), name
      end
    end
  end

  describe "the seam" do
    test "a Windows host starts jobs through the helper, any other through the shell" do
      assert Proc.impl() == Proc.Windows

      ForgeTest.Config.put(:forge_worker, :host_os, :linux)
      assert Proc.impl() == Proc.Port
    end
  end
end
