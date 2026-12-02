defmodule ForgeWorker.Job.RunnerStreamingE2ETest do
  @moduledoc """
  A conversation's process where the process is the subject (`ForgeWorker.Job.RunnerStreamingTest`
  has the rest, on the in-memory one): the relay in front of a harness that exits unread, and a
  first message that goes down the port's pipe and not through a redirect.

  **Why end to end.** `Proc.Port`'s shell: its relay, its process group, the signals it ignores and
  the pipe the port holds are the subject, and the in-memory process has none of them.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.Runner

  setup do
    %{root: tmp_dir("root"), worktree: tmp_dir("worktree")}
  end

  defp chat(context, extra \\ []) do
    test_pid = self()
    spec = Keyword.get(extra, :spec, spec())

    opts =
      [
        spec: spec,
        root: context.root,
        worktree: context.worktree,
        owner: test_pid,
        sink: fn event -> send(test_pid, {:event, event}) end,
        harness_opts:
          [
            executable: fake_executable(),
            credential: {:api_key, "secret-key"},
            mode: :streaming
          ] ++ Keyword.get(extra, :harness_opts, []),
        extra_env: [{"FAKE_SCENARIO", "chat"} | Keyword.get(extra, :extra_env, [])]
      ] ++ Keyword.drop(extra, [:spec, :extra_env, :harness_opts])

    {:ok, pid} = Runner.start_link(opts)
    {pid, spec}
  end

  # **The second chat of 2026-09-29.** `systemd-run` could not reach PID 1, said so and exited —
  # and the run sat in `starting` for thirty minutes, because the relay in front of the harness was
  # waiting on the port's stdin for a line that was never coming, and the shell waited for the
  # relay. The prompt is written before the fake exits, which is what left the relay blocked.
  test "a harness that exits without reading ends the run at once, and says why", context do
    {_pid, spec} =
      chat(context, extra_env: [{"FAKE_SCENARIO", "exits_unread"}], start_timeout_ms: 60_000)

    assert_receive {:ended, _job_id, result}, 5_000
    assert result.exit_status == 1

    assert result.reason ==
             "the harness exited with status 1 before it started; stderr: " <>
               "Failed to start transient service unit: Connection timed out"

    # And the relay went with it: nothing of the run is left in its process group.
    pgid = context |> job_dir(spec) |> Path.join("fake-pgid.txt") |> File.read!() |> String.trim()
    assert {_none, 1} = System.cmd("pgrep", ["-g", pgid])

    # The wrapper ignores `USR1` so the relay's is the only process it ends; the harness is started
    # with the default back, as it always was.
    ignored = context |> job_dir(spec) |> Path.join("fake-sigign.txt") |> File.read!()
    usr1 = Bitwise.bsl(1, 10 - 1)
    assert ignored |> String.trim() |> String.to_integer(16) |> Bitwise.band(usr1) == 0
  end

  # Held, nothing has gone down the pipe at all, and the relay is in `read` from the start: no
  # start watch either, since nothing was delivered — so this one used to wait for ever.
  test "a held prompt whose harness exits ends the run too", context do
    {_pid, _spec} =
      chat(context,
        hold_prompt: true,
        extra_env: [{"FAKE_SCENARIO", "exits_unread"}, {"FAKE_EXIT_AFTER", "0"}]
      )

    assert_receive {:ended, _job_id, result}, 5_000
    assert result.exit_status == 1
    assert result.reason =~ "before it started"
  end

  # `<"$prompt"` made stdin a regular file already at EOF and threw the port's pipe away, so
  # nothing written to a running harness could ever arrive. This is the blocker the whole
  # feature sat behind, and it is why the first message goes down the pipe like every other.
  test "the first message reaches the harness through the port, not a redirect", context do
    {pid, spec} = chat(context)

    assert_receive {:turn, _job_id, 1, _event}, 5_000
    assert Runner.send_message(pid, "spoken-after-start") == :ok
    assert_receive {:turn, _job_id, 2, _event}, 5_000

    # What the harness actually received, rather than how many turns it produced. With the
    # prompt redirected into stdin the harness still reads lines and still answers them — the
    # prompt's own — so counting turns passes while nothing the runner said ever arrives.
    received = File.read!(Path.join(job_dir(context, spec), "fake-messages.txt"))
    assert received =~ "spoken-after-start"
  end

  defp job_dir(context, spec), do: Path.join(context.root, spec.job_id)
end
