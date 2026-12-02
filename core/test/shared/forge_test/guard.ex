defmodule ForgeTest.Guard do
  @moduledoc """
  Checks each test's tier where the operation happens (`docs/design/testing.md` § The guard).

  One process per test BEAM holds an OTP trace session. It asks the VM to report calls to the
  functions below, from every process, and ports being opened, and attributes each event to the
  test it came from (`ForgeTest.Owner`). The reading of a test's source cannot do this: a string
  check in front of an operation is decorative (`CLAUDE.md` § Rules), and the operation is what
  decides whether a subprocess started.

  What a test does is judged by the **tier** it declared:

  | | unit | integration | e2e |
  |---|---|---|---|
  | subprocess (a port that runs a program) | refused | refused | allowed |
  | socket | refused | allowed | allowed |
  | database query | refused | allowed | allowed |
  | file system outside the test's own directories | refused | refused | allowed |
  | application environment read | refused | allowed | allowed |
  | system environment read | refused | allowed | allowed |
  | writing global state | refused | refused | refused |
  | sleeping | refused | refused | allowed |

  No module is exempt: the list of modules that were (ticket 86's `test/legacy_modules.txt`) is gone.

  The tracer **only records**. A violation is read back by `finish/1`, which the case template calls
  when the test ends, after the trace messages the test caused have been delivered.
  """

  use GenServer

  alias ForgeTest.Owner

  @violations :forge_test_violations
  @apps [:forge, :forge_worker, :forge_core]

  # `:ignored` drivers are ports that are not a program and not a socket.
  @socket_drivers [:tcp_inet, :udp_inet, :sctp_inet]
  @ignored_drivers [:ram_file_drv, :zlib_drv, :efile]

  # Path functions of `:file` and where the paths are among the arguments. The kind is what the
  # function does to the path: a `:read` of a path inside a loaded application's `priv` is reading
  # the code, and a `:stat` of an ancestor of a test's own directory is how `File.mkdir_p` works.
  @file_functions [
    {:read_file, 1, [0], :read},
    {:read_file, 2, [0], :read},
    {:open, 2, [0], :open},
    {:open, 3, [0], :open},
    {:list_dir, 1, [0], :read},
    {:list_dir_all, 1, [0], :read},
    {:read_link, 1, [0], :read},
    {:read_link_all, 1, [0], :read},
    {:read_file_info, 1, [0], :stat},
    {:read_file_info, 2, [0], :stat},
    {:read_link_info, 1, [0], :stat},
    {:read_link_info, 2, [0], :stat},
    {:write_file, 2, [0], :write},
    {:write_file, 3, [0], :write},
    {:write_file_info, 2, [0], :write},
    {:write_file_info, 3, [0], :write},
    {:delete, 1, [0], :write},
    {:delete, 2, [0], :write},
    {:make_dir, 1, [0], :write},
    {:del_dir, 1, [0], :write},
    {:rename, 2, [0, 1], :write},
    {:copy, 2, [0, 1], :write},
    {:copy, 3, [0, 1], :write},
    {:make_symlink, 2, [1], :write},
    {:make_link, 2, [0, 1], :write},
    {:change_mode, 2, [0], :write},
    {:truncate, 1, [0], :write}
  ]

  # What changes state every test can see. `:forge` calls these `global writes`.
  @writes [
    {:application, :set_env, 2},
    {:application, :set_env, 3},
    {:application, :set_env, 4},
    {:application, :unset_env, 2},
    {:application, :unset_env, 3},
    {:os, :putenv, 2},
    {:os, :unsetenv, 1},
    {:persistent_term, :put, 2},
    {:persistent_term, :erase, 1},
    {:erlang, :register, 2},
    # equivalent mutant: `register_name/2` and `re_register_name/2` call their `/3` in the same
    # process (OTP's `global.erl`), which is traced below, so dropping the `/2` patterns changes
    # nothing a test can see; they are kept so that the list reads as the functions a test may call.
    {:global, :register_name, 2},
    {:global, :register_name, 3},
    {:global, :re_register_name, 2},
    {:global, :re_register_name, 3},
    {:telemetry, :attach, 4},
    {:telemetry, :attach_many, 4},
    {:telemetry, :detach, 1},
    {:logger, :set_primary_config, 1},
    {:logger, :set_primary_config, 2},
    {:logger, :set_handler_config, 2},
    {:logger, :set_handler_config, 3},
    {:logger, :add_handler, 3},
    {:logger, :remove_handler, 1},
    {:logger, :set_application_level, 2},
    {:logger, :set_module_level, 2},
    {Mix, :shell, 1},
    {:file, :set_cwd, 1}
  ]

  @env_reads [{:os, :getenv, 0}, {:os, :getenv, 1}, {:os, :getenv, 2}, {:os, :list_env_vars, 0}]
  @sleeps [{Process, :sleep, 1}, {:timer, :sleep, 1}]

  # System variables a unit test may read: where `System.tmp_dir/0` looks.
  @tmp_vars [~c"TMPDIR", ~c"TMP", ~c"TEMP"]

  ## Client

  @doc "Starts the tracer. Called once, from `test_helper.exs`."
  def start do
    case GenServer.start(__MODULE__, [], name: __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  @doc """
  Waits until the tracer has looked at everything every test has done so far, and judges nothing.

  A process that does its one forbidden thing and is gone before the tracer reads its `$callers` is
  attributed to no test (`ForgeTest.Owner`, which can only ask a live process). A test about the
  guard that makes such a process calls this while it is alive, so the event is attributed
  deterministically and not by the tracer's luck.
  """
  @spec settle() :: :ok
  def settle do
    GenServer.call(__MODULE__, {:sync, self()}, :infinity)
    :ok
  end

  @doc """
  What the test `pid` did that its tier does not allow, once every event it caused has been
  looked at. Returns a list of `{kind, detail}`.
  """
  @spec finish(pid()) :: [{atom(), String.t()}]
  def finish(test_pid) do
    # A test nobody watched has nothing to wait for.
    if watched?(test_pid) do
      {us, _} = :timer.tc(fn -> GenServer.call(__MODULE__, {:sync, self()}, :infinity) end)
      :ets.update_counter(:forge_test_owners, :sync_us, {2, us}, {:sync_us, 0})
      :ets.update_counter(:forge_test_owners, :syncs, {2, 1}, {:syncs, 0})
    end

    found = for {_, kind, detail} <- :ets.take(@violations, test_pid), do: {kind, detail}
    quieted(found)
  end

  # Starting a program also looks for it in the file system and reads `PATH`, and one `System.cmd`
  # would be reported four times. What a call did on the way to a refused operation is not news.
  defp quieted(found) do
    subprocess? = Enum.any?(found, fn {kind, _} -> kind == :subprocess end)

    found
    |> Enum.reject(fn {kind, detail} ->
      subprocess? and kind in [:file, :env_read] and
        String.contains?(detail, ["System.cmd/3", "System.shell/2"])
    end)
    |> Enum.uniq()
  end

  @doc """
  Records an operation a trace cannot see, from the process that did it. The platform's repository
  telemetry handler calls it with `:database`.
  """
  @spec note(atom(), pid()) :: :ok
  def note(kind, pid) when kind in [:database] do
    case Owner.info(pid) do
      %{tier: :unit} = info -> record(info, kind, "a database query", stack_of(pid))
      _ -> :ok
    end

    :ok
  end

  @doc """
  Starts watching `pid`, a test process: every call the sessions report is attributed to its test,
  and so is every process it spawns. A test is watched as closely as its tier asks: a unit test
  (and every test of a probe) for everything, an integration test or an e2e test for everything
  but reads of the environment.
  """
  @spec watch(pid(), %{tier: atom(), probe: boolean()}) :: :ok
  def watch(pid, info) do
    case :ets.lookup(:forge_test_owners, :sessions) do
      [{:sessions, writes, reads}] ->
        if info.probe or info.tier == :unit,
          do: trace(pid, [writes, reads]),
          else: trace(pid, [writes])

        :ets.insert(:forge_test_owners, {{:watched, info.pid}, true})

      [] ->
        :ok
    end
  end

  @doc "Watches `pid` as the test `owner` is watched; for a process the test did not start."
  @spec follow(pid(), pid()) :: :ok
  def follow(pid, owner) do
    case Owner.info(owner) do
      nil -> :ok
      info -> watch(pid, info)
    end
  end

  @doc """
  Traces the supervisors the application starts work under on a test's behalf, by registered name,
  in both sessions with `set_on_spawn`: every child they start from now on is traced, and a child's
  own children after it. Such a child is **not a process of the test** — its parent is the
  supervisor — so `watch/2` never saw it, and a job's git and harness were invisible to the guard;
  it is attributed to its test as any process is, through its `$callers` (`ForgeTest.Owner`), and a
  child with none belongs to no test and is ignored. A name that is not running is skipped.
  """
  @spec follow_supervisors([atom()]) :: :ok
  def follow_supervisors(names) do
    case :ets.lookup(:forge_test_owners, :sessions) do
      [{:sessions, writes, reads}] ->
        for name <- names, pid = Process.whereis(name), do: trace(pid, [writes, reads])
        :ok

      [] ->
        :ok
    end
  end

  @doc """
  The registered names of the dynamic supervisors (`DynamicSupervisor`, `Task.Supervisor`) in the
  tree under `root` that are not in `followed`, among those whose name starts with one of the
  `prefixes`: the application's own, never a library's (Bandit's, Finch's). A project's unit test
  asserts this is empty, so a supervisor added later cannot start a job the guard does not see.
  """
  @spec unfollowed(atom() | pid(), [String.t()], [atom()]) :: [atom()]
  def unfollowed(root, prefixes, followed) do
    root
    |> dynamic_supervisors()
    |> Enum.filter(fn name ->
      Enum.any?(prefixes, &String.starts_with?(inspect(name), &1))
    end)
    |> Enum.reject(&(&1 in followed))
    |> Enum.sort()
  end

  defp dynamic_supervisors(root) do
    for {_id, pid, :supervisor, _mods} <- Supervisor.which_children(root),
        is_pid(pid),
        name <- supervisor_names(pid),
        do: name
  end

  # A dynamic supervisor's children are the work it was asked to do, thousands of them: it is named
  # and not walked. A static one is walked. A `Task.Supervisor` is a `DynamicSupervisor`, and not
  # told apart by its initial call (`{:supervisor, Task.Supervisor, 1}`), which is why the state is
  # asked for.
  defp supervisor_names(pid) do
    if match?(%DynamicSupervisor{}, :sys.get_state(pid)) do
      case Process.info(pid, :registered_name) do
        {:registered_name, name} when is_atom(name) -> [name]
        _ -> []
      end
    else
      dynamic_supervisors(pid)
    end
  end

  defp watched?(test_pid) do
    :ets.member(:forge_test_owners, {:watched, test_pid})
  end

  defp trace(pid, sessions) do
    for session <- sessions do
      :trace.process(session, pid, true, [:call, :set_on_spawn])
    end

    :ok
  end

  @doc "How many tests waited for the tracer, and for how long in all: `{count, microseconds}`."
  @spec waited() :: {non_neg_integer(), non_neg_integer()}
  def waited do
    {:ets.lookup_element(:forge_test_owners, :syncs, 2, 0),
     :ets.lookup_element(:forge_test_owners, :sync_us, 2, 0)}
  end

  @doc "Events that no test could be found for since the last call."
  @spec unattributed() :: [{atom(), String.t()}]
  def unattributed do
    for {:unattributed, kind, detail} <- :ets.take(@violations, :unattributed), do: {kind, detail}
  end

  @doc false
  # Records `kind` against `info` as a violation of its tier; exposed so the guard can be tested
  # on synthetic owners (`ForgeTest.GuardTest`).
  def check(op, pid, info, stack), do: judge(op, pid, info, stack)

  @probe :forge_test_probe

  @doc """
  Whether the run only observes (`FORGE_TIER_PROBE=1`): every test is judged as a unit test and
  nothing fails, and the formatter prints what each module did. It is how the ticket's modules were
  given the lowest tier they can have.
  """
  @spec probe?() :: boolean()
  def probe?, do: :ets.whereis(@probe) != :undefined

  @doc false
  def probed(info, found) do
    for {kind, _} <- Enum.uniq_by(found, &elem(&1, 0)),
        do: :ets.insert(@probe, {info.module, kind})

    # What each test did, for the person splitting a module: the first line of the first detail.
    for {kind, detail} <- Enum.uniq_by(found, &elem(&1, 0)),
        do:
          :ets.insert(
            @probe,
            {:detail, info.module, info.test, kind, detail |> String.split("\n") |> hd()}
          )

    :ok
  end

  @doc false
  def probe_report do
    @probe
    |> :ets.tab2list()
    |> Enum.filter(&(tuple_size(&1) == 2))
    |> Enum.frequencies()
    |> Enum.group_by(fn {{module, _kind}, _n} -> module end, fn {{_m, kind}, n} -> {kind, n} end)
    |> Enum.sort()
  end

  @doc false
  def probe_details do
    @probe |> :ets.tab2list() |> Enum.filter(&(tuple_size(&1) == 5)) |> Enum.sort()
  end

  ## Server

  @impl true
  def init(_) do
    # The tables belong to this process, which lives as long as the run: `test_helper.exs` is
    # evaluated in a process that is gone before the first test starts.
    ForgeTest.Owner.start()

    if :ets.whereis(@violations) == :undefined do
      :ets.new(@violations, [:named_table, :public, :bag])
    end

    # `test/probe.flag` is the same switch for a run whose environment cannot be set, which is how
    # a forge command is invoked. It is a file in the checkout only while a probe is wanted.
    probe? = System.get_env("FORGE_TIER_PROBE") == "1" or File.exists?("test/probe.flag")

    if probe? and :ets.whereis(@probe) == :undefined do
      :ets.new(@probe, [:named_table, :public, :bag])
    end

    # Two trace sessions, held by this process (a session dies, silently, if the term is
    # collected). Nothing is traced until a test asks (`watch/2`): tracing every process in the VM
    # made a suite several times slower, and only the processes of a test are ever attributed.
    # The first reports what no tier of a test may do or only some may (a program, a
    # file, a sleep, a write); the second reads of the environment, which only a unit test may not
    # do and which are so frequent that an integration test must not pay for them.
    writes = session_with(:forge_guard)
    reads = session_with(:forge_guard_reads)
    install(writes, reads, probe?)

    :ets.insert(:forge_test_owners, {:sessions, writes, reads})
    {:ok, %{writes: writes, reads: reads}}
  end

  defp install(writes, reads, probe?) do
    stack = if probe?, do: [{:_, [], []}], else: [{:_, [], [{:message, {:current_stacktrace}}]}]

    for {m, f, a} <- @writes ++ @sleeps ++ [{:erlang, :open_port, 2}] do
      pattern(writes, m, f, a, stack)
    end

    # A probe wants to know *whether* a module does something, over thousands of tests that start
    # a program each, and every such start is a dozen file and environment calls: so a probe looks
    # at programs, sockets, sleeps, writes and the application environment, and takes no stack.
    # The gate's own runs see the rest, with the stack, where it fails a test with it.
    unless probe? do
      for {f, a, _paths, _kind} <- @file_functions, do: pattern(writes, :file, f, a, stack)
      for {m, f, a} <- @env_reads, do: pattern(reads, m, f, a, stack)
    end

    install_app_env(reads, probe?)
  end

  # Application environment: only the apps this repository owns. A match on the first argument
  # keeps every other application's reads (there are very many) out of the tracer.
  defp install_app_env(reads, probe?) do
    spec = if probe?, do: [], else: [{:message, {:current_stacktrace}}]

    # **One call per function, with a clause per app**: a second `:trace.function/4` for the same
    # function replaces the first's match spec, so a loop over the apps watched only the last of them.
    pattern(reads, :application, :get_env, 2, for(app <- @apps, do: {[app, :_], [], spec}))
    pattern(reads, :application, :get_env, 3, for(app <- @apps, do: {[app, :_, :_], [], spec}))
    pattern(reads, :application, :fetch_env, 2, for(app <- @apps, do: {[app, :_], [], spec}))
    pattern(reads, :application, :get_all_env, 1, for(app <- @apps, do: {[app], [], spec}))
  end

  defp session_with(name), do: :trace.session_create(name, self(), [])

  @impl true
  def handle_call({:sync, _from}, _from_ref, state) do
    # Every trace message the caller's test caused is in this mailbox once `delivered/2` answers.
    for session <- [state.writes, state.reads] do
      ref = :trace.delivered(session, :all)

      receive do
        {:trace_delivered, :all, ^ref} -> :ok
      after
        30_000 -> :ok
      end
    end

    drain()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:trace, pid, :call, {m, f, args}}, state) do
    handle_call_event(pid, m, f, args, [])
    {:noreply, state}
  end

  def handle_info({:trace, pid, :call, {m, f, args}, stack}, state) do
    handle_call_event(pid, m, f, args, stack)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Messages that arrived before the sync request are handled before it; those still in the
  # mailbox after `trace_delivered` are handled here, so that a violation is not read too early.
  defp drain do
    receive do
      {:trace, pid, :call, {m, f, args}, stack} ->
        handle_call_event(pid, m, f, args, stack)
        drain()

      {:trace, pid, :call, {m, f, args}} ->
        handle_call_event(pid, m, f, args, [])
        drain()
    after
      0 -> :ok
    end
  end

  defp pattern(session, m, f, a, spec) do
    if Code.ensure_loaded?(m), do: :trace.function(session, {m, f, a}, spec, [:local])
    :ok
  end

  ## Events

  # Every port is opened by `erlang:open_port/2`, a subprocess and a socket alike; the first
  # argument says which. The call event, unlike the port's own `open` event, carries the stack.
  defp port(pid, name, stack) do
    case name do
      {:spawn_driver, driver} when is_list(driver) or is_binary(driver) ->
        driver = driver |> to_string() |> String.to_atom()

        cond do
          driver in @ignored_drivers -> :ok
          driver in @socket_drivers -> dispatch({:socket, driver}, pid, stack)
          true -> dispatch({:subprocess, driver}, pid, stack)
        end

      {kind, program} when kind in [:spawn, :spawn_executable, :fd] ->
        dispatch({:subprocess, program}, pid, stack)

      _ ->
        :ok
    end
  end

  defp handle_call_event(pid, :erlang, :open_port, [name, _opts], stack),
    do: port(pid, name, stack)

  defp handle_call_event(pid, :application, f, args, stack)
       when f in [:get_env, :fetch_env, :get_all_env] do
    dispatch({:app_env, args}, pid, stack)
  end

  # The logger takes a handler out when it fails (`:logger_backend.call_handlers/3`), and it does it
  # in the process that logged: whichever test that happens to be, whose handler it was. Not a
  # write that test made.
  defp handle_call_event(pid, :logger, :remove_handler, [_id], stack) do
    unless Enum.any?(stack, &match?({:logger_backend, _fun, _arity, _where}, &1)),
      do: dispatch({:write, {:logger, :remove_handler}}, pid, stack)

    :ok
  end

  defp handle_call_event(pid, m, f, args, stack) do
    mfa = {m, f, length(args)}
    spec = if m == :file, do: file_spec(f, length(args))

    cond do
      mfa in @sleeps -> dispatch({:sleep, {m, f}}, pid, stack)
      mfa in @env_reads -> dispatch({:env_read, f, args}, pid, stack)
      mfa in @writes -> dispatch({:write, {m, f}}, pid, stack)
      spec != nil -> dispatch({:file, f, spec, args}, pid, stack)
      true -> :ok
    end
  end

  defp file_spec(f, arity) do
    Enum.find_value(@file_functions, fn
      {^f, ^arity, paths, kind} -> {paths, kind}
      _ -> nil
    end)
  end

  # A guard that dies takes the owner table with it and fails every test after: whatever an event
  # holds (a path that is not UTF-8, a process that is gone), the tracer survives and says so.
  defp dispatch(op, pid, stack) do
    do_dispatch(op, pid, stack)
  rescue
    error ->
      :ets.insert(@violations, {:unattributed, :guard_error, Exception.message(error)})
  end

  defp do_dispatch(op, pid, stack) do
    case Owner.info(pid) do
      nil ->
        # The process is not (or no longer) a test's. An opener that died before the tracer read
        # its `$callers` lands here; `docs/design/testing.md` says what the gate does with those.
        if unattributed?(op),
          do: :ets.insert(@violations, {:unattributed, op_kind(op), describe(op)})

      info ->
        judge(op, pid, info, stack)
    end
  end

  # Only the operations that are never a test's own business are worth reporting without an owner.
  defp unattributed?({:subprocess, _}), do: true
  defp unattributed?(_), do: false

  defp judge(op, _pid, info, stack) do
    if refused?(op, info) and not internal?(op, stack),
      do: record(info, op_kind(op), describe(op), stack)

    :ok
  end

  # OTP's logger caches, per module, whether it may log, in `:persistent_term`, the first time any
  # process logs from that module: whichever test happens to log first would be accused of a write
  # it did not make and that changes nothing another test can see.
  defp internal?({:write, {:persistent_term, :put}}, [{:logger_config, _, _, _} | _]), do: true
  defp internal?(_op, _stack), do: false

  ## Rules

  defp refused?({:subprocess, _}, %{tier: tier}), do: tier in [:unit, :integration]
  defp refused?({:socket, _}, %{tier: tier}), do: tier == :unit
  defp refused?({:sleep, _}, %{tier: tier}), do: tier in [:unit, :integration]
  defp refused?({:app_env, _}, %{tier: tier}), do: tier == :unit
  defp refused?({:env_read, _f, args}, %{tier: :unit}), do: not tmp_var?(args)
  defp refused?({:env_read, _f, _args}, _info), do: false
  defp refused?({:write, _}, _info), do: true

  defp refused?({:file, _f, {positions, kind}, args}, %{tier: tier} = info)
       when tier in [:unit, :integration] do
    kind = if kind == :open, do: open_kind(Enum.at(args, 1)), else: kind

    positions
    |> Enum.map(&Enum.at(args, &1))
    |> Enum.any?(&(not allowed_path?(&1, kind, info)))
  end

  defp refused?({:file, _f, _spec, _args}, _info), do: false

  # `:file.open/2,3` writes when its modes say so, and reads otherwise.
  defp open_kind(modes) do
    if is_list(modes) and Enum.any?(modes, &(&1 in [:write, :append, :exclusive, :read_write])),
      do: :write,
      else: :read
  end

  defp tmp_var?([name | _]), do: name in @tmp_vars or to_charlist_safe(name) in @tmp_vars
  defp tmp_var?(_), do: false

  defp to_charlist_safe(name) when is_binary(name), do: String.to_charlist(name)
  defp to_charlist_safe(name), do: name

  # A path is allowed when it is inside one of the test's directories. A `:read` of a path inside a
  # loaded application's `priv` is reading the code, and a `:stat` of an ancestor of the test's
  # directory is `File.mkdir_p`'s way of asking whether one exists.
  defp allowed_path?(path, kind, info) do
    case to_path(path) do
      nil ->
        true

      path ->
        own = [Owner.tmp_dir(info) | info.dirs] |> Enum.map(&Owner.resolve/1)
        path_allowed?(Owner.resolve(path), kind, own, priv_dirs())
    end
  end

  @doc """
  The rule for one path, over directories that are already resolved (symlinks followed, as the file
  system does): inside the test's own directories; or, to read, inside a loaded application's
  `priv`; or, to stat, an ancestor of one of the test's own directories.
  """
  @spec path_allowed?(String.t(), atom(), [String.t()], [String.t()]) :: boolean()
  def path_allowed?(path, kind, own, priv) do
    Enum.any?(own, &inside?(path, &1)) or
      (kind in [:read, :stat] and Enum.any?(priv, &inside?(path, &1))) or
      (kind == :stat and Enum.any?(own, &inside?(&1, path)))
  end

  defp to_path(path) when is_binary(path), do: path

  defp to_path(path) when is_list(path) do
    IO.chardata_to_string(path)
  rescue
    _ -> nil
  end

  defp to_path(_), do: nil

  defp inside?(path, "/"), do: String.starts_with?(path, "/")
  defp inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  # The loaded applications' `priv` directories, resolved once: they do not move during a run.
  defp priv_dirs do
    case :ets.lookup(:forge_test_owners, :priv_dirs) do
      [{_, dirs}] ->
        dirs

      [] ->
        dirs =
          for {app, _, _} <- Application.loaded_applications(),
              dir = :code.priv_dir(app),
              is_list(dir),
              do: Owner.resolve(to_string(dir))

        :ets.insert(:forge_test_owners, {:priv_dirs, dirs})
        dirs
    end
  end

  ## Recording

  defp record(info, kind, detail, stack) do
    :ets.insert(@violations, {info.pid, kind, detail <> "\n" <> frames(stack)})
  end

  defp op_kind({kind, _}), do: kind
  defp op_kind({kind, _, _}), do: kind
  defp op_kind({kind, _, _, _}), do: kind

  defp describe({:subprocess, driver}), do: "started a subprocess (#{inspect(driver)})"
  defp describe({:socket, driver}), do: "opened a socket (#{driver})"
  defp describe({:sleep, {m, f}}), do: "slept (#{inspect(m)}.#{f})"
  defp describe({:app_env, [app | _]}), do: "read the application environment of #{inspect(app)}"

  defp describe({:env_read, f, args}),
    do: "read the system environment (:os.#{f}#{inspect(args)})"

  defp describe({:write, {m, f}}), do: "wrote global state (#{inspect(m)}.#{f})"

  defp describe({:file, f, _spec, args}),
    do: "touched the file system (:file.#{f}(#{inspect(hd(args))}))"

  defp stack_of(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> stack
      _ -> []
    end
  end

  # The frames that name test code, not the machinery: the first few after this module and the
  # standard library, which is where a reader looks.
  defp frames(stack) do
    stack
    |> Enum.reject(fn {m, _, _, _} ->
      m in [__MODULE__, :erlang, :file, :os, :application, Process, :timer, Mix]
    end)
    |> Enum.take(6)
    |> Enum.map_join("\n", fn {m, f, a, loc} ->
      arity = if is_list(a), do: length(a), else: a
      file = loc[:file] && "  #{loc[:file]}:#{loc[:line]}"
      "    #{inspect(m)}.#{f}/#{arity}#{file}"
    end)
  end
end
