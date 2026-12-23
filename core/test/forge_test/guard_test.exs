defmodule ForgeTest.GuardTest do
  @moduledoc """
  The guard's rules (`docs/design/testing.md` § The guard), the rows of its table that are not about the file system (a path is `path_allowed?/4`'s, below), on
  synthetic owners: a process that is not a test is registered with the tier under test, and the
  operation is handed to `ForgeTest.Guard.check/4` as the tracer would hand it. What the tracer
  *sees* — that a real `System.cmd` is reported — is `ForgeTest.ChildSuiteTest`'s, in a child BEAM.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.{Guard, Owner}

  @ops %{
    subprocess: {:subprocess, ~c"/bin/true"},
    socket: {:socket, :tcp_inet},
    sleep: {:sleep, {Process, :sleep}},
    app_env: {:app_env, [:forge, :data_dir]},
    env_read: {:env_read, :getenv, [~c"HOME"]},
    tmp_env_read: {:env_read, :getenv, [~c"TMPDIR"]},
    write: {:write, {:application, :set_env}}
  }

  # {operation, refused in unit, in integration, in e2e}
  @table [
    {:subprocess, true, true, false},
    {:socket, true, false, false},
    {:sleep, true, true, false},
    {:app_env, true, false, false},
    {:env_read, true, false, false},
    {:tmp_env_read, false, false, false},
    {:write, true, true, true}
  ]

  defp owner(tier, opts \\ []) do
    pid = spawn(fn -> receive(do: (:stop -> :ok)) end)
    on_exit(fn -> Process.exit(pid, :kill) end)

    Owner.register(
      pid,
      [tier: tier, module: __MODULE__, test: :synthetic] ++ opts
    )
  end

  for {op, unit, integration, e2e} <- @table,
      {tier, refused} <- [unit: unit, integration: integration, e2e: e2e] do
    test "#{op} is #{if refused, do: "refused", else: "allowed"} in a #{tier} test" do
      info = owner(unquote(tier))
      Guard.check(Map.fetch!(@ops, unquote(op)), info.pid, info, [])

      found = Guard.finish(info.pid)
      assert found != [] == unquote(refused), inspect(found)
    end
  end

  test "a violation names what the test did" do
    info = owner(:unit)
    Guard.check(@ops.subprocess, info.pid, info, [])
    assert [{:subprocess, text}] = Guard.finish(info.pid)
    assert text =~ "started a subprocess"
  end

  test "a violation is read once, and only by the test it belongs to" do
    one = owner(:unit)
    two = owner(:unit)
    Guard.check(@ops.sleep, one.pid, one, [])

    assert Guard.finish(two.pid) == []
    assert [{:sleep, _}] = Guard.finish(one.pid)
    assert Guard.finish(one.pid) == []
  end

  test "a probe judges every test as a unit test, and counts an e2e test's writes" do
    info = owner(:unit, declared: :e2e, probe: true)
    Guard.check(@ops.write, info.pid, info, [])
    assert [{:write, _}] = Guard.finish(info.pid)
  end

  describe "a file operation, by tier" do
    # A path nobody owns: not inside the test's directory, not an application's `priv`.
    @outside "/forge-guard-test-outside/x"

    defp read_op(path), do: {:file, :read_file, {[0], :read}, [path]}
    defp open_op(path, modes), do: {:file, :open, {[0], :open}, [path, modes]}

    # The rule resolves symlinks to judge a path, which is file system work: done here by a process
    # no test owns (`spawn/1` leaves no `$callers`), or this test would be judged for it.
    defp check_apart(op, info) do
      # Waited for without a clock: the process is gone when it is done, and a check that never
      # ends is ExUnit's own timeout.
      {_pid, ref} =
        spawn_monitor(fn -> Guard.check(op, info.pid, info, []) end)

      receive do
        {:DOWN, ^ref, :process, _pid, reason} -> assert reason == :normal
      end
    end

    defp judged(op, tier) do
      info = owner(tier)
      check_apart(op, info)
      Guard.finish(info.pid)
    end

    for tier <- [:unit, :integration] do
      test "a #{tier} test may not touch a path outside its own directory" do
        assert [{:file, _}] = judged(read_op(@outside), unquote(tier))
      end

      test "a #{tier} test may touch its own directory" do
        info = owner(unquote(tier))
        check_apart(read_op(Path.join(Owner.tmp_dir(info), "a")), info)
        assert Guard.finish(info.pid) == []
      end
    end

    test "an e2e test may touch any path: git and the scripts do" do
      assert judged(read_op(@outside), :e2e) == []
    end

    # An application's `priv` is code, and reading it is allowed; **what writes it is not**, and an
    # open writes when its modes say so: `:append` among them.
    test "an open in a mode that writes is a write, and an open to read is a read" do
      priv = Path.join(to_string(:code.priv_dir(:forge_core)), "chat-preamble.md")

      assert judged(open_op(priv, [:read]), :unit) == []

      for mode <- [:write, :append, :exclusive, :read_write] do
        assert [{:file, _}] = judged(open_op(priv, [mode]), :unit), inspect(mode)
      end
    end
  end

  describe "a path" do
    @own ["/tmp/forge-test-1"]
    @priv ["/app/priv"]

    test "inside the test's own directory is allowed for every kind" do
      for kind <- [:read, :stat, :write, :open] do
        assert Guard.path_allowed?("/tmp/forge-test-1/a/b", kind, @own, @priv)
      end

      assert Guard.path_allowed?("/tmp/forge-test-1", :write, @own, @priv)
    end

    test "next to it is not inside it" do
      refute Guard.path_allowed?("/tmp/forge-test-10/a", :read, @own, @priv)
      refute Guard.path_allowed?("/tmp/forge-test-1x", :write, @own, @priv)
      refute Guard.path_allowed?("/tmp", :read, @own, @priv)
    end

    test "inside a loaded application's priv is readable and never writable" do
      assert Guard.path_allowed?("/app/priv/repo/x.sql", :read, @own, @priv)
      assert Guard.path_allowed?("/app/priv", :stat, @own, @priv)
      refute Guard.path_allowed?("/app/priv/repo/x.sql", :write, @own, @priv)
    end

    test "an ancestor of the test's directory may be stat'ed and nothing else done to it" do
      assert Guard.path_allowed?("/tmp", :stat, @own, @priv)
      assert Guard.path_allowed?("/", :stat, @own, @priv)
      refute Guard.path_allowed?("/tmp", :read, @own, @priv)
      refute Guard.path_allowed?("/tmp", :write, @own, @priv)
      refute Guard.path_allowed?("/etc", :stat, @own, @priv)
    end
  end

  describe "settle/0" do
    # A process nobody owns (a plain `spawn`, no `$callers`) that starts a program is what the tracer
    # records as unattributed, so it shows whether the tracer has looked without judging this test.
    defp starts_a_program(program) do
      me = self()

      spawn(fn ->
        try do
          System.cmd(program, [])
        rescue
          _ -> :ok
        end

        send(me, :ran)
      end)

      # A wait for a spawned process, which a machine running another suite beside this one
      # overran at ExUnit's 100 ms (twice in three gate runs of ticket 91's branch, which does not
      # touch it); the program is waited for, not timed.
      assert_receive :ran, 3_000
    end

    test "returns only once the tracer has looked at everything that happened before it" do
      program = "/nonexistent/settle-#{System.unique_integer([:positive])}"
      tracer = Process.whereis(Guard)

      # The tracer is held, so the event is in its mailbox and nothing can have looked at it.
      :sys.suspend(tracer)

      try do
        starts_a_program(program)
        refute Enum.any?(Guard.unattributed(), fn {_kind, detail} -> detail =~ program end)

        task = Task.async(&Guard.settle/0)
        # Until the task has either finished or is waiting on the tracer, whichever it does.
        Enum.find(1..1_000_000, fn _ ->
          :erlang.yield()

          not Process.alive?(task.pid) or
            match?(
              {:current_function, {:gen, :do_call, _}},
              Process.info(task.pid, :current_function)
            )
        end)

        assert Process.alive?(task.pid), "settle returned while the tracer had not looked"
        :sys.resume(tracer)
        assert :ok = Task.await(task)
      after
        :sys.resume(tracer)
      end

      assert Enum.any?(Guard.unattributed(), fn {kind, detail} ->
               kind == :subprocess and detail =~ program
             end)
    end
  end
end
