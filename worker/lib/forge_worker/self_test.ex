defmodule ForgeWorker.SelfTest do
  @moduledoc """
  The self test of a worker (`docs/design/worker-windows.md` § The self test, criterion 23 of
  ticket 101): what a person runs on a Windows PC, with `selftest.cmd`, to see that the machine can
  do what the worker will ask of it, and after every manual update.

  **It needs no platform.** It starts nothing of the application, reaches no network, and prints no
  environment and no token, so its output can be pasted into a ticket as it is. `run/1` returns the
  text and the exit status; `main/0` prints one and halts with the other.

  One line per check, then a count:

  ```
  ok prerequisite git 2.47.1
  FAILED prerequisite git lfs 3.1.4: git lfs 3.1.4 is below 3.4
  ok start a .sh script
  3 checks, 1 failed
  ```

  The checks, in order:

    * **each prerequisite** (`ForgeWorker.Prerequisites`) and its version;
    * **a `.sh`, a `.ps1`, a `.cmd` and an `.exe` started** through the real
      `ForgeWorker.Job.Script` and the real process (`ForgeWorker.Job.Proc.impl/0`), the `.sh` writing
      to both its streams, and **a `.sh` started as a harness is** (stdout as lines, stderr in a file
      the helper opens), because Git's bash can write to a file only if it was opened for writing;
    * **a tree of programs closed**, at the end of the job and at a cancel: a script starts a program
      that outlives it and writes its process id, and `forge-job.exe alive` must then say it is gone;
    * **the core limit**: a program started under it sees no more processors than were asked for;
    * **a repository the test makes itself**, with a file named `Ärger/Übersicht.vb` with CRLF line
      endings and a file of Windows-1252 bytes, checked out by `ForgeWorker.Checkout` from a local
      path and copied by `ForgeWorker.Volume`, with every name and every byte compared.

  A check that cannot apply on this machine (the Windows ones, anywhere else) is not listed, so the
  count is of what was tried. **On Linux the checks that apply are the two `.sh` starts and the
  repository**, which is what the suite runs.
  """

  alias ForgeWorker.{Checkout, Config, Host, Prerequisites, Volume}
  alias ForgeWorker.Job.{Proc, Script}

  @typedoc "A check: a name, whether it is Windows-only, and the function that runs it."
  @type check :: %{
          name: String.t(),
          windows_only: boolean(),
          run: (-> :ok | {:error, String.t()})
        }

  @wait_ms 60_000
  @poll_ms 100
  @crlf_text "Option Explicit\r\nSub Main()\r\nEnd Sub\r\n"
  # "Müller" in Windows-1252: the ü is the one byte 0xFC, which is not valid UTF-8.
  @cp1252 <<"M", 0xFC, "ller\r\n">>

  @doc """
  Runs the checks that apply here, or `:checks` (a list of `check()`, for a test). The text and the
  exit status: 0 when none failed, 1 otherwise.
  """
  @spec run(keyword()) :: {String.t(), 0 | 1}
  def run(opts \\ []) do
    checks = Keyword.get_lazy(opts, :checks, &checks/0)
    results = Enum.map(checks, &result/1)
    failed = Enum.count(results, &match?({:failed, _line}, &1))

    lines = Enum.map(results, fn {_status, line} -> line end)
    summary = "#{length(results)} checks, #{failed} failed"

    {Enum.join(lines ++ [summary], "\n") <> "\n", if(failed == 0, do: 0, else: 1)}
  end

  @doc "Prints `run/0` and halts the VM with its status. What `selftest.cmd` calls."
  @spec main() :: no_return()
  def main do
    {text, status} = run()
    IO.write(text)
    System.halt(status)
  end

  @doc """
  Every check that applies on this machine. `:prerequisites` is what `Prerequisites.probe/1` found,
  for a test that must not start programs; the self test asks for itself.
  """
  @spec checks(keyword()) :: [check()]
  def checks(opts \\ []) do
    all =
      prerequisite_checks(opts) ++
        script_checks() ++ tree_checks() ++ [core_check(), repository_check()]

    Enum.filter(all, &(Host.windows?() or not &1.windows_only))
  end

  defp result(%{name: name, run: fun}) do
    case guarded(fun) do
      :ok -> {:ok, "ok #{name}"}
      {:error, why} -> {:failed, "FAILED #{name}: #{one_line(why)}"}
    end
  end

  # A check that raises, or exits, is a failed check and not a dead self test.
  defp guarded(fun) do
    fun.()
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp one_line(text) do
    text |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  # --- prerequisites -----------------------------------------------------------------------

  # Asked only on Windows, where there is something to ask: `Prerequisites.probe/1` starts programs.
  defp prerequisite_checks(opts) do
    if Host.windows?() do
      entries = Keyword.get_lazy(opts, :prerequisites, &Prerequisites.probe/0)
      Enum.map(entries, &prerequisite_check/1)
    else
      []
    end
  end

  defp prerequisite_check(entry) do
    %{
      name: "prerequisite #{entry["name"]}" <> version_text(entry),
      windows_only: true,
      run: fn ->
        case entry["problem"] do
          nil -> :ok
          _problem -> {:error, Prerequisites.describe(entry)}
        end
      end
    }
  end

  # Criterion 23: each prerequisite *and its version*, so the pasted output says which build it saw.
  defp version_text(%{"version" => version}) when is_binary(version) and version != "",
    do: " " <> version

  defp version_text(_entry), do: ""

  # --- scripts -----------------------------------------------------------------------------

  defp script_checks do
    [
      script_check(".sh", "echo ran-sh\necho err-sh >&2\n", windows_only: false, also: "err-sh"),
      harness_check(),
      script_check(".ps1", "Write-Output 'ran-ps1'\r\n"),
      script_check(".cmd", "@echo off\r\necho ran-cmd\r\n"),
      exe_check()
    ]
  end

  defp script_check(ext, body, opts \\ []) do
    %{
      name: "start a #{ext} script",
      windows_only: Keyword.get(opts, :windows_only, true),
      run: fn ->
        expect = ["ran-" <> String.trim_leading(ext, ".") | List.wrap(Keyword.get(opts, :also))]
        started(ext, body, expect)
      end
    }
  end

  # **The other way a program is started**, as a harness is: stdout as the port's lines, stderr in a
  # file the helper opens (`--stderr`), the prompt redirected in from a file. A bash of Git for
  # Windows writes to a file handle only if the handle was opened for writing and not for appending
  # alone, which is what a first real run found the `--stdout` file was not (0.32.0), so both files
  # are written to by the script and read back.
  defp harness_check do
    %{
      name: "start a .sh script as a harness does, stdout as lines and stderr in a file",
      windows_only: false,
      run: fn -> with_dir(&harness_run/1) end
    }
  end

  defp harness_run(dir) do
    script = Path.join(dir, "command.sh")
    File.write!(script, "echo ran-out\necho ran-err >&2\n")
    File.chmod!(script, 0o755)
    prompt = Path.join(dir, "prompt.txt")
    File.write!(prompt, "")
    stderr = Path.join(dir, "stderr.txt")

    case Script.launcher(Host.os(), script, "harness.sh", [], Config.bash()) do
      {:error, why} ->
        {:error, why}

      {:ok, {executable, arguments}} ->
        handle =
          start(dir, executable, arguments, Path.join(dir, "log.txt"), %{
            output: {:lines, 4096, stderr},
            stdin: {:file, prompt}
          })

        case collect_lines(handle, [], nil, false) do
          :timeout -> {:error, "did not end within #{div(@wait_ms, 1000)} s"}
          {0, lines} -> harness_verdict(lines, stderr)
          {status, _lines} -> {:error, "exited #{status}: #{tail(stderr)}"}
        end
    end
  end

  # The status and the end of the output come in either order (`ForgeWorker.Job.Proc`).
  defp collect_lines(_handle, lines, status, true) when status != nil,
    do: {status, Enum.reverse(lines)}

  defp collect_lines(handle, lines, status, eof?) do
    receive do
      {^handle, {:data, {_eol, line}}} -> collect_lines(handle, [line | lines], status, eof?)
      {^handle, :eof} -> collect_lines(handle, lines, status, true)
      {^handle, {:exit_status, code}} -> collect_lines(handle, lines, code, eof?)
    after
      @wait_ms ->
        Proc.impl().signal(handle, "KILL")
        :timeout
    end
  end

  # **Dropping the stderr half of this verdict is an equivalent mutant on every machine the suite
  # has**: a Linux shell always writes to the file it was given, so the check cannot fail there and
  # no test can tell it from the whole one. It exists for Windows, where the file was once opened so
  # that Git's bash could not write to it.
  defp harness_verdict(lines, stderr) do
    out = lines |> Enum.join("\n") |> String.trim()
    err = stderr |> File.read() |> elem(1) |> to_string() |> String.trim()

    cond do
      out != "ran-out" -> {:error, "stdout was #{inspect(String.slice(out, 0, 80))}, not ran-out"}
      err != "ran-err" -> {:error, "the stderr file held #{inspect(String.slice(err, 0, 80))}"}
      true -> :ok
    end
  end

  # System32's `hostname.exe`, copied in as `command.exe`: a program that is not text, started as
  # a command's `.exe` is, which prints the machine's name.
  defp exe_check do
    %{
      name: "start an .exe",
      windows_only: true,
      run: fn ->
        case find_executable("hostname.exe") do
          nil ->
            {:error, "hostname.exe was not found on the PATH"}

          exe ->
            with_dir(fn dir ->
              script = Path.join(dir, "command.exe")
              File.cp!(exe, script)
              ran(dir, script, "command.exe", [], fn log -> String.trim(log) != "" end)
            end)
        end
      end
    }
  end

  defp started(ext, body, expect) do
    with_dir(fn dir ->
      script = Path.join(dir, "command" <> ext)
      File.write!(script, body)
      File.chmod!(script, 0o755)
      ran(dir, script, "check" <> ext, [], fn log -> Enum.all?(expect, &(log =~ &1)) end)
    end)
  end

  # Starts `script` as a command is started, waits for its status and checks its log.
  defp ran(dir, script, run, args, good?) do
    case Script.launcher(Host.os(), script, run, args, Config.bash()) do
      {:error, why} ->
        {:error, why}

      {:ok, {executable, arguments}} ->
        log = Path.join(dir, "log.txt")

        case wait_status(start(dir, executable, arguments, log)) do
          {:ok, 0} -> logged(log, good?)
          {:ok, status} -> {:error, "exited #{status}: #{tail(log)}"}
          :timeout -> {:error, "did not end within #{div(@wait_ms, 1000)} s"}
        end
    end
  end

  defp logged(log, good?) do
    text = File.read!(log)

    if good?.(text),
      do: :ok,
      else: {:error, "it ran and wrote #{inspect(String.slice(text, 0, 80))}"}
  end

  defp tail(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.slice(-200, 200) |> one_line()
      {:error, _reason} -> "no log"
    end
  end

  defp start(dir, executable, args, log, extra \\ %{}) do
    launch =
      Map.merge(
        %{
          executable: executable,
          args: args,
          env: env(),
          cwd: dir,
          log: log
        },
        extra
      )

    Proc.impl().start(launch)
  end

  # Linux's process runs under `env -i`, so it is given the PATH; Windows's inherits the user's,
  # which handing it again changes nothing about. Read through `Config.system_env/1` so that a test
  # says what the PATH is for its own processes.
  defp env, do: [{"PATH", Config.system_env("PATH") || System.get_env("PATH") || ""}]

  # The program `name` on that PATH, as `System.find_executable/1` finds it (and honouring the same
  # test overlay).
  defp find_executable(name) do
    case Config.system_env("PATH") do
      nil ->
        System.find_executable(name)

      path ->
        case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
          false -> nil
          found -> List.to_string(found)
        end
    end
  end

  defp wait_status(handle) do
    receive do
      {^handle, {:exit_status, status}} -> {:ok, status}
    after
      @wait_ms ->
        Proc.impl().signal(handle, "KILL")
        :timeout
    end
  end

  # --- a tree of programs ------------------------------------------------------------------

  defp tree_checks do
    [
      %{name: "close the tree when a job ends", windows_only: true, run: fn -> tree(:ends) end},
      %{
        name: "close the tree when a job is cancelled",
        windows_only: true,
        run: fn -> tree(:cancel) end
      }
    ]
  end

  # A script starts a program that outlives it, and writes that program's process id; once the job
  # has ended (or been cancelled) the program must be gone. The program is `ping.exe` for five
  # minutes, hidden, which is in the job's tree as any program the job starts is.
  defp tree(mode) do
    with_dir(fn dir ->
      pid_file = Path.join(dir, "pid.txt")
      script = Path.join(dir, "command.ps1")
      File.write!(script, tree_script(pid_file, mode))

      {:ok, {executable, args}} =
        Script.launcher(Host.os(), script, "tree.ps1", [], Config.bash())

      handle = start(dir, executable, args, Path.join(dir, "log.txt"))
      tree_outcome(handle, pid_file, mode)
    end)
  end

  defp tree_script(pid_file, mode) do
    sleep = if mode == :ends, do: "", else: "Start-Sleep -Seconds 300\r\n"

    "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','300','127.0.0.1'\r\n" <>
      "$p.Id | Out-File -Encoding ascii -NoNewline '#{pid_file}'\r\n" <> sleep
  end

  defp tree_outcome(handle, pid_file, mode) do
    with {:ok, pid} <- wait_for_pid(pid_file) do
      if mode == :cancel, do: Proc.impl().signal(handle, "KILL")

      case wait_status(handle) do
        :timeout -> {:error, "the job did not end"}
        {:ok, _status} -> wait_gone(pid)
      end
    end
  end

  defp wait_for_pid(pid_file) do
    poll(@wait_ms, "the script did not write its program's process id", fn ->
      with {:ok, text} <- File.read(pid_file),
           {pid, ""} <- Integer.parse(String.trim(text)) do
        {:ok, pid}
      else
        _not_yet -> :wait
      end
    end)
  end

  defp wait_gone(pid) do
    gone = fn -> if alive?(pid), do: :wait, else: {:ok, :gone} end

    case poll(15_000, "program #{pid} was still running after its job ended", gone) do
      {:ok, :gone} -> :ok
      {:error, _why} = error -> error
    end
  end

  defp alive?(pid) do
    case System.cmd(Host.job_exe(), ["alive", Integer.to_string(pid)], stderr_to_stdout: true) do
      {output, 0} -> String.trim(output) == "alive"
      {_output, _status} -> false
    end
  end

  defp poll(left, why, _fun) when left <= 0, do: {:error, why}

  defp poll(left, why, fun) do
    case fun.() do
      :wait ->
        Process.sleep(@poll_ms)
        poll(left - @poll_ms, why, fun)

      done ->
        done
    end
  end

  # --- the core limit ----------------------------------------------------------------------

  defp core_check do
    %{
      name: "core limit",
      windows_only: true,
      run: fn ->
        n = core_count()

        with_dir(fn dir ->
          log = Path.join(dir, "log.txt")
          handle = start(dir, Host.job_exe(), ["mask"], log, %{cores: n})

          case wait_status(handle) do
            {:ok, 0} -> mask_result(File.read!(log), n)
            {:ok, status} -> {:error, "forge-job mask exited #{status}"}
            :timeout -> {:error, "forge-job mask did not end"}
          end
        end)
      end
    }
  end

  # The owner's limit when they set one, else one core: the check is that a limit holds.
  defp core_count do
    case Config.core_limit() do
      {:ok, n} -> n
      _unset_or_unusable -> 1
    end
  end

  defp mask_result(output, n) do
    case String.split(String.trim(output)) do
      [_mask, bits] ->
        if bits == Integer.to_string(n),
          do: :ok,
          else: {:error, "a program under a limit of #{n} saw #{bits} processors"}

      _other ->
        {:error, "forge-job mask said #{inspect(String.slice(output, 0, 80))}"}
    end
  end

  # --- a repository ------------------------------------------------------------------------

  defp repository_check do
    %{
      name: "check out and copy a repository with umlauts, CRLF and Windows-1252",
      windows_only: false,
      run: &repository/0
    }
  end

  defp repository do
    with_dir(fn dir ->
      origin = Path.join(dir, "origin")
      checkout = Path.join(dir, "checkout")
      copy = Path.join(dir, "copy")
      files = %{"Ärger/Übersicht.vb" => @crlf_text, "Windows1252.txt" => @cp1252}

      with :ok <- make_origin(origin, files),
           :ok <- Checkout.ensure(dir: checkout, url: origin, branch: "main", as: &{&1, &2}),
           :ok <- Volume.impl().snapshot(checkout, copy),
           nil <- compare(files, checkout, "the checkout"),
           nil <- compare(files, copy, "the copy") do
        :ok
      else
        why when is_binary(why) -> {:error, why}
        {:error, why} when is_binary(why) -> {:error, why}
        {:error, why} -> {:error, inspect(why)}
      end
    end)
  end

  defp make_origin(origin, files) do
    File.mkdir_p!(origin)

    for {name, bytes} <- files do
      path = Path.join(origin, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end

    steps = [
      ["init", "--quiet", "--initial-branch", "main"],
      ["config", "user.name", "forge"],
      ["config", "user.email", "forge@localhost"],
      ["config", "core.autocrlf", "false"],
      ["config", "core.quotepath", "false"],
      ["add", "--all"],
      ["commit", "--quiet", "--message", "self test"]
    ]

    Enum.reduce_while(steps, :ok, fn args, :ok ->
      case System.cmd("git", args, cd: origin, stderr_to_stdout: true) do
        {_out, 0} -> {:cont, :ok}
        {out, status} -> {:halt, {:error, "git #{hd(args)} exited #{status}: #{one_line(out)}"}}
      end
    end)
  end

  # Every expected name present, spelt as it was, with the bytes it was written with (by sha256): a
  # file is read by its expected name, so a name that came through changed is reported as missing.
  # A file beside them that nobody expected is not looked for. `nil` when it is all so.
  defp compare(files, root, what) do
    Enum.find_value(files, fn {name, bytes} ->
      case File.read(Path.join(root, name)) do
        {:ok, ^bytes} -> nil
        {:ok, other} -> "#{name} in #{what} has sha256 #{sha(other)}, not #{sha(bytes)}"
        {:error, reason} -> "#{name} is not in #{what} (#{reason})"
      end
    end)
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp with_dir(fun) do
    dir = Path.join(System.tmp_dir!(), "forge-selftest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end
end
