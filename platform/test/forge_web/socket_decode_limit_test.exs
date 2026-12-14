defmodule ForgeWeb.SocketDecodeLimitTest do
  @moduledoc """
  How much a socket will decode of one message. Phoenix 1.8.18 decodes a message over 250,000 bytes
  in a process whose heap is capped (`max_parse_heap_size`, 4,000,000 words by default) and closes
  the socket when it passes (EEF-CVE-2026-121807): one 8 MB message cost the node 300 MB, with no
  login. `/live` keeps that limit; `/worker` is exempt, because a worker authenticates before any
  frame is read and sends messages of its own that can need more, which it sends again at every join
  (`docs/design/worker-channel.md` § Authentication).

  Each test drives the socket's own transport callbacks in the test process, with no server.
  """

  use ForgeWeb.ChannelCase, tier: :integration

  alias Forge.Workers
  alias ForgeWeb.{Endpoint, WorkerSocket}

  # A heartbeat on topic "phoenix" needs no join and no job. About 1 MB of newlines is one string
  # whose decode needs more than the default heap (230,000 newlines decode, 262,144 do not: 10 of 10
  # runs each), far enough past the edge not to flake.
  @frame Jason.encode!([
           nil,
           "1",
           "phoenix",
           "heartbeat",
           %{"pad" => String.duplicate("\n", 524_288)}
         ])

  # What the transport is handed. `:max_parse_heap_size` is the key this test is about: Phoenix copies it
  # from a socket's mount into the transport's options (its private `put_socket_opts/2`, which copies
  # `:auth_token` and `:max_channels_per_transport` too), so taking it here is what the mount does.
  defp options(path) do
    {^path, _module, mounted} = List.keyfind(Endpoint.__sockets__(), path, 0)

    [serializer: [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}]] ++
      Keyword.take(mounted, [:max_parse_heap_size])
  end

  defp connect(module, path, params, connect_info) do
    module.connect(%{
      endpoint: Endpoint,
      transport: :websocket,
      options: options(path),
      params: Map.put(params, "vsn", "2.0.0"),
      connect_info: connect_info
    })
  end

  test "the live socket closes on a message too heavy to decode" do
    {:ok, state} = connect(Phoenix.LiveView.Socket, "/live", %{}, %{})
    {:ok, state} = Phoenix.LiveView.Socket.init(state)

    assert {:stop, {:shutdown, :max_parse_heap_size}, _state} =
             Phoenix.LiveView.Socket.handle_in({@frame, [opcode: :text]}, state)
  end

  test "the worker socket decodes the same message from a machine that authenticated" do
    {:ok, worker, token} = Workers.create(%{provider: "local"})

    {:ok, state} =
      connect(
        WorkerSocket,
        "/worker",
        %{"worker_id" => worker.id},
        %{x_headers: [{"x-forge-worker-token", token}]}
      )

    {:ok, state} = WorkerSocket.init(state)

    assert {:reply, :ok, {:text, reply}, _state} =
             WorkerSocket.handle_in({@frame, [opcode: :text]}, state)

    assert [_, "1", "phoenix", "phx_reply", %{"status" => "ok"}] =
             reply |> IO.iodata_to_binary() |> Jason.decode!()
  end
end
