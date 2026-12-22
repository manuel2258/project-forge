defmodule ForgeTest.Formatter do
  @moduledoc """
  An ExUnit formatter that holds every test module to what it declared (`ForgeTest.Tier`).

  It sees every test of every loaded module, **excluded ones included** — ExUnit reports those as
  finished too — so a module with no tier is found even in a run that selects none of its tests. It
  fails the run, with the offenders listed, for:

  - a module with no `__forge_tier__/0` (it used `ExUnit.Case` directly);
  - a test whose `tier` tag is not its module's (an `@tag tier:` override);
  - a module whose configuration is not `async?: true` with no group.

  It also decides **which exit status a run that failed earns** (`ForgeTest.Machine`): a run whose
  every failure is a test that was handed `{:could_not_run, reason}` — a browser that would not start —
  ends with status 2, "the machine could not run these", and any other failure leaves Mix's own
  status, which `bin/check` asks to be 1 (`--exit-status 1`), so that the gate can tell the two apart
  (`docs/design/testing.md` § The gate's exit status).

  It prints a line a tier: how many tests ran and how long they took. With `FORGE_TEST_LIST=<file>`
  it also writes `module<TAB>test<TAB>tier<TAB>state` for every test, which is how the ticket's
  inventory of tests was made (`docs/design/testing/`). With the guard in probe mode
  (`FORGE_TIER_PROBE=1`) it prints what every module did, to place it in a tier.
  """

  use GenServer

  def init(_opts) do
    {:ok,
     %{
       tiers: %{},
       bad: MapSet.new(),
       seen: MapSet.new(),
       list: list_file(),
       # What ExUnit counts as failures: failed tests, invalid ones (their `setup_all` failed) and
       # failed modules. `machine` holds the failed tests that were only the machine's.
       failed: 0,
       machine: []
     }}
  end

  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    module = test.module
    tier = if function_exported?(module, :__forge_tier__, 0), do: module.__forge_tier__()

    state =
      if MapSet.member?(state.seen, module), do: state, else: check_module(module, tier, state)

    state =
      if tier != nil and test.tags[:tier] != tier and test.tags[:tier] != :e2e do
        bad(
          state,
          "#{inspect(module)}: test #{inspect(test.name)} is tagged tier #{inspect(test.tags[:tier])}, its module is #{inspect(tier)}"
        )
      else
        state
      end

    ran? =
      match?({:excluded, _}, test.state) == false and match?({:skipped, _}, test.state) == false

    write_list(state, test, tier)
    state = count_failure(state, test)

    tiers =
      if ran?,
        do:
          Map.update(state.tiers, tier, {1, test.time}, fn {n, t} -> {n + 1, t + test.time} end),
        else: state.tiers

    {:noreply, %{state | tiers: tiers}}
  end

  # A module that failed as a whole is a failure no test names. A `setup_all` that raised also makes
  # its tests `{:invalid, _}` (the clause below counts those), but one whose `on_exit` raised leaves
  # every test of the module passed and fails only the module, so this is the one clause that counts
  # that case (`MachineSuiteTest` has it).
  def handle_cast({:module_finished, %ExUnit.TestModule{state: {:failed, _}}}, state),
    do: {:noreply, %{state | failed: state.failed + 1}}

  def handle_cast({:suite_finished, _times}, state) do
    for {tier, {n, us}} <- Enum.sort(state.tiers) do
      IO.puts(
        "==> tier #{tier || "none"}: #{n} tests, #{Float.round(us / 1_000_000, 1)} s of test time"
      )
    end

    {syncs, us} = ForgeTest.Guard.waited()

    if syncs > 0,
      do:
        IO.puts(
          "==> guard: #{syncs} tests waited #{Float.round(us / 1_000_000, 1)} s for the tracer in all"
        )

    if ForgeTest.Guard.probe?(), do: print_probe()

    report_machine(state)

    if MapSet.size(state.bad) > 0 do
      IO.puts(:stderr, "\nThe suite is not what docs/design/testing.md says it is:\n")
      for line <- Enum.sort(state.bad), do: IO.puts(:stderr, "  * " <> line)
      # `mix test` decides the exit status from the failures it counted; this adds one it did not.
      System.at_exit(fn _ -> exit({:shutdown, 1}) end)
    end

    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  # A run whose every failure is the machine's ends with the machine's status (`ForgeTest.Machine`);
  # a tier violation, which is the suite's own fault, is not a reason to excuse anything.
  defp report_machine(state) do
    machine_only? =
      state.failed > 0 and length(state.machine) == state.failed and MapSet.size(state.bad) == 0

    if machine_only? do
      IO.puts(:stderr, ForgeTest.Machine.report(Enum.reverse(state.machine)))
      # Mix has already decided to exit with its own failure status; this runs after its hook and
      # replaces it (`System.at_exit/1` runs the last registered first, each seeing the status
      # before it).
      System.at_exit(fn _ -> exit({:shutdown, ForgeTest.Machine.status()}) end)
    end
  end

  defp count_failure(state, %ExUnit.Test{state: {:failed, failures}} = test) do
    machine =
      if ForgeTest.Machine.machine_failures?(failures),
        do: [{test.module, test.name, ForgeTest.Machine.reason(failures)} | state.machine],
        else: state.machine

    %{state | failed: state.failed + 1, machine: machine}
  end

  # An invalid test is one whose module's `setup_all` failed, and that module was counted by the
  # clause above, so with this clause dropped a run still ends as the change's: an equivalent mutant
  # (`CLAUDE.md` § Testing), kept so that each test ExUnit reports as failed is counted once here too.
  defp count_failure(state, %ExUnit.Test{state: {:invalid, _}}),
    do: %{state | failed: state.failed + 1}

  defp count_failure(state, _test), do: state

  defp check_module(module, tier, state) do
    state = %{state | seen: MapSet.put(state.seen, module)}

    cond do
      tier == nil ->
        bad(state, "#{inspect(module)} declares no tier (use a case template with `tier:`)")

      not function_exported?(module, :__ex_unit__, 1) ->
        state

      true ->
        # Forcing this check true, or dropping its `group == nil` clause, changes nothing a test can
        # see: an equivalent mutant (`CLAUDE.md` § Testing). `ForgeTest.Tier.parse!/3` refuses `group:`
        # and `async: false` in every module, so no module made by the case template arrives here with
        # another configuration. It stays as the second line of defence for one that is not.
        config = module.__ex_unit__(:config)

        if config.async? and config.group == nil,
          do: state,
          else:
            bad(
              state,
              "#{inspect(module)} is not async (async?: #{config.async?}, group: #{inspect(config.group)})"
            )
    end
  end

  defp bad(state, line), do: %{state | bad: MapSet.put(state.bad, line)}

  # `FORGE_TEST_LIST=<file>` writes the list there; a file `test/list.flag` (which a forge command,
  # whose environment cannot be set, can be given by a commit) prints it to standard output, each
  # line led by `TESTLIST`.
  defp list_file do
    case System.get_env("FORGE_TEST_LIST") do
      path when path in [nil, ""] -> if File.exists?("test/list.flag"), do: :stdout
      path -> File.open!(path, [:append, :utf8])
    end
  end

  defp write_list(%{list: nil}, _test, _tier), do: :ok

  defp write_list(%{list: io}, test, tier) do
    state =
      case test.state do
        nil -> "ran"
        {:excluded, _} -> "excluded"
        {:skipped, _} -> "skipped"
        {:failed, _} -> "failed"
        {:invalid, _} -> "invalid"
      end

    prefix = if io == :stdout, do: "TESTLIST\t", else: ""
    io = if io == :stdout, do: :stdio, else: io
    IO.puts(io, "#{prefix}#{inspect(test.module)}\t#{test.name}\t#{tier}\t#{state}")
  end

  defp print_probe do
    for {kind, detail} <- ForgeTest.Guard.unattributed() do
      IO.puts("PROBE-UNATTRIBUTED #{kind} #{String.slice(detail, 0, 100)}")
    end

    for {module, kinds} <- ForgeTest.Guard.probe_report() do
      IO.puts(
        "PROBE #{inspect(module)} #{Enum.map_join(kinds, ",", fn {k, n} -> "#{k}:#{n}" end)}"
      )
    end

    for {:detail, module, test, kind, detail} <- ForgeTest.Guard.probe_details() do
      IO.puts("PROBE-TEST #{inspect(module)} #{kind} [#{test}] #{String.slice(detail, 0, 160)}")
    end
  end
end
