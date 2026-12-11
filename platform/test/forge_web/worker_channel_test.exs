defmodule ForgeWeb.WorkerChannelTest do
  @moduledoc """
  The wire itself: who may connect, what each message does, and what a rejoin reconciles.
  `Forge.FlowTest` drives the platform's side of the protocol without a socket; this drives
  the socket.
  """

  use ForgeWeb.ChannelCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.ImageBuildsFixtures, only: [put_release: 0, put_release: 1, release_build: 0]

  import Forge.GitFixtures
  import Ecto.Query, only: [from: 2]

  alias Forge.{Conversations, Events, Jobs, Tickets, Workers}
  alias Forge.Workers.Log
  alias ForgeCore.Job.Result
  alias ForgeWeb.{WorkerChannel, WorkerSocket}

  # The credential travels in the handshake's headers, which Phoenix surfaces as `x_headers`.
  defp bearer(token),
    do: [connect_info: %{x_headers: [{"x-forge-worker-token", token}]}]

  setup do
    {:ok, worker, token} = Workers.create(%{provider: "local"})

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    %{worker: worker, token: token}
  end

  # A worker addresses a job by id in every write it sends. The socket says which worker it is;
  # nothing said the job was that worker's. See `docs/design/worker-channel.md` § Topic: the
  # blast radius of a leaked worker token is meant to stop at that worker's own jobs.
  describe "a worker may only write its own jobs" do
    setup %{worker: worker, token: token} do
      {:ok, victim_worker, _t} = Workers.create(%{provider: "local"})
      job = job_fixture()

      {:ok, job} =
        job
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: victim_worker.id})
        |> Forge.Repo.update()

      {:ok, _reply, socket} = join_worker(worker, token)
      %{socket: socket, victim_job: job, victim_worker: victim_worker}
    end

    test "failing another worker's job is refused", %{socket: socket, victim_job: job} do
      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "pwned"})
      assert_reply ref, :error, %{reason: _}

      assert Jobs.get!(job.id).status == :running
    end

    test "completing another worker's job is refused", %{socket: socket, victim_job: job} do
      ref =
        push(socket, "result", %{
          "job_id" => job.id,
          "result" => %{"outcome" => "converged", "documents" => %{"plan.md" => "theirs now"}}
        })

      assert_reply ref, :error, %{reason: _}

      assert Jobs.get!(job.id).status == :running
      assert Forge.Artifacts.versions(job.ticket_id, "plan.md") == []
    end

    test "hibernating another worker's job is refused", %{socket: socket, victim_job: job} do
      ref = push(socket, "hibernated", %{"job_id" => job.id})
      assert_reply ref, :error, %{reason: _}

      assert Jobs.get!(job.id).status == :running
    end

    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "an event for another worker's job is not recorded", %{socket: socket, victim_job: job} do
      # Unacked and best-effort, so the assertion is on the log rather than the reply: a forged
      # `type` lands in the victim's project timeline, attributed to their job.
      push(socket, "event", %{
        "job_id" => job.id,
        "event" => %{"type" => "job.finished", "payload" => %{"forged" => true}}
      })

      # to be converted: a sleep, which the test does not drive
      Process.sleep(200)

      refute Enum.any?(Events.for_job(job.id), &(&1.payload["forged"] == true))
    end

    test "a turn for another worker's conversation is refused", %{socket: socket} do
      {:ok, other_worker, _t} = Workers.create(%{provider: "local"})
      chat = chat_fixture(%{status: :running})

      {:ok, chat} =
        chat
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: other_worker.id})
        |> Forge.Repo.update()

      ref = push(socket, "turn", %{"job_id" => chat.id, "turn" => 1, "cost_usd" => 1_000_000.0})
      assert_reply ref, :error, %{reason: _}

      assert Jobs.get!(chat.id).usage == 0
    end

    test "a delivery for another worker's conversation is refused and not recorded",
         %{socket: socket} do
      {:ok, other_worker, _t} = Workers.create(%{provider: "local"})
      chat = chat_fixture(%{status: :running})

      {:ok, chat} =
        chat
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: other_worker.id})
        |> Forge.Repo.update()

      ref = push(socket, "delivered", %{"job_id" => chat.id, "message_id" => "7"})
      assert_reply ref, :error, %{reason: _}

      refute Enum.any?(Events.for_job(chat.id), &(&1.type == "job.harness.delivered"))
    end

    test "a delivery is acked and recorded once, however often it is sent",
         %{socket: socket, worker: worker} do
      chat = chat_fixture(%{status: :running})

      {:ok, chat} =
        chat
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
        |> Forge.Repo.update()

      for _again <- 1..2 do
        ref = push(socket, "delivered", %{"job_id" => chat.id, "message_id" => "7"})
        assert_reply ref, :ok, _
      end

      ref = push(socket, "delivered", %{"job_id" => chat.id, "message_id" => "8"})
      assert_reply ref, :ok, _

      assert chat.id
             |> Events.for_job()
             |> Enum.filter(&(&1.type == "job.harness.delivered"))
             |> Enum.map(& &1.payload["message_id"])
             |> Enum.sort() == ["7", "8"]
    end

    test "its own job it may still write", %{socket: socket, worker: worker} do
      job = job_fixture()

      {:ok, job} =
        job
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
        |> Forge.Repo.update()

      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "genuinely failed"})
      assert_reply ref, :ok, _

      assert Jobs.get!(job.id).status == :finished
    end
  end

  defp connect_worker(worker, token) do
    {:ok, socket} = connect(WorkerSocket, %{"worker_id" => worker.id}, bearer(token))
    socket
  end

  # A join speaks the current protocol unless the test says otherwise: since the floor rose to it
  # (docs/design/worker-channel.md § What needs a bump), one that says nothing is refused.
  defp join_worker(worker, token, payload \\ %{}) do
    worker
    |> connect_worker(token)
    |> subscribe_and_join(
      WorkerChannel,
      "worker:#{worker.id}",
      Map.put_new(payload, "protocol", ForgeCore.WorkerProtocol.current())
    )
  end

  # A join that declares the conversation, because the machine really is running it: a join that
  # did not would be reconciled as a lost job and the chat would go dormant before a word could
  # be sent to it.
  defp join_with_chat(worker, token, chat), do: join_running(worker, token, chat)

  # The same for any job: a join that leaves it out re-queues it, and what the machine then says
  # about it is a run the platform has given up on.
  defp join_running(worker, token, job),
    do: join_worker(worker, token, %{"running" => [%{"job_id" => job.id, "attempt" => 1}]})

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      # to be converted: a sleep, which the test does not drive
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  defp ticket_with_job(_context) do
    {:ok, project} =
      register_owned!(%{
        name: "chan-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, :system)
    [job] = Jobs.for_ticket(ticket.id)
    credential = funded!(project)
    %{project: project, ticket: ticket, job: job, credential: credential}
  end

  # A permanent machine updating itself (`docs/design/worker-channel.md` § Protocol 13 (ticket
  # 54)): told what to run in the reply to its join — and in a refusal — and heard from while it
  # does.
  describe "updating itself" do
    setup :ticket_with_job

    setup %{worker: worker} do
      put_release()
      {:ok, worker} = Workers.update(worker, %{managed: false})
      %{worker: worker}
    end

    test "the join reply carries the platform's build for a machine on another", %{
      worker: w,
      token: t
    } do
      assert {:ok, %{"update" => %{"build" => build, "version" => "0.20.0", "repository" => _}},
              _} =
               join_worker(w, t, %{"build" => "oldoldoldold"})

      assert build == release_build()
    end

    test "and nothing for a machine on the platform's own build", %{worker: w, token: t} do
      assert {:ok, %{"update" => nil}, _socket} = join_worker(w, t, %{"build" => release_build()})
    end

    test "and nothing while its owner's switch is off", %{worker: w, token: t} do
      {:ok, _worker} = Workers.update(w, %{auto_update: false})
      assert {:ok, %{"update" => nil}, _socket} = join_worker(w, t, %{"build" => "oldoldoldold"})
    end

    test "and nothing for a machine the platform made, which is replaced", %{worker: w, token: t} do
      {:ok, _worker} = Workers.update(w, %{managed: true})
      assert {:ok, %{"update" => nil}, _socket} = join_worker(w, t, %{"build" => "oldoldoldold"})
    end

    test "a refusal carries it too, so a raised minimum does not leave the machine stuck", %{
      worker: w,
      token: t
    } do
      too_new = ForgeCore.WorkerProtocol.current() + 1

      assert {:error, %{reason: "protocol", update: %{"build" => build}}} =
               join_worker(w, t, %{"protocol" => too_new, "build" => "oldoldoldold"})

      assert build == release_build()
    end

    test "records what the machine says of an update, and of its disk", %{worker: w, token: t} do
      {:ok, _reply, socket} = join_worker(w, t, %{"build" => "oldoldoldold"})

      push(socket, "update", %{"step" => "installing", "target_version" => "0.20.0"})
      push(socket, "disk", %{"at" => 1, "kinds" => %{"nix_store" => 5}, "cleanups" => %{}})
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      row = Workers.get!(w.id)
      assert %{"step" => "installing", "target_version" => "0.20.0"} = row.update_state
      assert row.disk_report["kinds"] == %{"nix_store" => 5}
    end

    test "what the machine said at its join replaces what a restart left behind", %{
      worker: w,
      token: t
    } do
      {:ok, _worker} =
        Workers.update(w, %{update_state: %{"step" => "pausing"}, updating_at: DateTime.utc_now()})

      {:ok, _reply, _socket} = join_worker(w, t, %{"update" => %{"unable" => "layout"}})
      assert %{update_state: %{"unable" => "layout"}, updating_at: nil} = Workers.get!(w.id)
    end

    test "pushes what the owner said, as an `update` message", %{worker: w, token: t} do
      {:ok, _reply, _socket} = join_worker(w, t, %{"build" => "oldoldoldold"})
      :ok = Workers.push(w.id, {:update, %{"target" => nil, "requested_by" => nil}})
      assert_push "update", %{"target" => nil, "requested_by" => nil}
    end

    test "an assignment that reaches it while it is updating goes back to the queue", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, _socket} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      {:ok, worker} = Workers.update(worker, %{updating_at: DateTime.utc_now()})

      {:ok, _job} = Jobs.assign(job, worker)

      refute_push "assign", _assignment
      wait_until(fn -> Jobs.get!(job.id).status == :pending end)

      assert %{payload: %{"reason" => "worker_updating"}} =
               Events.latest_for_job(job.id, "job.interrupted")
    end

    test "says nothing without a release, a node being a development one", %{worker: w, token: t} do
      put_release(nil)
      assert {:ok, %{"update" => nil}, _socket} = join_worker(w, t, %{"build" => "oldoldoldold"})
    end
  end

  describe "connecting" do
    test "a worker with its own token gets in", %{worker: worker, token: token} do
      assert {:ok, socket} = connect(WorkerSocket, %{"worker_id" => worker.id}, bearer(token))
      assert socket.assigns.worker_id == worker.id
    end

    test "a wrong, missing or malformed token does not", %{worker: worker, token: token} do
      assert :error = connect(WorkerSocket, %{"worker_id" => worker.id}, bearer("nope"))
      assert :error = connect(WorkerSocket, %{"worker_id" => worker.id})
      assert :error = connect(WorkerSocket, %{}, bearer(token))

      # No query-parameter fallback: a URL reaches every proxy log on the path, and this token
      # is long lived. docs/design/worker-channel.md § Authentication.
      assert :error = connect(WorkerSocket, %{"worker_id" => worker.id, "token" => token})

      # And nothing else in the header is a credential.
      assert :error =
               connect(WorkerSocket, %{"worker_id" => worker.id},
                 connect_info: %{x_headers: [{"x-forge-worker-token", ""}]}
               )

      {:ok, other, _other_token} = Workers.create(%{provider: "local"})
      assert :error = connect(WorkerSocket, %{"worker_id" => other.id}, bearer(token))
    end

    test "a destroyed worker does not, even with a valid token", %{worker: worker, token: token} do
      {:ok, _worker} = Workers.status(worker, :destroyed)

      assert :error = connect(WorkerSocket, %{"worker_id" => worker.id}, bearer(token))
    end
  end

  describe "joining" do
    test "the worker's own topic, once", %{worker: worker, token: token} do
      assert {:ok, _reply, _socket} = join_worker(worker, token)
      assert Workers.connected?(worker.id)

      assert {:error, %{reason: "already_connected"}} = join_worker(worker, token)
    end

    test "not someone else's", %{worker: worker, token: token} do
      {:ok, other, _token} = Workers.create(%{provider: "local"})
      socket = connect_worker(worker, token)

      assert {:error, %{reason: "not_your_worker"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:#{other.id}", %{})

      assert {:error, %{reason: "unknown_topic"}} =
               subscribe_and_join(socket, WorkerChannel, "nonsense:1", %{})
    end

    # What is speaking is recorded at the join, which is where the platform decides whether it
    # will talk to the machine at all (`docs/design/worker-channel.md` § Versions).
    test "records the protocol, the release and the build", %{worker: worker, token: token} do
      current = ForgeCore.WorkerProtocol.current()

      assert {:ok, _reply, _socket} =
               join_worker(worker, token, %{
                 "protocol" => current,
                 "release" => "0.2.1 (8rh57whmgk6m)",
                 "build" => "8rh57whmgk6m"
               })

      joined = Workers.get!(worker.id)
      assert {joined.protocol, joined.build} == {current, "8rh57whmgk6m"}
    end

    test "a protocol it does not accept is refused, with the range it does", %{
      worker: worker,
      token: token
    } do
      too_new = ForgeCore.WorkerProtocol.current() + 1

      assert {:error, reply} = join_worker(worker, token, %{"protocol" => too_new})

      assert reply == %{
               reason: "protocol",
               protocol: too_new,
               minimum: ForgeCore.WorkerProtocol.minimum(),
               current: ForgeCore.WorkerProtocol.current(),
               # No release on this node, so nothing to tell it.
               update: nil
             }

      # Never registered, so never reachable and never assigned anything.
      refute Workers.connected?(worker.id)
      assert Workers.get!(worker.id).protocol == too_new
    end

    # JSON off the wire need not be an object. A join whose payload is not one is read as a join
    # that said nothing, rather than crashing the channel. Called directly, because
    # `Phoenix.ChannelTest` will only send a map — the wire will send whatever it is given.
    test "a payload that is not an object is a join that said nothing", %{
      worker: worker,
      token: token
    } do
      socket = connect_worker(worker, token)

      # Said nothing, so it speaks protocol 0, which is below the floor: refused as any such join
      # is, and not crashed on.
      assert {:error, %{reason: "protocol", protocol: 0}} =
               WorkerChannel.join("worker:#{worker.id}", ["not", "an", "object"], socket)

      assert Workers.get!(worker.id).protocol == 0
    end

    # The operating system a machine says it runs (`docs/design/worker-channel.md` § Protocol 20):
    # a join that names one this platform has no word for is refused with a reason that does not
    # echo what was sent, and one that names Windows is recorded.
    test "a join naming an operating system nobody knows is refused, and Windows is recorded", %{
      worker: worker,
      token: token
    } do
      assert {:error, %{reason: "os"} = reply} = join_worker(worker, token, %{"os" => "plan9"})
      refute inspect(reply) =~ "plan9"
      assert Workers.get!(worker.id).os == :linux

      assert {:ok, _reply, _socket} = join_worker(worker, token, %{"os" => "windows"})
      assert Workers.get!(worker.id).os == :windows
    end

    # A second join while the machine's channel is open is what a copy of a live machine's token
    # makes. Refused before anything is written: it cannot overwrite what the machine said about
    # itself, have the machine destroyed, or teach its template a protocol that stops it making
    # machines.
    test "a second join while one is open changes nothing", %{worker: worker, token: token} do
      {:ok, _reply, live} =
        join_worker(worker, token, %{
          "protocol" => ForgeCore.WorkerProtocol.current(),
          "release" => "real"
        })

      ref = Process.monitor(live.channel_pid)
      too_new = ForgeCore.WorkerProtocol.current() + 1

      assert {:error, %{reason: "already_connected"}} =
               join_worker(worker, token, %{"protocol" => too_new, "release" => "forged"})

      kept = Workers.get!(worker.id)

      assert {kept.protocol, kept.release, kept.status} ==
               {ForgeCore.WorkerProtocol.current(), "real", :creating}

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:DOWN, ^ref, :process, _pid, _reason}
    end

    # The socket checked the row when the connection was made, and a connection outlives its
    # row: a rejoin on a live socket never passes `connect/3` again.
    test "a row destroyed since the socket connected is refused", %{worker: worker, token: token} do
      socket = connect_worker(worker, token)
      {:ok, _} = Workers.status(worker, :destroyed)

      assert {:error, %{reason: "destroyed"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:#{worker.id}", %{})

      refute Workers.connected?(worker.id)
    end
  end

  # Retired from the workers page, by the command line, lost or refused: whichever way a row
  # becomes destroyed, the machine's channel goes with it, and the machine cannot come back —
  # neither on a new connection nor on the socket it still holds.
  describe "a machine that is gone" do
    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "has its channel closed, and cannot join or connect again", %{
      worker: worker,
      token: token
    } do
      {:ok, worker} = Workers.update(worker, %{managed: false})
      {:ok, _reply, socket} = join_worker(worker, token)
      # The channel is linked to this process, as a socket's are to their transport.
      Process.flag(:trap_exit, true)
      ref = Process.monitor(socket.channel_pid)

      assert {:ok, []} = Workers.retire(Workers.get!(worker.id))

      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :retired}}
      # The registry drops the entry when its partition handles the exit, which is not ordered
      # against this process's `:DOWN` — and `Registry.lookup/2` does not ask whether the pid is
      # alive. The channel's own parting line in `terminate/2` was enough to lose that race.
      wait_until(fn -> not Workers.connected?(worker.id) end)

      assert {:error, %{reason: "destroyed"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:#{worker.id}", %{})

      assert :error = connect(WorkerSocket, %{"worker_id" => worker.id}, bearer(token))
    end

    # A retired permanent machine goes on running: what it was running is cancelled on it before
    # the channel closes, or a requeued job runs there and again elsewhere.
    test "is told to cancel what it was running first", %{worker: worker, token: token} do
      {:ok, worker} = Workers.update(worker, %{managed: false})
      job = job_fixture()

      {:ok, job} =
        job
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
        |> Forge.Repo.update()

      {:ok, _reply, socket} =
        join_worker(worker, token, %{"running" => [%{"job_id" => job.id, "attempt" => 1}]})

      Process.flag(:trap_exit, true)
      ref = Process.monitor(socket.channel_pid)
      job_id = job.id

      assert {:ok, [_]} = Workers.retire(Workers.get!(worker.id))

      assert_push "cancel", %{"job_id" => ^job_id, "reason" => "retired"}
      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :retired}}
      assert Jobs.get!(job.id).status == :pending
    end

    # Retired between the join's check and the channel being registered, when there was no
    # channel for the `:retired` to reach: the row is read again once there is one.
    test "closes a channel that registered after its row was retired", %{
      worker: worker,
      token: token
    } do
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.flag(:trap_exit, true)
      ref = Process.monitor(socket.channel_pid)

      # Destroyed without the push `gone/2` would send, which is the message the window loses.
      {:ok, _} = Workers.status(Workers.get!(worker.id), :destroyed)
      send(socket.channel_pid, {:after_join, %{}})

      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :retired}}
    end
  end

  describe "messages" do
    setup :ticket_with_job
    setup :assigned_to_worker

    test "ready records what the machine has to give out", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)

      ref = push(socket, "ready", %{"memory_budget" => 8_000_000_000})
      assert_reply ref, :ok

      # Idle, because the join put the job back: this worker rejoined without it, so nothing is
      # running on it (`Forge.Workers.ready/2`).
      assert %{status: :idle, memory_budget: 8_000_000_000, last_seen_at: seen} =
               Workers.get!(worker.id)

      assert seen
    end

    # The `harness` half of that same message, which is how the platform learns which models
    # exist at all — it holds no credential and cannot ask for itself.
    test "ready records what its harness offers", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)

      ref =
        push(socket, "ready", %{
          "memory_budget" => 8_000_000_000,
          "harness" => %{
            "driver" => "claude_code",
            "version" => "2.1.220",
            "credential" => "per_job",
            "aliases" => ["opus"],
            "efforts" => ["low", "max"]
          }
        })

      assert_reply ref, :ok

      recorded = Workers.get!(worker.id)
      assert recorded.harness["version"] == "2.1.220"
      assert Workers.runs?(recorded, "claude_code")
      assert Workers.offered(nil).aliases == ["opus"]
      assert Workers.offered(nil).efforts == ["low", "max"]
    end

    # Kept as the channel's registry value and nowhere else: not a heartbeat, so the row is not
    # touched (`docs/design/worker-channel.md` § Live figures).
    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "stats are kept for the page and written nowhere", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: nil})

      push(socket, "stats", %{"cpu" => 12.5, "memory_used" => 1_000, "memory_total" => 4_000})

      wait_until(fn -> Workers.stats(worker.id) != nil end)
      assert Workers.stats(worker.id) == %{cpu: 12.5, memory_used: 1_000, memory_total: 4_000}
      refute Workers.get!(worker.id).last_seen_at
    end

    test "stats that are not an object are dropped, and the channel lives", %{
      worker: worker,
      token: token
    } do
      {:ok, _reply, socket} = join_worker(worker, token)

      push(socket, "stats", ["not", "an", "object"])
      ref = push(socket, "heartbeat", %{"running" => []})
      assert_reply ref, :ok

      assert Process.alive?(socket.channel_pid)
      assert Workers.stats(worker.id) == nil
    end

    test "heartbeat says we are still here", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: nil})
      refute Workers.get!(worker.id).last_seen_at

      ref = push(socket, "heartbeat", %{"running" => []})
      assert_reply ref, :ok
      assert Workers.get!(worker.id).last_seen_at
    end

    test "an assignment reaches the socket", %{worker: worker, token: token, job: job} do
      {:ok, _reply, _socket} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})

      {:ok, _job} = Jobs.assign(job, worker)

      job_id = job.id
      assert_push "assign", %{"job_id" => ^job_id, "git" => git, "store" => store}
      assert git["branch"] == "ticket/1"
      assert store["transcript_key"] =~ job_id
    end

    # **The job's credential crosses sealed for this worker and this job**, and nothing on the way
    # holds it in the clear: not the assignment, not the channel's message, not the frame
    # (`docs/design/credentials.md` § Delivery to the machine). This worker, with its own token,
    # opens it; the job is recorded against the credential that paid for it.
    test "an assignment carries the job's credential, sealed for this worker and this job",
         %{worker: worker, token: token, job: job, credential: credential} do
      {:ok, _reply, _socket} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})

      {:ok, _job} = Jobs.assign(job, worker)

      job_id = job.id
      assert_push "assign", %{"job_id" => ^job_id} = assignment

      assert %{"harness" => "claude_code", "kind" => "oauth", "sealed" => sealed} =
               assignment["credential"]

      refute inspect(assignment, limit: :infinity) =~ "sk-ant-oat01-fixture"

      {:ok, hash} = ForgeCore.Job.Credential.token_hash(token)
      assert ForgeCore.Job.Credential.open(sealed, hash, job_id) == {:ok, "sk-ant-oat01-fixture"}
      assert Jobs.get!(job_id).credential_id == credential.id
    end

    # The transcript is uploaded when the job stops, up to its preparation and its whole wall
    # clock after this token was minted. With the store's own lifetime at zero, only those two
    # keep it.
    test "the transcript token lasts as long as the job may", %{worker: worker, job: job} do
      previous = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
      ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(previous, :token_max_age, 0))
      on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, previous) end)

      :ok = Workers.connected(worker.id)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      # Back in the queue, as a rejoin would put it: `assign/2` starts only a pending job.
      {:ok, job} = Jobs.requeue(job.id, :worker_lost)
      {:ok, _job} = Jobs.assign(job, worker)

      assert_receive {:assign, %{"store" => store}}

      assert :ok =
               Forge.Storage.Token.verify(
                 store["transcript_token"],
                 :put,
                 store["transcript_key"]
               )
    end

    test "an event becomes a line in the timeline", %{worker: worker, token: token} = context do
      %{ticket: ticket, job: job} = context
      {:ok, _reply, socket} = join_worker(worker, token)

      push(socket, "event", %{
        "job_id" => job.id,
        "event" => %{"type" => "job.harness.text", "payload" => %{"text" => "thinking"}}
      })

      # Unacked by design, so wait for the write rather than for a reply.
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      assert %{type: "job.harness.text", payload: %{"text" => "thinking"}} =
               ticket.id |> Events.for_ticket() |> List.last()
    end

    test "an event with no type is dropped, not written", %{worker: worker, token: token} = ctx do
      %{ticket: ticket, job: job} = ctx
      {:ok, _reply, socket} = join_worker(worker, token)
      before = ticket.id |> Events.for_ticket() |> length()

      push(socket, "event", %{"job_id" => job.id, "event" => %{"payload" => %{}}})
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      assert ticket.id |> Events.for_ticket() |> length() == before
    end

    # The rest of the log is the platform's record, read back as such: a `job.finished` names the
    # log a parent is handed a token for, a `job.parked` the batch it resumes on. A worker may
    # write its harness's events for its own job, and nothing else.
    test "an event outside the harness's namespace is not recorded, even for its own job",
         context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_worker(worker, token)

      for type <- ["job.finished", "job.parked", "commands.decided", "job.harness"] do
        push(socket, "event", %{
          "job_id" => job.id,
          "event" => %{"type" => type, "payload" => %{"forged" => true}}
        })
      end

      push(socket, "event", %{
        "job_id" => job.id,
        "event" => %{"type" => "job.harness.text", "payload" => %{"text" => "thinking"}}
      })

      # The channel handles its messages in order: its answer to this one is after the events above.
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      events = Events.for_job(job.id)
      refute Enum.any?(events, &(&1.payload["forged"] == true))
      assert Enum.any?(events, &(&1.type == "job.harness.text"))
    end

    test "a result is recorded, and a second one is acked and dropped", context do
      %{worker: worker, token: token, job: job, ticket: ticket} = context
      {:ok, _reply, socket} = join_worker(worker, token)

      result =
        Result.to_map(%Result{
          status: :finished,
          outcome: :converged,
          declared_outcome: "done",
          harness: %{"session_id" => "sess-1", "turns" => 2, "usage" => 2_000, "cost_usd" => 0.01},
          documents: %{
            "refinement.md" => ForgeCore.Document.parse!("---\noutcome: done\n---\nRefined.\n")
          }
        })

      ref = push(socket, "result", %{"job_id" => job.id, "result" => result})
      assert_reply ref, :ok, %{}, 2_000

      assert Jobs.get!(job.id).status == :finished
      assert Forge.Artifacts.latest(ticket.id, "refinement.md")

      # The worker re-sends until it is acked, so the same result must be safe to hear twice.
      ref = push(socket, "result", %{"job_id" => job.id, "result" => result})
      assert_reply ref, :ok, %{}, 2_000
      assert Forge.Artifacts.versions(ticket.id, "refinement.md") |> length() == 1
    end

    # Recorded, and the job goes back to the queue to resume from that commit
    # (`docs/design/worker-tier.md` § Hibernation and resume): set `hibernated`, nothing moved it
    # on again. The join says the machine runs it, as one that is about to report it would.
    test "a hibernation is recorded with the commit it left behind", context do
      %{worker: worker, token: token, job: job, ticket: ticket} = context
      {:ok, _reply, socket} = join_running(worker, token, job)
      sha = String.duplicate("a", 40)

      ref =
        push(socket, "hibernated", %{
          "job_id" => job.id,
          "commit" => sha,
          "reason" => "cancelled"
        })

      assert_reply ref, :ok

      assert Jobs.get!(job.id).status == :pending

      assert %{type: "job.hibernated", payload: %{"commit" => ^sha}} =
               ticket.id |> Events.for_ticket() |> List.last()
    end

    test "a failure ends the job and lets the engine decide", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_running(worker, token, job)

      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "slice was killed"})
      assert_reply ref, :ok, %{}, 2_000

      assert %{status: :finished, outcome: :error} = Jobs.get!(job.id)
    end

    # **A message the platform cannot store does not leave the job `running`** (ticket 88). The
    # worker forgets a message once it is answered, whatever the answer, so a refusal was the last
    # anybody heard of the run. `exhausted` with an outcome that ran out of nothing is a pair the
    # job's changeset refuses (`Job.validate_ceiling_only_when_exhausted/1`).
    defp unstorable_result do
      Result.to_map(%Result{
        status: :finished,
        outcome: :converged,
        declared_outcome: "done",
        exhausted: :turns,
        harness: %{"usage" => 7, "turns" => 1}
      })
    end

    # The job's git credential and a machine that is busy with it: what ending the job has to revoke
    # and let go. Without them those two would pass whether or not the job's end did either.
    defp armed!(%{project: project, job: job, ticket: ticket, worker: worker}) do
      ref = "refs/heads/" <> ticket.branch
      {:ok, secret, _row} = Forge.Git.Tokens.issue(project, job_id: job.id, ref: ref)
      {:ok, _worker} = Workers.update(worker, %{status: :busy})

      {:ok, _} =
        Ecto.Multi.new()
        |> Forge.Jobs.Runs.open(job, worker, nil, now())
        |> Forge.Repo.transaction()

      secret
    end

    defp now, do: DateTime.utc_now(:second)

    defp unrecorded!(job, ticket, project, secret, worker) do
      assert Forge.Git.Tokens.authorise(secret, project, :write) == :error
      assert Workers.get!(worker.id).status == :idle
      assert %{status: :finished, outcome: :error} = Jobs.get!(job.id)

      # The run `armed!/1` opened is closed: a list that could be empty would pass `all?` unopened.
      assert [%{finished_at: %DateTime{}}] = Forge.Jobs.Runs.for_job(job.id)

      stuck = Tickets.get!(ticket.id)
      assert %Forge.Tickets.Ticket{status: :stuck} = stuck
      Forge.Engine.why_stuck(stuck)
    end

    test "a result it cannot store ends the job in error and sticks the ticket", context do
      %{worker: worker, token: token, job: job, ticket: ticket, project: project} = context
      secret = armed!(context)
      {:ok, _reply, socket} = join_running(worker, token, job)

      reply = push(socket, "result", %{"job_id" => job.id, "result" => unstorable_result()})
      assert_reply reply, :ok, %{}, 2_000

      reason = unrecorded!(job, ticket, project, secret, worker)
      assert reason =~ "could not record #{job.state}'s result"
      assert reason =~ "exhausted only a budget_exhausted job ran out of a ceiling"
      refute reason =~ "Ecto.Changeset"

      assert Enum.any?(Events.for_job(job.id), &(&1.type == "job.finished"))

      # What the refused result reported is still what the run spent, on the run, the job and the
      # ticket (`unstorable_result/0` reports 7 and one turn).
      assert [%{usage: 7}] = Forge.Jobs.Runs.for_job(job.id)
      assert %{usage: 7, turns: 1} = Jobs.get!(job.id)
      assert Tickets.get!(ticket.id).usage == 7
    end

    test "a failure it cannot store ends the job and sticks the ticket as well", context do
      %{worker: worker, token: token, job: job, ticket: ticket, project: project} = context
      secret = armed!(context)
      {:ok, _reply, socket} = join_running(worker, token, job)

      # A row that says it ran out of a ceiling cannot also finish as an error.
      Forge.Repo.update_all(from(j in Jobs.Job, where: j.id == ^job.id), set: [exhausted: :turns])

      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "the push was refused"})
      assert_reply ref, :ok, %{}, 2_000

      assert unrecorded!(job, ticket, project, secret, worker) =~
               "could not record #{job.state}'s failure"
    end

    test "a hibernation it cannot store ends the job and sticks the ticket as well", context do
      %{worker: worker, token: token, job: job, ticket: ticket, project: project} = context
      secret = armed!(context)
      {:ok, _reply, socket} = join_running(worker, token, job)

      # A negative turn count is refused by the changeset (`Job.progress_changeset/2`); the usage
      # beside it is what the refused hibernation still has to record.
      ref =
        push(socket, "hibernated", %{
          "job_id" => job.id,
          "commit" => nil,
          "reason" => "update",
          "kept" => String.duplicate("b", 40),
          "result" => %{"harness" => %{"turns" => -1, "usage" => 9}}
        })

      assert_reply ref, :ok, %{}, 2_000

      assert unrecorded!(job, ticket, project, secret, worker) =~
               "could not record #{job.state}'s hibernation"

      # What the refused hibernation reported is still what the run spent, on the run, the job (its
      # bad turn count is dropped) and the ticket.
      assert [%{usage: 9}] = Forge.Jobs.Runs.for_job(job.id)
      assert %{usage: 9, turns: 0} = Jobs.get!(job.id)
      assert Tickets.get!(ticket.id).usage == 9
    end

    # The guard: only a job still running on this worker is ended. Another worker's job is refused
    # outright, a finished one is `already_recorded` and sticks nothing, a re-queued one will run again.
    test "a refused message about a job that is not running here ends nothing", context do
      %{worker: worker, token: token, job: job, ticket: ticket} = context
      {:ok, _reply, socket} = join_running(worker, token, job)

      {:ok, _job} =
        job
        |> Jobs.Job.progress_changeset(%{
          status: :finished,
          outcome: :did_not_converge,
          finished_at: DateTime.utc_now(:second)
        })
        |> Forge.Repo.update()

      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "late"})
      assert_reply ref, :error, %{reason: "not_recorded"}
      assert %{status: :finished, outcome: :did_not_converge} = Jobs.get!(job.id)
      assert %Forge.Tickets.Ticket{status: :active} = Tickets.get!(ticket.id)
    end

    test "another worker's unstorable result leaves its job running", context do
      %{worker: worker, token: token, job: job, ticket: ticket} = context
      {:ok, other, _t} = Workers.create(%{provider: "local"})

      Forge.Repo.update_all(from(j in Jobs.Job, where: j.id == ^job.id),
        set: [worker_id: other.id]
      )

      {:ok, _reply, socket} = join_worker(worker, token)

      ref = push(socket, "result", %{"job_id" => job.id, "result" => unstorable_result()})
      assert_reply ref, :error, %{reason: _}

      assert %{status: :running} = Jobs.get!(job.id)
      assert %Forge.Tickets.Ticket{status: :active} = Tickets.get!(ticket.id)
    end

    # A job that no longer decides anything does not stick the ticket: a person moved it on while
    # the run went, and the stop would be for a state it is no longer in.
    test "a ticket that has moved on is not stuck for a job it left behind", context do
      %{worker: worker, job: job, ticket: ticket} = context

      Forge.Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket.id),
        set: [state: "planning"]
      )

      assert Jobs.abandon(job.id, worker.id, "result", :refused) == :ok
      assert %{status: :finished, outcome: :error} = Jobs.get!(job.id)
      assert %Forge.Tickets.Ticket{status: :active, state: "planning"} = Tickets.get!(ticket.id)
    end

    # `owns/2` answers first for every message, so the channel alone cannot tell whether
    # `Jobs.abandon/4` checks the worker itself; asked directly it must.
    test "abandon ends a job only for the worker it is running on", context do
      %{worker: worker, job: job, ticket: ticket} = context
      {:ok, other, _t} = Workers.create(%{provider: "local"})

      assert Jobs.abandon(job.id, other.id, "result", :refused) == :ignored
      assert %{status: :running} = Jobs.get!(job.id)
      assert %Forge.Tickets.Ticket{status: :active} = Tickets.get!(ticket.id)

      assert Jobs.abandon(job.id, worker.id, "result", :refused) == :ok
      assert %{status: :finished, outcome: :error} = Jobs.get!(job.id)
    end

    test "a refused result for a job that went back to the queue leaves it queued", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_worker(worker, token)
      assert Jobs.get!(job.id).status == :pending

      Forge.Repo.update_all(from(j in Jobs.Job, where: j.id == ^job.id),
        set: [worker_id: worker.id]
      )

      ref = push(socket, "result", %{"job_id" => job.id, "result" => unstorable_result()})
      assert_reply ref, :error, %{reason: "not_recorded"}
      assert Jobs.get!(job.id).status == :pending
    end

    # `docs/design/worker-channel.md` § Messages: a cancelled ticket's run still reports, and its
    # report is how the platform settles what the run spent — the one report about a job that is no
    # longer running that is still heard.
    test "a cancelled ticket's run settles what it spent", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_running(worker, token, job)

      {:ok, _job} =
        job
        |> Jobs.Job.progress_changeset(%{
          status: :finished,
          outcome: :cancelled,
          finished_at: DateTime.utc_now(:second)
        })
        |> Forge.Repo.update()

      ref =
        push(socket, "hibernated", %{
          "job_id" => job.id,
          "commit" => nil,
          "reason" => "cancelled",
          "result" => %{"harness" => %{"usage" => 50_000, "cost_usd" => 0.25}}
        })

      assert_reply ref, :ok
      assert Jobs.get!(job.id).usage == 50_000
    end

    # `docs/design/worker-channel.md` § Delivery: the end of a run the platform has given up on —
    # here a job the join re-queued, because the machine's join did not list it — does not get to
    # end the job. Recorded, a `failed` finished it as an error and a `hibernated` left it where
    # nothing resumes it; acked, so the machine stops re-sending it, and dropped.
    test "a run the platform gave up on does not end the job", context do
      %{worker: worker, token: token, job: job, ticket: ticket} = context
      {:ok, _reply, socket} = join_worker(worker, token)
      assert Jobs.get!(job.id).status == :pending

      ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "the push was refused"})
      assert_reply ref, :ok

      ref =
        push(socket, "hibernated", %{"job_id" => job.id, "commit" => nil, "reason" => "cancelled"})

      assert_reply ref, :ok

      assert Jobs.get!(job.id).status == :pending

      refute Enum.any?(
               Events.for_ticket(ticket.id),
               &(&1.type in ["job.finished", "job.hibernated"])
             )
    end

    # **The rule is the statuses a report may land on, not the one it may not.** A job waiting on
    # a person or parked on its commands is not running anywhere either, and an old run's failure
    # landing there finished a job somebody was about to answer.
    test "nor does it end a job that is waiting or parked", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_worker(worker, token)

      for status <- [:waiting, :parked] do
        job
        |> Jobs.Job.progress_changeset(%{status: status, worker_id: worker.id})
        |> Forge.Repo.update!()

        ref = push(socket, "failed", %{"job_id" => job.id, "reason" => "the push was refused"})
        assert_reply ref, :ok
        assert Jobs.get!(job.id).status == status
      end
    end

    # Nor does a reopened conversation's old ending put it back to sleep — but a dormant one's
    # ending still lands, as it always did.
    test "a conversation's ending lands only while it is not waiting to be placed", context do
      %{worker: worker, token: token, project: project} = context

      reopened =
        %{project: project}
        |> Forge.ForgeFixtures.chat_fixture()
        |> Jobs.Job.progress_changeset(%{status: :pending, worker_id: worker.id})
        |> Forge.Repo.update!()

      dormant =
        %{project: project}
        |> Forge.ForgeFixtures.chat_fixture()
        |> Jobs.Job.progress_changeset(%{status: :hibernated, worker_id: worker.id})
        |> Forge.Repo.update!()

      {:ok, _reply, socket} = join_worker(worker, token)

      for chat <- [reopened, dormant] do
        ref =
          push(socket, "hibernated", %{"job_id" => chat.id, "commit" => nil, "reason" => "closed"})

        assert_reply ref, :ok
      end

      assert Jobs.get!(reopened.id).status == :pending
      assert Jobs.get!(dormant.id).status == :finished
    end

    test "a message nobody knows is refused rather than ignored", %{worker: w, token: token} do
      {:ok, _reply, socket} = join_worker(w, token)

      ref = push(socket, "nonsense", %{})
      assert_reply ref, :error, %{reason: "unknown_message"}
    end
  end

  describe "speaking to a conversation" do
    setup :ticket_with_job

    # A chat that is running on this worker: the arrangement every message below assumes, and
    # the one `Forge.Conversations` reads back out of the row before it sends anything.
    setup %{project: project, worker: worker} do
      chat =
        %{project: project}
        |> Forge.ForgeFixtures.chat_fixture()
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
        |> Forge.Repo.update!()

      %{chat: chat}
    end

    # `Forge.ConversationsTest` registers the test process itself as the worker's connection, so
    # what it proves is that `Conversations` sends the right tuple — the channel's own
    # `handle_info` clause is never run there, and a chat on a real machine would go silent with
    # the whole conversations suite green. This is the other half: the tuple arriving at a joined
    # channel and leaving it as a push. See `docs/design/conversations.md` § Talking to a run and
    # `docs/design/worker-channel.md`.
    test "a message reaches the machine as a push", %{worker: w, token: t, chat: chat} do
      {:ok, _reply, _socket} = join_with_chat(w, t, chat)

      {:ok, _event} = Conversations.send(chat, "are you there?")

      chat_id = chat.id
      assert_push "message", %{"job_id" => ^chat_id, "text" => "are you there?"} = payload
      assert payload["message_id"]
    end

    test "an interrupt reaches the machine as a push", %{worker: w, token: t, chat: chat} do
      {:ok, _reply, _socket} = join_with_chat(w, t, chat)

      :ok = Conversations.stop(chat)

      chat_id = chat.id
      assert_push "interrupt", %{"job_id" => ^chat_id}
    end

    test "a close reaches the machine as a push", %{
      worker: w,
      token: t,
      chat: chat
    } do
      {:ok, _reply, _socket} = join_with_chat(w, t, chat)

      :ok = Conversations.close(chat)

      chat_id = chat.id
      assert_push "close", %{"job_id" => ^chat_id, "reason" => "closed"}
    end

    # A reopened conversation resumes the session it carried (`docs/design/conversations.md`
    # § Lifetime). One the harness refused ends before its first turn, and kept, it would be asked
    # for again by every reopen after it.
    test "a resume the harness refused is forgotten, so the next reopen is cold", context do
      chat = carrying(context.chat)
      {:ok, _reply, socket} = join_with_chat(context.worker, context.token, chat)

      ref = push(socket, "hibernated", ending(chat, "ended", %{"exit_status" => 1}))
      assert_reply ref, :ok

      assert %{status: :hibernated, harness_session_id: nil, session_blob: nil} =
               Jobs.get!(chat.id)

      assert %{payload: %{"session" => "refused"}} =
               chat.id |> Events.for_job() |> Enum.find(&(&1.type == "chat.ended"))
    end

    test "a session is kept by a run that started", context do
      chat = carrying(context.chat)
      {:ok, _reply, socket} = join_with_chat(context.worker, context.token, chat)

      ref = push(socket, "hibernated", ending(chat, "ended", %{"model" => "claude-x"}))
      assert_reply ref, :ok

      assert %{status: :hibernated, harness_session_id: "s1", session_blob: %{}} =
               Jobs.get!(chat.id)
    end

    # A person who reopened it and said nothing before it went idle: the harness never said
    # which model it runs because nobody asked it anything, not because it refused.
    test "a session is kept by a run that went idle before its first turn", context do
      chat = carrying(context.chat)
      {:ok, _reply, socket} = join_with_chat(context.worker, context.token, chat)

      ref = push(socket, "hibernated", ending(chat, "idle", %{"exit_status" => 0}))
      assert_reply ref, :ok

      assert %{status: :finished, harness_session_id: "s1"} = Jobs.get!(chat.id)
    end
  end

  # A chat carrying a session: what a reopen resumes.
  defp carrying(chat) do
    chat
    |> Jobs.Job.progress_changeset(%{
      harness_session_id: "s1",
      session_blob: %{"key" => "job/#{chat.id}/session-x/1.jsonl", "version" => "2.1.284"}
    })
    |> Forge.Repo.update!()
  end

  # What `ForgeWorker.Job.Conversation` sends when its harness is gone.
  defp ending(chat, reason, harness),
    do: %{
      "job_id" => chat.id,
      "reason" => reason,
      "commit" => nil,
      "turns" => 0,
      "result" => Result.to_map(%Result{status: :finished, harness: harness})
    }

  # Reporting on a job means the scheduler assigned it first, and the channel refuses a job that
  # is not the caller's. The rejoin block deliberately does not use this: it builds its own
  # assignment state, which is what reconciliation is about.
  defp assigned_to_worker(%{worker: worker, job: job}) do
    job =
      job
      |> Jobs.Job.progress_changeset(%{status: :running, worker_id: worker.id})
      |> Forge.Repo.update!()

    %{job: job}
  end

  describe "how long an assignment lasts" do
    setup :ticket_with_job

    setup %{worker: worker} do
      :ok = Workers.connected(worker.id)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})

      jobs = ForgeTest.Config.get_env(:forge, Jobs, [])
      store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])

      on_exit(fn ->
        ForgeTest.Config.put(:forge, Jobs, jobs)
        ForgeTest.Config.put(:forge, Forge.Storage, store)
      end)

      %{worker: worker}
    end

    defp configure(app, opts),
      do:
        ForgeTest.Config.put(
          :forge,
          app,
          Keyword.merge(ForgeTest.Config.get_env(:forge, app, []), opts)
        )

    defp token_row(job_id), do: Forge.Repo.get_by!(Forge.Git.Token, job_id: job_id)

    # What a workflow job's limit is made of: the figure in its stored spec, fixed when it was
    # made (`Forge.Jobs.timeout_ms/1`). Written under it, as a workflow that declared one would
    # have — nothing is configured any more.
    defp with_timeout(job, ms) do
      budget = Map.put(job.spec["budget"], "timeout_ms", ms)

      {1, _} =
        Forge.Repo.update_all(from(j in Jobs.Job, where: j.id == ^job.id),
          set: [spec: Map.put(job.spec, "budget", budget)]
        )

      Jobs.get!(job.id)
    end

    defp lifetime(token),
      do: DateTime.diff(token.expires_at, DateTime.utc_now(:second))

    test "a conversation runs for a day and a workflow job for its two hours", context do
      %{worker: worker, job: job, project: project} = context
      chat = chat_fixture(%{project: project})

      {:ok, _} = Jobs.assign(job, worker)
      {:ok, _} = Jobs.assign(chat, worker)

      job_id = job.id
      chat_id = chat.id
      assert_receive {:assign, %{"job_id" => ^job_id, "wall_clock_ms" => 7_200_000}}
      assert_receive {:assign, %{"job_id" => ^chat_id, "wall_clock_ms" => 86_400_000}}
    end

    # Each kind by its own clock, set here so that neither is inside the fixed ninety minutes a
    # token had before: a workflow job's default two hours would pass either way.
    test "a job's git token outlives its own clock, whatever its kind", context do
      %{worker: worker, project: project} = context
      job = with_timeout(context.job, :timer.hours(3))
      configure(Jobs, chat_wall_clock_ms: :timer.hours(30))
      chat = chat_fixture(%{project: project})

      {:ok, _} = Jobs.assign(job, worker)
      {:ok, _} = Jobs.assign(chat, worker)

      assert lifetime(token_row(job.id)) > 3 * 3600
      assert lifetime(token_row(chat.id)) > 30 * 3600
      assert lifetime(token_row(job.id)) < 30 * 3600
    end

    # Against literals, with nothing configured here: `docs/design/storage.md` § Serving says three
    # hours and a quarter for a workflow job on the engine's two hours and twenty-five hours and a quarter for a
    # conversation — the clock, then the preparation margin, then the store's own fifteen
    # minutes. The worker starts the clock only once the clone and the seed are ready, so a token
    # sized to the clock alone lapsed for any job whose preparation outran its fifteen minutes.
    test "the transcript token outlasts the job's preparation as well as its clock", context do
      %{worker: worker, job: job, project: project} = context
      chat = chat_fixture(%{project: project})

      {:ok, _} = Jobs.assign(job, worker)
      {:ok, _} = Jobs.assign(chat, worker)

      job_id = job.id
      chat_id = chat.id
      assert_receive {:assign, %{"job_id" => ^job_id, "store" => %{"transcript_token" => j}}}
      assert_receive {:assign, %{"job_id" => ^chat_id, "store" => %{"transcript_token" => c}}}

      assert store_token_lifetime(j) == 3 * 3600 + 15 * 60
      assert store_token_lifetime(c) == 25 * 3600 + 15 * 60
    end

    # And no longer: a second of clock, no preparation and no ordinary lifetime is a token dead
    # after a second. The margin is set to nothing here, so a margin read from anywhere but its
    # configuration would keep the token alive.
    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "the transcript token dies with the job's clock", %{worker: worker, job: job} do
      job = with_timeout(job, 1_000)
      configure(Jobs, preparation_margin_ms: 0)
      configure(Forge.Storage, token_max_age: 0)

      {:ok, _} = Jobs.assign(job, worker)
      assert_receive {:assign, %{"store" => %{"transcript_key" => key, "transcript_token" => t}}}

      assert :ok = Forge.Storage.Token.verify(t, :put, key)
      # to be converted: a sleep, which the test does not drive
      Process.sleep(1_100)
      assert {:error, :expired} = Forge.Storage.Token.verify(t, :put, key)
    end
  end

  # `docs/design/worker-log.md`: what the channel writes, and what it keeps of what a machine sends.
  describe "the machine's log" do
    defp log_types(worker), do: worker.id |> Log.for_worker() |> Enum.map(& &1.type)

    defp line(worker, type) do
      assert [line] = Enum.filter(Log.for_worker(worker.id), &(&1.type == type))
      line
    end

    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "a line the machine sends is kept as its own, whatever it names", %{
      worker: worker,
      token: token
    } do
      {:ok, other, _t} = Workers.create(%{provider: "local"})
      {:ok, _reply, socket} = join_worker(worker, token)

      push(socket, "log", %{
        "type" => "job.accepted",
        "level" => "info",
        "message" => "took on a job",
        "worker_id" => other.id
      })

      wait_until(fn -> "job.accepted" in log_types(worker) end)
      assert line(worker, "job.accepted").source == :worker
      assert Log.for_worker(other.id) == []
    end

    test "a line that is not an object is dropped, and the channel lives", %{
      worker: worker,
      token: token
    } do
      {:ok, _reply, socket} = join_worker(worker, token)

      push(socket, "log", ["not", "an", "object"])
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      assert Process.alive?(socket.channel_pid)
      assert log_types(worker) == ["joined"]
    end

    test "a join is a line, with what the machine said", %{worker: worker, token: token} do
      {:ok, _reply, _socket} =
        join_worker(worker, token, %{
          "protocol" => ForgeCore.WorkerProtocol.current(),
          "release" => "0.3.0",
          "build" => "abc123"
        })

      wait_until(fn -> "joined" in log_types(worker) end)

      assert line(worker, "joined").message ==
               "release 0.3.0, build abc123, protocol #{ForgeCore.WorkerProtocol.current()}"

      assert line(worker, "joined").level == :info
    end

    # Its protocol it must say, or it is refused; its release and build it need not.
    test "a join that said nothing about what it runs says so", %{worker: worker, token: token} do
      {:ok, _reply, _socket} = join_worker(worker, token)

      wait_until(fn -> "joined" in log_types(worker) end)

      assert line(worker, "joined").message ==
               "release unknown, build unknown, protocol #{ForgeCore.WorkerProtocol.current()}"
    end

    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "leaving is a line, and not a warning", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.unlink(socket.channel_pid)
      ref = leave(socket)
      assert_reply ref, :ok

      wait_until(fn -> "disconnected" in log_types(worker) end)

      assert {line(worker, "disconnected").level, line(worker, "disconnected").message} ==
               {:info, "left the channel"}
    end

    test "a connection that closed is a line, and not a warning", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.unlink(socket.channel_pid)
      :ok = close(socket)

      wait_until(fn -> "disconnected" in log_types(worker) end)

      assert {line(worker, "disconnected").level, line(worker, "disconnected").message} ==
               {:info, "the connection closed"}
    end

    test "a channel closed because its row was retired says so", %{worker: worker, token: token} do
      {:ok, worker} = Workers.update(worker, %{managed: false})
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.flag(:trap_exit, true)
      ref = Process.monitor(socket.channel_pid)

      {:ok, []} = Workers.retire(Workers.get!(worker.id))
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      wait_until(fn -> "disconnected" in log_types(worker) end)

      assert {line(worker, "disconnected").level, line(worker, "disconnected").message} ==
               {:info, "closed by the platform: the row was retired"}
    end

    # A deploy stops every channel with it, and that is not something wrong with the machine.
    test "a platform shutting down is a line, and not a warning", %{worker: worker, token: token} do
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.flag(:trap_exit, true)
      wait_until(fn -> "joined" in log_types(worker) end)

      GenServer.stop(socket.channel_pid, :shutdown)

      wait_until(fn -> "disconnected" in log_types(worker) end)
      disconnected = line(worker, "disconnected")
      assert {disconnected.level, disconnected.message} == {:info, "the platform shut down"}
    end

    # What Phoenix hands a channel in production when its transport goes, which `Phoenix.ChannelTest`
    # never makes: the socket server's `:peer_closed` and `:local_closed`, and a restart's
    # `:draining`. None of them is something wrong with the machine.
    test "the ways a connection really ends are lines, and not warnings" do
      Process.flag(:trap_exit, true)

      for {why, says} <- [
            peer_closed: "the machine closed the connection",
            local_closed: "the platform closed the connection",
            draining: "the platform is restarting",
            unheard_of: "shut down: :unheard_of"
          ] do
        {:ok, worker, token} = Workers.create(%{provider: "local"})
        {:ok, _reply, socket} = join_worker(worker, token)
        wait_until(fn -> "joined" in log_types(worker) end)

        GenServer.stop(socket.channel_pid, {:shutdown, why})

        wait_until(fn -> "disconnected" in log_types(worker) end)

        assert {line(worker, "disconnected").level, line(worker, "disconnected").message} ==
                 {:info, says}
      end
    end

    # A crash says what kind of error it was and nothing else: the stack trace and whatever the
    # error carried are the platform's, and this line is on the machine owner's page.
    test "a crash says what kind, and keeps what it carried to the journal", %{
      worker: worker,
      token: token
    } do
      {:ok, _reply, socket} = join_worker(worker, token)
      Process.flag(:trap_exit, true)
      wait_until(fn -> "joined" in log_types(worker) end)

      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
      crash = {%RuntimeError{message: "the platform's own secret"}, stack}

      ExUnit.CaptureLog.capture_log(fn -> GenServer.stop(socket.channel_pid, crash) end)

      wait_until(fn -> "disconnected" in log_types(worker) end)
      disconnected = line(worker, "disconnected")
      assert {disconnected.level, disconnected.message} == {:warning, "crashed: RuntimeError"}
    end

    # How a crash in the channel, or a connection torn down under it, shows up.
    test "a channel that ended any other way is a warning, naming only the kind" do
      Process.flag(:trap_exit, true)

      for {reason, says} <- [
            {:boom, "ended: :boom"},
            {{:badmatch, "the platform's own secret"}, "ended: :badmatch"},
            {"the platform's own secret", "ended: an error"}
          ] do
        {:ok, worker, token} = Workers.create(%{provider: "local"})
        {:ok, _reply, socket} = join_worker(worker, token)
        wait_until(fn -> "joined" in log_types(worker) end)

        ExUnit.CaptureLog.capture_log(fn -> GenServer.stop(socket.channel_pid, reason) end)

        wait_until(fn -> "disconnected" in log_types(worker) end)
        disconnected = line(worker, "disconnected")
        assert {disconnected.level, disconnected.message} == {:warning, says}
      end
    end

    # A refused join ends in `terminate/2` too. Its refusal is the line; a `disconnected` after
    # it would be a connection that never was.
    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "a refused join is its refusal, not a join and a parting", %{
      worker: worker,
      token: token
    } do
      {:ok, worker} = Workers.update(worker, %{managed: false})
      too_new = ForgeCore.WorkerProtocol.current() + 1

      assert {:error, _reply} = join_worker(worker, token, %{"protocol" => too_new})
      # to be converted: a sleep, which the test does not drive
      Process.sleep(100)

      assert log_types(worker) == ["join.refused"]
    end
  end

  # `docs/design/worker-channel.md` § An unhealthy machine.
  describe "a machine whose systemd stopped answering" do
    setup :ticket_with_job

    # A payload that is not an object is a join that said nothing — and so clears the mark — not a
    # channel that crashes once it has joined.
    # `Phoenix.ChannelTest` will not send a null payload, and a client may; the channel hands the
    # join's payload to itself as `{:after_join, payload}`, so that is sent as the join would.
    test "a join whose payload is null says nothing, and does not crash", context do
      %{worker: worker, token: token} = context
      {:ok, _reply, socket} = join_worker(worker, token, %{"unhealthy" => "gone"})
      {:ok, _answer} = Workers.unhealthy(worker.id, "gone")

      send(socket.channel_pid, {:after_join, nil})
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok
      assert Workers.get!(worker.id).unhealthy_at == nil
    end

    defp running_here(worker, token, job) do
      {:ok, _reply, socket} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      {:ok, _job} = Jobs.assign(job, worker)
      job_id = job.id
      assert_push "assign", %{"job_id" => ^job_id}
      socket
    end

    test "is answered with the decision, and loses its jobs at once", context do
      %{worker: worker, token: token, job: job} = context
      socket = running_here(worker, token, job)

      ref = push(socket, "unhealthy", %{"reason" => "systemd-run could not reach PID 1: x"})
      assert_reply ref, :ok, %{"reboot" => true, "why" => "told to reboot"}

      assert Jobs.get!(job.id).status == :pending

      assert %{unhealthy_reason: "systemd-run could not reach PID 1: x", rebooted_at: %{}} =
               Workers.get!(worker.id)
    end

    test "a permanent machine is told not to reboot", context do
      %{worker: worker, token: token} = context
      {:ok, worker} = Workers.update(worker, %{managed: false})
      {:ok, _reply, socket} = join_worker(worker, token)

      ref = push(socket, "unhealthy", %{"reason" => "gone"})
      assert_reply ref, :ok, %{"reboot" => false, "why" => why}
      assert why =~ "its owner restarts it"
    end

    # The scheduler read the row before the mark; the channel hands the assignment on after it.
    # The worker would drop it, and it would sit `running` on a machine that never reports it.
    test "an assignment that reaches it after the mark goes back to the queue", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, socket} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})

      ref = push(socket, "unhealthy", %{"reason" => "gone"})
      assert_reply ref, :ok, _answer

      {:ok, _job} = Jobs.assign(job, worker)

      refute_push "assign", _assignment
      wait_until(fn -> Jobs.get!(job.id).status == :pending end)

      assert %{payload: %{"reason" => "worker_unhealthy"}} =
               Events.latest_for_job(job.id, "job.interrupted")
    end

    # The assignment behind the mark may be for a job the mark already put back — or one placed on
    # another machine since. Requeued again, it would say so twice, or be pulled off a machine that
    # is running it.
    test "an assignment for a job no longer running here is left alone", context do
      %{worker: worker, token: token, job: job} = context
      socket = running_here(worker, token, job)

      ref = push(socket, "unhealthy", %{"reason" => "gone"})
      assert_reply ref, :ok, _answer
      assert Jobs.get!(job.id).status == :pending

      {:ok, elsewhere, _token} = Workers.create(%{provider: "local"})
      other = chat_fixture(%{status: :running})

      {:ok, _other} =
        other
        |> Jobs.Job.progress_changeset(%{status: :running, worker_id: elsewhere.id})
        |> Forge.Repo.update()

      send(socket.channel_pid, {:assign, %{"job_id" => job.id}})
      send(socket.channel_pid, {:assign, %{"job_id" => other.id}})
      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      assert [_once] =
               job.id |> Events.for_job() |> Enum.filter(&(&1.type == "job.interrupted"))

      assert %{status: :running, worker_id: still} = Jobs.get!(other.id)
      assert still == elsewhere.id
      refute_push "assign", _assignment
    end

    # **A join that does not say so is what clears the mark**, and nothing else does: the
    # worker's own belief is what refuses work, so the platform keeps its mark while the machine
    # still says it.
    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "keeps its mark across a join that says so, and loses it on one that does not", %{
      worker: worker,
      token: token
    } do
      {:ok, _answer} = Workers.unhealthy(worker.id, "gone")

      {:ok, _reply, first} = join_worker(worker, token, %{"unhealthy" => "gone"})
      ref = push(first, "heartbeat", %{})
      assert_reply ref, :ok
      assert Workers.get!(worker.id).unhealthy_at

      Process.unlink(first.channel_pid)
      ref = leave(first)
      assert_reply ref, :ok
      wait_until(fn -> not Workers.connected?(worker.id) end)

      {:ok, _reply, second} = join_worker(worker, token, %{"running" => []})
      ref = push(second, "heartbeat", %{})
      assert_reply ref, :ok
      assert Workers.get!(worker.id).unhealthy_at == nil
    end
  end

  describe "rejoining" do
    setup :ticket_with_job

    # Why end to end: the real git command line, or a wait the guard sees; to be converted or kept.
    @tag tier: :e2e
    test "a job the worker no longer has goes back in the queue", context do
      %{worker: worker, token: token, job: job} = context
      {:ok, _reply, first} = join_worker(worker, token)
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      {:ok, _job} = Jobs.assign(job, worker)
      assert Jobs.get!(job.id).status == :running

      # The machine rebooted: the channel process goes, then the same worker joins again with
      # the same token and no jobs.
      Process.unlink(first.channel_pid)
      ref = leave(first)
      assert_reply ref, :ok
      wait_until(fn -> not Workers.connected?(worker.id) end)

      {:ok, _reply, socket} = join_worker(worker, token, %{"running" => []})

      ref = push(socket, "heartbeat", %{})
      assert_reply ref, :ok

      assert Jobs.get!(job.id).status == :pending
      assert "job.interrupted" in (job.ticket_id |> Events.for_ticket() |> Enum.map(& &1.type))

      # And the machine's log says which job it came back without.
      assert [lost] = Enum.filter(Log.for_worker(worker.id), &(&1.type == "job.lost"))
      assert {lost.level, lost.job_id} == {:warning, job.id}
    end

    # The job is back in the queue here: anything the platform does not have running on this
    # machine is a run it has given up on, which the worker stops without reporting.
    test "a job the platform does not have running there is cancelled as not its own", context do
      %{worker: worker, token: token, job: job} = context

      {:ok, _reply, _socket} =
        join_worker(worker, token, %{"running" => [%{"job_id" => job.id, "attempt" => 1}]})

      assert_push "cancel", %{"job_id" => job_id, "reason" => "not_ours"}
      assert job_id == job.id
    end

    # `docs/design/worker-channel.md` § Reconnection: a ticket cancelled while its machine was away
    # sent its `cancel` to nobody. Told `not_ours` at the rejoin, the worker would report nothing and
    # what the run spent would never be settled; told `ticket_cancelled`, it reports the run.
    test "a job its ticket's cancel finished is told so again at the rejoin", context do
      %{worker: worker, token: token, job: job} = context

      {:ok, _job} =
        job
        |> Jobs.Job.progress_changeset(%{
          status: :finished,
          outcome: :cancelled,
          finished_at: DateTime.utc_now(:second)
        })
        |> Forge.Repo.update()

      {:ok, _reply, _socket} =
        join_worker(worker, token, %{"running" => [%{"job_id" => job.id, "attempt" => 1}]})

      assert_push "cancel", %{"job_id" => job_id, "reason" => "ticket_cancelled"}
      assert job_id == job.id
    end
  end
end
