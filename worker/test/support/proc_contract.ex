defmodule ForgeWorker.Job.ProcContract do
  @moduledoc """
  The contract of `ForgeWorker.Job.Proc`: **one suite that runs against both implementations**
  (`docs/design/testing.md` § Seams). `ForgeWorker.Job.ProcMemoryContractTest` `use`s it in the unit
  tier over `Proc.Memory`, `ForgeWorker.Job.ProcPortContractTest` in the end-to-end tier over a real
  `sh` and a real port. Every program is one of `ForgeWorker.Programs`, written once and run both
  ways, so a test that finds the two different has found a defect in one of them.

  What it holds them to: output in order, to the log, appended to what was there; the status, and
  the status after the output; the environment is the plain one and nothing the worker itself held
  (`:spawn_env`); a secret with a quote, a newline, a `$` and a backslash arrives byte for byte; the
  working directory; each argument as one argument; TERM ends a program that waits, with 143, and
  KILL one that will not end, with 137.

  **A harness run** (`output: {:lines, max, stderr}`) is held to its own half: each line of stdout as
  `{handle, {:data, {:eol, line}}}` in order, the unterminated end of it as `:noeol`, a line longer
  than the limit in `:noeol` chunks and then its end as `:eol`, `{handle, :eof}` and the status both
  coming, in either order (a port gives no order between the pipe closing and the process ending,
  and the runner needs only both), stderr in the file it was given and not among the lines, whether
  stdin is a prompt file or a pipe, the prompt file as stdin, and a pipe that is written to and
  closed. Writing to, or closing the input of, a handle that is closed is
  `{:error, :closed}`: a port after its owner has closed it, an in-memory program once it has ended. **A real
  port whose program has ended and that is still open is not held to it**: it takes the write and exits with
  `:epipe` (`Proc.write/2`'s doc).

  The using module says `real: true` for the one that starts programs, which are then given a `PATH`
  (an `env -i` process has none, and `mkdir` is not a builtin).
  """

  defmacro __using__(opts) do
    impl = Keyword.fetch!(opts, :impl)
    real? = Keyword.get(opts, :real, false)

    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias ForgeWorker.Job.Exec
      alias ForgeWorker.Programs

      defp launch(steps, opts \\ []) do
        dir = ForgeTest.Case.tmp_dir()
        script = Path.join(dir, "script-#{System.unique_integer([:positive])}")
        File.write!(script, Programs.script(steps))
        File.chmod!(script, 0o755)
        cwd = Path.join(dir, "cwd")
        File.mkdir_p!(cwd)
        log = Path.join(dir, "log")

        path_env = if unquote(real?), do: [{"PATH", System.get_env("PATH")}], else: []

        %{
          executable: script,
          args: Keyword.get(opts, :args, []),
          env: Keyword.get(opts, :env, []) ++ path_env,
          cwd: cwd,
          log: log,
          secrets_file: Keyword.get(opts, :secrets_file),
          dir: dir
        }
      end

      defp start(launch), do: unquote(impl).start(Map.delete(launch, :dir))

      defp finish(handle) do
        assert_receive {^handle, {:exit_status, status}}, 20_000
        status
      end

      defp run(steps, opts \\ []) do
        launch = launch(steps, opts)
        status = launch |> start() |> finish()
        {status, launch}
      end

      defp log_of(launch), do: File.read!(launch.log)

      test "the output goes to the log in order, and the status comes after it" do
        {status, launch} =
          run([{:echo, "one"}, {:echo_n, "two"}, {:stderr, "three"}, {:exit, 3}])

        assert status == 3
        assert log_of(launch) == "one\ntwothree\n"
      end

      test "a program that says nothing ends with 0 and leaves the log as it was" do
        launch = launch([])
        File.write!(launch.log, "head\n")

        assert launch |> start() |> finish() == 0
        assert log_of(launch) == "head\n"
      end

      test "the output is appended to what the log held" do
        launch = launch([{:echo, "from the script"}])
        File.write!(launch.log, "the line the worker wrote first\n")

        assert launch |> start() |> finish() == 0
        assert log_of(launch) == "the line the worker wrote first\nfrom the script\n"
      end

      test "the program sees the environment it was given, and nothing the worker held" do
        ForgeTest.Config.put(:forge_worker, :spawn_env, [{"FORGE_PROC_HELD", "held"}])

        {0, launch} =
          run([{:echo, "x=$FORGE_PROC_X home=$HOME held=[$FORGE_PROC_HELD]"}],
            env: [{"FORGE_PROC_X", "given"}, {"HOME", "/the/home"}]
          )

        assert log_of(launch) == "x=given home=/the/home held=[]\n"
      end

      test "a secret reaches it byte for byte, and only through the file" do
        value = "it's a \"quote\", a $dollar, a back\\slash\nand a second line"
        dir = ForgeTest.Case.tmp_dir()
        job_dir = Path.join(dir, "job")
        File.mkdir_p!(job_dir)
        file = Exec.write_secrets(job_dir, [{"FORGE_PROC_SECRET", value}, {"OTHER", "o"}])

        {0, launch} =
          run([{:write_env, "out/secret", "FORGE_PROC_SECRET"}, {:echo, "other=$OTHER"}],
            secrets_file: file
          )

        assert File.read!(Path.join(launch.cwd, "out/secret")) == value
        assert log_of(launch) == "other=o\n"
      end

      test "it starts in its working directory, which it may write in" do
        {0, launch} = run([{:write, "witness", "here"}])
        assert File.read!(Path.join(launch.cwd, "witness")) == "here"
      end

      test "each argument is one argument, whatever is in it" do
        {0, launch} = run([:echo_args], args: ["plain", "two words", "it's", "$HOME", ""])
        assert log_of(launch) == "plain\ntwo words\nit's\n$HOME\n\n"
      end

      test "TERM ends a program that waits, with the status a signal gives" do
        launch = launch([:wait])
        handle = start(launch)
        unquote(impl).signal(handle, "TERM")
        assert finish(handle) == 143
      end

      # -- a harness run: stdout as lines, stderr in a file, stdin a file or a pipe ---------------

      defp lines_launch(steps, opts) do
        launch = launch(steps, opts)
        stderr = Path.join(launch.dir, "stderr")

        launch
        |> Map.put(:output, {:lines, Keyword.get(opts, :max, 1024), stderr})
        |> Map.put(:stdin, Keyword.get(opts, :stdin, :pipe))
        |> Map.put(:stderr, stderr)
      end

      # Everything the program sent but its status, once both its end of output and its status
      # have come: a port says the status as the process ends and the end of its output as the pipe
      # closes, in either order, and what the starter needs of them is that both come.
      defp heard(handle, acc \\ [], status \\ nil) do
        done? = status != nil and :eof in acc

        if done? do
          {Enum.reverse(acc), status}
        else
          receive do
            {^handle, {:exit_status, status}} -> heard(handle, acc, status)
            {^handle, message} -> heard(handle, [message | acc], status)
          after
            20_000 -> flunk("the process never ended; heard #{inspect(Enum.reverse(acc))}")
          end
        end
      end

      defp start_lines(launch), do: unquote(impl).start(Map.drop(launch, [:dir, :stderr]))

      test "a harness run's lines come in order, its unterminated end last, and eof and the status come" do
        launch =
          lines_launch([{:echo, "one"}, {:echo, "two"}, {:echo_n, "three"}, {:exit, 4}], [])

        assert {[
                  {:data, {:eol, "one"}},
                  {:data, {:eol, "two"}},
                  {:data, {:noeol, "three"}},
                  :eof
                ], 4} = launch |> start_lines() |> heard()
      end

      test "a line longer than the limit comes in chunks, and its end as a line" do
        launch = lines_launch([{:echo, "abcdefghij"}], max: 4)

        assert {[
                  {:data, {:noeol, "abcd"}},
                  {:data, {:noeol, "efgh"}},
                  {:data, {:eol, "ij"}},
                  :eof
                ], 0} = launch |> start_lines() |> heard()
      end

      defp stderr_is_kept(prompt?) do
        launch = lines_launch([{:echo, "out"}, {:stderr, "diagnostics"}], [])

        launch =
          if prompt? do
            prompt = Path.join(launch.dir, "prompt.md")
            File.write!(prompt, "the prompt\n")
            Map.put(launch, :stdin, {:file, prompt})
          else
            launch
          end

        assert {[{:data, {:eol, "out"}}, :eof], 0} = launch |> start_lines() |> heard()
        assert File.read!(launch.stderr) == "diagnostics\n"
      end

      test "a harness run's stderr is kept in the file it was given, beside none of its lines" do
        stderr_is_kept(false)
      end

      test "a harness run's stderr is kept in its file when the prompt is a file too" do
        stderr_is_kept(true)
      end

      test "a prompt file is the program's stdin, to its end" do
        launch = lines_launch([:cat_stdin], [])
        prompt = Path.join(launch.dir, "prompt.md")
        File.write!(prompt, "first\nsecond\n")
        launch = Map.put(launch, :stdin, {:file, prompt})

        assert {[{:data, {:eol, "first"}}, {:data, {:eol, "second"}}, :eof], 0} =
                 launch |> start_lines() |> heard()
      end

      test "a harness run sees the environment it was given, and nothing the worker held" do
        ForgeTest.Config.put(:forge_worker, :spawn_env, [{"FORGE_PROC_HELD", "held"}])

        launch =
          lines_launch([{:echo, "x=$FORGE_PROC_X held=[$FORGE_PROC_HELD]"}],
            env: [{"FORGE_PROC_X", "given"}]
          )

        prompt = Path.join(launch.dir, "prompt.md")
        File.write!(prompt, "the prompt\n")
        launch = Map.put(launch, :stdin, {:file, prompt})

        assert {[{:data, {:eol, "x=given held=[]"}}, :eof], 0} =
                 launch |> start_lines() |> heard()
      end

      # The pipe wrapper is the one every conversation and every Codex job runs through, and it
      # has its own `env -i`: the worker holds its own token in its environment, and on a machine
      # with no slice this is the only thing between it and the harness.
      test "a harness run on a pipe sees the environment it was given, and nothing the worker held" do
        ForgeTest.Config.put(:forge_worker, :spawn_env, [{"FORGE_PROC_HELD", "held"}])

        launch =
          lines_launch([{:echo, "x=$FORGE_PROC_X held=[$FORGE_PROC_HELD]"}],
            env: [{"FORGE_PROC_X", "given"}],
            stdin: :pipe
          )

        assert {[{:data, {:eol, "x=given held=[]"}}, :eof], 0} =
                 launch |> start_lines() |> heard()
      end

      test "a pipe is written to, and the program ends when it is closed" do
        launch = lines_launch([:cat_stdin], stdin: :pipe)
        handle = start_lines(launch)

        assert :ok = unquote(impl).write(handle, ["hello\n"])
        assert :ok = unquote(impl).write(handle, "again\n")
        assert :ok = unquote(impl).close_input(handle)

        assert {[{:data, {:eol, "hello"}}, {:data, {:eol, "again"}}, :eof], 0} = heard(handle)
      end

      test "writing to a closed handle is an error, and closing its input too" do
        launch = lines_launch([{:echo, "gone"}], stdin: :pipe)
        handle = start_lines(launch)
        assert {[{:data, {:eol, "gone"}}, :eof], 0} = heard(handle)

        # A port opened with `:eof` is not closed by its process ending, only by its owner: that is
        # when a write to it has nowhere to go. An in-memory handle is the process itself, which is
        # gone once it has said its status; wait for that by its monitor, not by a guess.
        if is_port(handle) do
          Port.close(handle)
        else
          monitor = Process.monitor(handle)
          assert_receive {:DOWN, ^monitor, _type, _handle, _reason}, 20_000
        end

        assert {:error, :closed} = unquote(impl).write(handle, "late\n")
        assert {:error, :closed} = unquote(impl).close_input(handle)
      end

      test "KILL ends one that will not end, with its own" do
        launch = launch([:wait_ignoring_term])
        handle = start(launch)
        unquote(impl).signal(handle, "KILL")
        assert finish(handle) == 137
      end
    end
  end
end
