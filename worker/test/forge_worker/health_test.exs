defmodule ForgeWorker.HealthTest do
  @moduledoc """
  Whether a machine can still run anything, and what it does when it cannot
  (`docs/design/worker-tier.md` § A machine whose systemd stops answering): the two signals, the
  two-in-a-row rule, and the two keys a reboot needs. Every instance here has a probe and a reboot
  of the test's own — no test asks a real PID 1 anything, and none reboots the machine it runs on.
  """

  use ForgeTest.Case, tier: :integration

  import ExUnit.CaptureLog

  alias ForgeWorker.Health

  # A health process of the test's own, telling the test what it does: `{:probed, answer, task}` each
  # time it asks, `:rebooted` if it reboots, and the link's `{:unhealthy, reason}`. **Unnamed**, and
  # its timers out of reach: the test sends the `:probe` and the deadline itself (`probe!/1`).
  defp start(opts) do
    test = self()

    defaults = [
      name: nil,
      link: test,
      probe_ms: nil,
      reboot: fn ->
        send(test, :rebooted)
        :ok
      end,
      managed: fn -> true end
    ]

    {:ok, pid} = Health.start_link(Keyword.merge(defaults, opts))

    pid
  end

  # A probe answering in turn from `answers`, the last one for ever. An answer that is a function is
  # called after the test has been told, and its result is the answer (so it may block, or crash).
  defp probe(answers) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> answers end)

    fn ->
      answer =
        Agent.get_and_update(agent, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      send(test, {:probed, answer, self()})
      if is_function(answer), do: answer.(), else: answer
    end
  end

  # One probe, driven by the test: the process is told to ask, and this returns when it has heard the
  # answer (or the crash) of the task it started. The task's reply is sent before it ends, so once the
  # test has seen it end, a call to the process comes after the reply in its mailbox.
  defp probe!(pid) do
    send(pid, :probe)
    assert_receive {:probed, _answer, task}
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}
    :sys.get_state(pid)
    :ok
  end

  describe "the probe" do
    test "two failures in a row make the machine unhealthy, and say why" do
      pid = start(probe: probe([{:error, "timed out"}]))

      probe!(pid)
      refute_received {:unhealthy, _}
      probe!(pid)

      assert_received {:unhealthy, reason}
      assert reason == "PID 1 did not answer twice in a row: timed out"
      assert Health.unhealthy(pid) == reason
    end

    # One missed answer on a loaded machine is not a wedge.
    test "a failure followed by an answer is not two in a row" do
      answers = [{:error, "slow"}, :ok, {:error, "slow"}, :ok, {:error, "slow"}, :ok]
      pid = start(probe: probe(answers))

      for _answer <- answers, do: probe!(pid)

      refute_received {:unhealthy, _}
      assert Health.unhealthy(pid) == nil
    end

    # The probe runs in a task of its own, and one that hangs is abandoned at its deadline and
    # counted a failure: it never holds up anything else the worker does. The deadline is out of
    # reach, and the test sends it.
    test "a probe that does not come back is a failure at its deadline" do
      hang = fn -> receive(do: (:never -> :ok)) end

      pid = start(probe: probe([hang]), probe_deadline_ms: 3_600_000)

      for round <- 1..2 do
        send(pid, :probe)
        assert_receive {:probed, _hang, first}
        ref = Process.monitor(first)

        # Asked while its probe hangs, it answers at once.
        assert Health.unhealthy(pid) == nil
        assert %Task{ref: task_ref} = :sys.get_state(pid).probing
        send(pid, {:probe_deadline, task_ref})

        # And the one given up on is ended, not left hanging for the life of the worker.
        assert_receive {:DOWN, ^ref, :process, ^first, _reason}
        :sys.get_state(pid)
        if round == 1, do: refute_received({:unhealthy, _})
      end

      assert_received {:unhealthy, "PID 1 did not answer twice in a row: " <> why}
      assert why =~ "did not return within 3600000ms"
    end

    test "a probe that crashes is a failure" do
      crash = fn -> raise "no systemctl" end

      capture_log(fn ->
        pid = start(probe: probe([crash]))
        probe!(pid)
        probe!(pid)

        assert_received {:unhealthy,
                         "PID 1 did not answer twice in a row: the probe crashed" <> _}
      end)
    end

    # `Slice.Direct` has no systemd to ask. The timer is out of reach, so what the answer changed is
    # read from the process: it asks no more once it has been told there is nothing to ask.
    test "a slice with nothing to ask is asked once and never again" do
      pid = start(probe: probe([:none]), probe_ms: 3_600_000)
      assert :sys.get_state(pid).probe_ms == 3_600_000

      probe!(pid)

      assert :sys.get_state(pid).probe_ms == nil
    end

    test "an unhealthy machine is asked nothing more" do
      # The third probe, if there were one, would be stuck where the process would show it.
      stuck = fn -> receive(do: (:never -> :ok)) end
      pid = start(probe: probe([{:error, "gone"}, {:error, "gone"}, stuck]))

      probe!(pid)
      probe!(pid)
      assert Health.unhealthy(pid) =~ "gone"

      send(pid, :probe)

      assert :sys.get_state(pid).probing == nil
      refute_received {:probed, _answer, _task}
    end
  end

  describe "a run whose systemd-run could not reach PID 1" do
    test "makes the machine unhealthy at once, and the first reason stands" do
      name = start([])

      assert Health.unreachable("systemd-run could not reach PID 1: first", name) == :ok
      assert_received {:unhealthy, "systemd-run could not reach PID 1: first"}

      assert Health.unreachable("systemd-run could not reach PID 1: second", name) == :ok
      refute_received {:unhealthy, _}
      assert Health.unhealthy(name) == "systemd-run could not reach PID 1: first"
    end

    # A shell, or a machine whose health process has gone: the run is still over, and says so in
    # the journal rather than crashing on the way out.
    test "with nothing watching, is a line in the journal" do
      log = capture_log(fn -> assert Health.unreachable("gone", :nobody_is_here) == :ok end)
      assert log =~ "nothing is watching this machine's health: gone"
      assert Health.unhealthy(:nobody_is_here) == nil
    end
  end

  # Two keys: the platform's yes, and the machine being one a driver made
  # (`docs/design/worker-tier.md` § What happens then).
  describe "the reboot" do
    test "happens on the platform's yes, on a machine a driver made" do
      name = start([])
      Health.answered({:ok, %{"reboot" => true, "why" => "told to reboot"}}, name)
      assert_receive :rebooted, 10_000
    end

    # **The guard that matters most here.** A machine somebody provisioned by hand is their own
    # computer, whatever the platform says.
    test "never happens on a machine a driver did not make, whatever the platform says" do
      name = start(managed: fn -> false end)

      log =
        capture_log(fn ->
          Health.answered({:ok, %{"reboot" => true}}, name)
          :sys.get_state(name)
        end)

      refute_received :rebooted
      assert log =~ "was not made by it: its owner decides"
    end

    test "does not happen when the platform says no, or would not take the report" do
      name = start([])

      log =
        capture_log(fn ->
          Health.answered({:ok, %{"reboot" => false, "why" => "rebooted within the hour"}}, name)
          Health.answered({:ok, %{"reboot" => "yes"}}, name)
          Health.answered({:error, %{"reason" => "unknown_message"}}, name)
          :sys.get_state(name)
        end)

      refute_received :rebooted
      assert log =~ "not rebooting: rebooted within the hour"
      assert log =~ "not rebooting: the platform said not to"
      assert log =~ "would not take the report"
    end

    test "that fails says so" do
      test = self()

      name =
        start(
          reboot: fn ->
            send(test, :tried)
            {:error, "systemctl exited 1: permission denied"}
          end
        )

      log =
        capture_log(fn ->
          Health.answered({:ok, %{"reboot" => true}}, name)
          assert_receive :tried, 10_000
          :sys.get_state(name)
        end)

      assert log =~ "the reboot itself failed: systemctl exited 1: permission denied"
    end
  end
end
