defmodule ForgeWeb.WorkerChannelExploreTest do
  @moduledoc """
  The channel's half of looking into a command copy and of live lines (`docs/design/worker-channel.md`
  § Protocol 18): a question reaches the machine with a ref and its answer reaches whoever asked, by
  that connection and no other; lines are taken from the machine running the command, while it runs;
  a failed command carries its steps.
  """

  use ForgeWeb.ChannelCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.WarmFixtures, only: [kept!: 3, ticket_in_checking!: 0]

  alias Forge.{Explore, Jobs, WarmBuilds, Workers}
  alias Forge.Jobs.Lines
  alias ForgeWeb.{WorkerChannel, WorkerSocket}

  # How long a reply or a push may take to arrive: the channel is a process of its own, which a
  # loaded machine schedules late, and a wait ends the moment its message is there. ExUnit's 100 ms
  # failed here on a shared machine of four cores, with the replies' tests alone in the BEAM.
  @wait 2_000

  # `running` is what the machine says it is running when it joins: a job the platform has running
  # there that it does not list is requeued, which is what a rejoin reconciles.
  defp open_socket(worker, token, running \\ [], protocol \\ ForgeCore.WorkerProtocol.current()) do
    {:ok, socket} =
      connect(WorkerSocket, %{"worker_id" => worker.id},
        connect_info: %{x_headers: [{"x-forge-worker-token", token}]}
      )

    {:ok, _reply, socket} =
      subscribe_and_join(socket, WorkerChannel, "worker:#{worker.id}", %{
        "protocol" => protocol,
        "running" => Enum.map(running, &%{"job_id" => &1})
      })

    socket
  end

  defp running_command(worker) do
    %{commands: [command | _]} = ticket_in_checking!()

    {:ok, command} =
      command
      |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
      |> Forge.Repo.update()

    command
  end

  describe "live lines" do
    setup do
      {:ok, worker, token} = Workers.create(%{provider: "local"})
      {:ok, other, other_token} = Workers.create(%{provider: "local"})
      command = running_command(worker)
      on_exit(fn -> Lines.drop(command.id) end)

      %{
        worker: worker,
        socket: open_socket(worker, token, [command.id]),
        other: open_socket(other, other_token),
        command: command
      }
    end

    test "are held and broadcast when the machine running the command sends them", ctx do
      Lines.subscribe(ctx.command.id)
      id = ctx.command.id

      push(ctx.socket, "lines", %{
        "job_id" => id,
        "from" => 0,
        "lines" => [[3, "hello"], [9, "x"]]
      })

      assert_receive {:command_lines, ^id, 0, [[3, "hello"], [9, "x"]]}, 1_000
      assert %{lines: [[3, "hello"], [9, "x"]]} = Lines.all(id)
    end

    test "are dropped from a machine that is not running the command", ctx do
      id = ctx.command.id
      push(ctx.other, "lines", %{"job_id" => id, "from" => 0, "lines" => [[3, "forged"]]})

      # Unacked: a message the same channel handles next is one it handled the forged lines before.
      ref = push(ctx.other, "heartbeat", %{})
      assert_reply(ref, :ok, %{}, @wait)

      push(ctx.socket, "lines", %{"job_id" => id, "from" => 0, "lines" => [[1, "real"]]})
      ref = push(ctx.socket, "heartbeat", %{})
      assert_reply(ref, :ok, %{}, @wait)

      assert %{lines: [[1, "real"]]} = Lines.all(id)
    end

    test "are dropped for a command that is not running, and for a job that is not a command",
         ctx do
      {:ok, finished} =
        ctx.command
        |> Jobs.Job.progress_changeset(%{
          status: :finished,
          outcome: :converged,
          finished_at: DateTime.utc_now(:second)
        })
        |> Forge.Repo.update()

      agent = job_fixture()

      {:ok, agent} =
        agent
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: ctx.worker.id})
        |> Forge.Repo.update()

      on_exit(fn -> Lines.drop(agent.id) end)

      push(ctx.socket, "lines", %{"job_id" => finished.id, "from" => 0, "lines" => [[1, "late"]]})
      push(ctx.socket, "lines", %{"job_id" => agent.id, "from" => 0, "lines" => [[1, "agent"]]})
      push(ctx.socket, "lines", %{"job_id" => "nonsense", "from" => 0, "lines" => [[1, "x"]]})
      # A message the channel handles after those two is a message they were handled before.
      ref = push(ctx.socket, "heartbeat", %{})
      assert_reply(ref, :ok, %{}, @wait)

      assert Lines.all(finished.id) == nil
      assert Lines.all(agent.id) == nil
    end

    test "add no event to the log", ctx do
      id = ctx.command.id
      before = length(Forge.Events.for_job(id))
      push(ctx.socket, "lines", %{"job_id" => id, "from" => 0, "lines" => [[1, "x"], [2, "y"]]})
      ref = push(ctx.socket, "heartbeat", %{})
      assert_reply(ref, :ok, %{}, @wait)
      assert Lines.all(id) != nil

      assert length(Forge.Events.for_job(id)) == before
    end
  end

  test "a failed command carries its steps" do
    {:ok, worker, token} = Workers.create(%{provider: "local"})
    command = running_command(worker)
    socket = open_socket(worker, token, [command.id])

    steps = [
      %{"name" => "snapshot", "at" => 5, "ms" => 7},
      %{"name" => "fetch", "at" => 12, "ms" => 3}
    ]

    ref =
      push(socket, "failed", %{"job_id" => command.id, "reason" => "no fetch", "steps" => steps})

    assert_reply(ref, :ok, %{}, @wait)

    assert {:steps, ^steps} = Jobs.command_steps(command.id)
  end

  describe "asking a machine about a copy" do
    setup do
      {:ok, worker, token} = Workers.create(%{provider: "local"})
      {:ok, other, other_token} = Workers.create(%{provider: "local"})
      socket = open_socket(worker, token)
      other_socket = open_socket(other, other_token)

      ticket = ticket_fixture()
      kept = kept!(ticket, Workers.get!(worker.id), [])
      {:ok, copy} = WarmBuilds.copy(ticket, kept.id)

      %{socket: socket, other: other_socket, copy: copy, ticket: ticket, kept: kept}
    end

    defp ask(fun), do: Task.async(fn -> fun.() end)

    test "reaches the machine with the ticket, the copy and the path, and its answer reaches the asker",
         ctx do
      task = ask(fn -> Explore.list(ctx.copy, "src", 400) end)

      assert_push("explore", %{"ref" => ref, "op" => "list"} = payload, @wait)
      assert payload["ticket"] == ctx.ticket.id
      assert payload["copy"] == ctx.kept.id
      assert payload["path_b64"] == Base.encode64("src")
      assert payload["offset"] == 400

      entry = %{
        "name_b64" => Base.encode64(<<"a", 255>>),
        "kind" => "file",
        "size" => 3,
        "mtime" => 9
      }

      push(ctx.socket, "explored", %{
        "ref" => ref,
        "ok" => %{"entries" => [entry], "total" => 401, "offset" => 400}
      })

      assert {:ok,
              %{entries: [%{name: <<"a", 255>>, kind: :file, size: 3}], total: 401, offset: 400}} =
               Task.await(task)
    end

    test "an answer from a machine that was not asked is ignored", ctx do
      task = ask(fn -> Explore.file(ctx.copy, "a") end)
      assert_push("explore", %{"ref" => ref}, @wait)

      push(ctx.other, "explored", %{"ref" => ref, "ok" => %{"kind" => "file", "size" => 666}})
      # The other machine's channel has handled it once it answers what came after; had it passed
      # the answer on, the task would end on 666 and not on the answer below.
      heartbeat = push(ctx.other, "heartbeat", %{})
      assert_reply(heartbeat, :ok, %{}, @wait)
      assert Task.yield(task, 0) == nil

      push(ctx.socket, "explored", %{"ref" => ref, "ok" => %{"kind" => "file", "size" => 1}})
      assert {:ok, %{size: 1}} = Task.await(task)
    end

    test "an error word is the asker's error, and one it does not know is a failure", ctx do
      task = ask(fn -> Explore.file(ctx.copy, "a") end)
      assert_push("explore", %{"ref" => ref}, @wait)
      push(ctx.socket, "explored", %{"ref" => ref, "error" => "path_not_found"})
      assert Task.await(task) == {:error, :path_not_found}

      task = ask(fn -> Explore.file(ctx.copy, "a") end)
      assert_push("explore", %{"ref" => ref}, @wait)
      push(ctx.socket, "explored", %{"ref" => ref, "error" => "the moon is full"})
      assert Task.await(task) == {:error, :failed}
    end

    # Why end to end: what it asserts is a real timer's, the answer time that progress puts off,
    # and the test does not drive that clock yet.
    @tag tier: :e2e
    test "silence for the answer time is the machine not answering, and progress keeps it alive",
         ctx do
      # The answer time and the pauses are a real timer's. The pauses are 60% of it, so each
      # leaves it running and the three together outlast it; 120 ms in 200 left 80 ms of slack,
      # which a loaded machine overran (the gate failed once on a commit that had passed it before),
      # and 600 in 1000 left 400, which it overran again (ticket 100's `check`, the one failure).
      # The slack is now 800 ms and the test about three seconds slower.
      put_answer_ms(2_000)

      test = self()

      task =
        ask(fn ->
          Explore.hash(ctx.copy, "big", fn done, total -> send(test, {:progress, done, total}) end)
        end)

      assert_push("explore", %{"ref" => ref}, @wait)

      for done <- [10, 20] do
        # to be converted: the answer time's clock, which the test does not drive
        Process.sleep(1_200)

        push(ctx.socket, "explored", %{
          "ref" => ref,
          "progress" => %{"done" => done, "total" => 100}
        })
      end

      # to be converted: the answer time's clock, which the test does not drive
      Process.sleep(1_200)

      push(ctx.socket, "explored", %{
        "ref" => ref,
        "ok" => %{"sha256" => String.duplicate("a", 64), "size" => 100}
      })

      assert {:ok, %{sha256: sha, size: 100}} = Task.await(task)
      assert_received {:progress, 10, 100}
      assert_received {:progress, 20, 100}
      assert sha == String.duplicate("a", 64)

      silent = ask(fn -> Explore.file(ctx.copy, "a") end)
      assert_push("explore", %{"ref" => _silent_ref}, @wait)
      assert Task.await(silent) == {:error, :machine_not_answering}
    end

    test "a machine that says nothing for the answer time did not answer, whatever is asked",
         ctx do
      # Nothing is going to answer, so no time need pass for that to be so.
      put_answer_ms(0)

      for request <- [
            fn -> Explore.list(ctx.copy, "", 0) end,
            fn -> Explore.file(ctx.copy, "a") end,
            fn -> Explore.hash(ctx.copy, "a", nil) end
          ] do
        task = ask(request)
        assert_push("explore", %{"ref" => _ref}, @wait)
        assert Task.await(task) == {:error, :machine_not_answering}
      end
    end

    test "a path that is not inside the copy is refused before the machine is asked", ctx do
      for path <- ["..", "a/../b", "/etc", "a//b", "a\0b"] do
        assert Explore.list(ctx.copy, path, 0) == {:error, :path_refused}
      end

      # Each was refused in this process; a question it had sent would have reached the channel
      # first, and been pushed before the channel answers this.
      :sys.get_state(ctx.socket.channel_pid)
      refute_received %Phoenix.Socket.Message{event: "explore"}
    end

    test "a machine that leaves while it is asked is not connected", ctx do
      task = ask(fn -> Explore.file(ctx.copy, "a") end)
      assert_push("explore", _payload, @wait)
      Process.unlink(ctx.socket.channel_pid)
      GenServer.stop(ctx.socket.channel_pid)

      assert Task.await(task) == {:error, :machine_not_connected}
    end
  end

  defp put_answer_ms(ms), do: ForgeTest.Config.put(:forge, :explore_answer_ms, ms)
end
