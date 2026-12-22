defmodule Forge.Look.OpenSessionTest do
  @moduledoc """
  What `Forge.Look.open_session/2` makes of a browser that would not start: **every form of it is a
  `{:could_not_run, reason}`**, the line `bin/look` and the gate both draw (`docs/design/look.md`).
  The exits are the ones the record has: a chromedriver server that gave up, was stopped by its
  supervisor (`shutdown`), or a pool that is not registered (`noproc`). Wallaby's
  `GenServer.call`s raise none of them, they exit, and a `rescue` does not see an exit.

  The two functions it uses are passed in, so each can fail here without touching the suite's pool.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Look

  @caps %{browserName: "chromium"}

  defp open(start_wallaby \\ fn -> {:ok, [:wallaby]} end, session) do
    Look.open_session(@caps, %{start_wallaby: start_wallaby, session: session})
  end

  test "a session is the browser" do
    assert {:ok, :a_session} = open(fn _opts -> {:ok, :a_session} end)
  end

  test "the session is asked for with the capabilities and a wait as long as forge's pool gives a driver" do
    parent = self()

    open(fn opts ->
      send(parent, {:asked, opts})
      {:ok, :a_session}
    end)

    assert_received {:asked, opts}
    assert opts[:capabilities] == @caps
    assert opts[:readiness_timeout] == Look.driver_wait_ms()
  end

  test "an error from Wallaby is a could-not-run" do
    assert {:could_not_run, "the browser would not start: :boom"} =
             open(fn _ -> {:error, :boom} end)
  end

  test "a raise (Wallaby's 'timeout waiting for chromedriver') is a could-not-run" do
    assert {:could_not_run,
            "the browser would not start: timeout waiting for chromedriver to be ready"} =
             open(fn _ -> raise "timeout waiting for chromedriver to be ready" end)
  end

  test "a server that gave up while the call waited is a could-not-run, not an exit" do
    reason = {%RuntimeError{message: "chromedriver not ready after startup timeout"}, []}

    assert {:could_not_run, "the browser would not start: " <> text} =
             open(fn _ ->
               exit({reason, {GenServer, :call, [:server, :wait_until_ready, 10_000]}})
             end)

    assert text =~ "chromedriver not ready after startup timeout"
  end

  test "a server its supervisor stopped is a could-not-run" do
    assert {:could_not_run, "the browser would not start: " <> _} =
             open(fn _ -> exit(:shutdown) end)
  end

  test "a pool that is not there is a could-not-run" do
    pool = {:via, PartitionSupervisor, {Wallaby.Chromedrivers, self()}}

    assert {:could_not_run, "the browser would not start: " <> text} =
             open(fn _ ->
               exit({:noproc, {GenServer, :call, [pool, :get_port_number, 5_000]}})
             end)

    assert text =~ "no process"
  end

  test "a start of Wallaby that fails is a could-not-run, and no session is asked for" do
    parent = self()

    assert {:could_not_run, "the browser or its driver is unusable: " <> _} =
             open(fn -> {:error, {:wallaby, :nope}} end, fn _ -> send(parent, :asked) end)

    refute_received :asked
  end

  test "a start of Wallaby that exits is a could-not-run" do
    assert {:could_not_run, "the browser would not start: " <> _} =
             open(fn -> exit(:timeout) end, fn _ -> flunk("no session without Wallaby") end)
  end
end
