defmodule ForgeWeb.WorkerChannelSwapTest do
  @moduledoc """
  The channel's half of swapping a credential in place (`docs/design/worker-channel.md` §
  Protocol 19): a run whose account is limited asks, **the reply is the answer**, and a machine that
  is not running the job, or that speaks an older protocol, gets *none* — never an error, so it
  cannot tell which jobs exist. What is recorded and what is refused is `Forge.Jobs.SwapTest`'s.
  """

  use ForgeWeb.ChannelCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Jobs, Tickets, Workers}
  alias ForgeWeb.{WorkerChannel, WorkerSocket}

  @wait 2_000

  defp open_socket(worker, token, protocol) do
    {:ok, socket} =
      connect(WorkerSocket, %{"worker_id" => worker.id},
        connect_info: %{x_headers: [{"x-forge-worker-token", token}]}
      )

    {:ok, _reply, socket} =
      subscribe_and_join(socket, WorkerChannel, "worker:#{worker.id}", %{
        "protocol" => protocol,
        "running" => []
      })

    socket
  end

  defp ready_worker do
    {:ok, worker, token} = Workers.create(%{provider: "fake"})

    {:ok, worker} =
      Workers.ready(worker, %{
        "memory_budget" => 8_000_000_000,
        "cores" => 4,
        "harness" => %{"driver" => "claude_code", "credential" => "per_job"}
      })

    {worker, token}
  end

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "game-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    user = member_fixture(project)
    pool!(project, credential_fixture(user))
    pool!(project, credential_fixture(user))

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    {worker, token} = ready_worker()
    socket = open_socket(worker, token, ForgeCore.WorkerProtocol.current())

    {:ok, ticket} = Tickets.admit(project, %{title: "x"}, {:user, user.id})
    job = hd(Jobs.for_ticket(ticket.id))
    {:ok, _job} = Jobs.assign(job, Workers.get!(worker.id))
    assert_push "assign", %{"job_id" => _}, @wait

    %{job: Jobs.get!(job.id), worker: worker, socket: socket}
  end

  defp request(ref) do
    %{
      "ref" => ref,
      "rate_limit" => %{
        "status" => "rejected",
        "resets_at" => System.os_time(:second) + 3600,
        "rate_limit_type" => "five_hour"
      },
      "harness" => %{"usage" => 100, "turns" => 1, "session_id" => "s"}
    }
  end

  defp ask(socket, job, ref),
    do: push(socket, "credential_wanted", Map.put(request(ref), "job_id", job.id))

  test "the reply to the job's own machine is the credential, sealed for it and the job", ctx do
    ref = ask(ctx.socket, ctx.job, "ref-1")

    assert_reply ref, :ok, %{"ref" => "ref-1", "credential" => %{"sealed" => sealed}}, @wait

    worker = Workers.get!(ctx.worker.id)
    assert {:ok, _} = ForgeCore.Job.Credential.open(sealed, worker.token_hash, ctx.job.id)
    assert Jobs.get!(ctx.job.id).credential_id != ctx.job.credential_id
  end

  test "the same ref asked again is the same answer and a second swap is not made", ctx do
    first = ask(ctx.socket, ctx.job, "ref-1")
    assert_reply first, :ok, %{"credential" => %{"sealed" => _}}, @wait
    moved = Jobs.get!(ctx.job.id).credential_id

    again = ask(ctx.socket, ctx.job, "ref-1")
    assert_reply again, :ok, %{"ref" => "ref-1", "credential" => %{"sealed" => _}}, @wait
    assert Jobs.get!(ctx.job.id).credential_id == moved
  end

  test "another machine gets none for a job that is not its own, as for a job that is not there",
       ctx do
    {other, token} = ready_worker()
    socket = open_socket(other, token, ForgeCore.WorkerProtocol.current())

    ref = ask(socket, ctx.job, "ref-1")
    assert_reply ref, :ok, %{"ref" => "ref-1", "credential" => nil}, @wait

    unknown = Map.put(request("ref-2"), "job_id", Ecto.UUID.generate())
    ref = push(socket, "credential_wanted", unknown)
    assert_reply ref, :ok, %{"ref" => "ref-2", "credential" => nil}, @wait

    assert Jobs.get!(ctx.job.id).credential_id == ctx.job.credential_id
  end

  test "a machine on an older protocol is answered none, and nothing is recorded", ctx do
    {:ok, _} = Workers.update(Workers.get!(ctx.worker.id), %{protocol: 18})

    ref = ask(ctx.socket, ctx.job, "ref-1")
    assert_reply ref, :ok, %{"ref" => "ref-1", "credential" => nil}, @wait
    assert Jobs.get!(ctx.job.id).credential_id == ctx.job.credential_id
  end
end
