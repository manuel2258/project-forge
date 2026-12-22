defmodule Forge.Look.LateDriverTest do
  @moduledoc """
  **Why end to end.** A real chromedriver, started late by a stand-in script, behind the Wallaby
  server forge's pool is made of: what is under test is how long a driver is given to answer and
  what happens to a server whose driver dies, and no model of either would say anything about
  Wallaby's server.

  A chromedriver on a loaded gate machine answered later than the ten seconds Wallaby's own pool
  allows, and the test that asked for it failed (ticket 121). Forge's pool (`Forge.Look.pool_spec/1`,
  built of `Forge.Look.driver_spec/2`) gives a driver `Forge.Look.driver_wait_ms/0` instead. The
  stand-in sleeps, then becomes the real `FORGE_CHROMEDRIVER`; it is a server and a supervisor of this
  test's own, never the suite's shared pool.
  """

  use ForgeTest.Case, tier: :e2e

  @moduletag timeout: 120_000

  alias Forge.Look
  alias Wallaby.Chrome.Chromedriver.Server

  setup do
    real = System.get_env("FORGE_CHROMEDRIVER")
    assert is_binary(real) and File.exists?(real), "FORGE_CHROMEDRIVER names no chromedriver"
    %{real: real, dir: ForgeTest.Case.tmp_dir()}
  end

  defp stand_in(dir, body) do
    path = Path.join(dir, "chromedriver-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/usr/bin/env bash\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  test "a chromedriver that answers eleven seconds late, past Wallaby's ten, is ready", context do
    path = stand_in(context.dir, ~s|sleep 11\nexec "#{context.real}" "$@"\n|)
    server = start_supervised!(Look.driver_spec(path))

    assert :ok == Server.wait_until_ready(server, 30_000)
  end

  test "a server whose driver died is replaced by its supervisor, and the next call is served",
       context do
    marker = Path.join(context.dir, "first-start-seen")

    # The first driver started dies at once; every later one is the real one. (Not one that never
    # answers: every restart would then wait as long as the first, and the real driver's start on a
    # loaded gate is not something a short limit may be asked to meet.)
    path =
      stand_in(context.dir, """
      if [ -e "#{marker}" ]; then exec "#{context.real}" "$@"; fi
      : > "#{marker}"
      exit 1
      """)

    # The pool's servers are children of a `PartitionSupervisor` with the name Wallaby looks them up
    # by, and a name is global state no test registers: this is the same child under a supervisor
    # of the test's own, which is what restarts it.
    sup =
      start_supervised!(%{
        id: :drivers,
        type: :supervisor,
        start: {Supervisor, :start_link, [[Look.driver_spec(path)], [strategy: :one_for_one]]}
      })

    [{_, first, _, _}] = Supervisor.which_children(sup)

    # The server stops, and its caller, waiting for it or finding it gone, exits (Wallaby's own call
    # catches only a timeout), which is what `Forge.Look.open_session/2` turns into a could-not-run.
    assert {_reason, {GenServer, :call, _}} = catch_exit(Server.wait_until_ready(first, 30_000))

    assert :ok == Server.wait_until_ready(restarted(sup, first), 30_000)
  end

  # The supervisor restarts the server as soon as it has the exit, which can be a moment after the
  # caller has it.
  defp restarted(sup, old) do
    case Supervisor.which_children(sup) do
      [{_, pid, _, _}] when is_pid(pid) and pid != old -> pid
      _ -> restarted(sup, old)
    end
  end
end
