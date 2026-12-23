defmodule ForgeWorker.LinkTest do
  @moduledoc """
  The worker's end of the protocol, against a simulated platform: what it says on joining,
  what it does with an assignment, and what it keeps saying until it is acked.

  The harness is the seam's in-memory process, the checkout its in-memory one and the volume its
  strict in-memory one, so a job the link runs starts nothing. What needs the real thing is in
  `ForgeWorker.LinkE2ETest`.
  """

  use ForgeTest.Case, tier: :integration

  import Slipstream.SocketTest

  import ForgeWorker.Fixtures

  alias ForgeWorker.Link
  alias ForgeWorker.LinkTest.{CrashingHarness, RaisingHarness, RecordingSlice, UserSlice}

  @topic "worker:w-1"

  setup do
    ForgeWorker.Job.Proc.Memory.install()
    ForgeWorker.Checkout.Memory.install()
    ForgeWorker.Volume.Memory.install()
    ForgeWorker.Disk.Canned.install()

    origin =
      ForgeWorker.CheckoutFixtures.remote(%{"README.md" => "# Game\n"}, ["main", "ticket/1"])

    root = tmp_dir("root")

    # The store is a plug rather than a platform: what matters here is that the transcript is
    # uploaded to the key the assignment names, with the token it carries.
    test = self()

    ForgeTest.Config.put(:forge_worker, :req_options,
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)

        send(
          test,
          {:uploaded, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
           conn.query_string, body}
        )

        Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
      end
    )

    ForgeTest.Config.put(:forge_worker, :harness_opts,
      executable: stand_in_executable(:claude),
      claude_version: "9.9.9",
      codex_executable: stand_in_executable(:codex),
      codex_version: "9.9.9"
    )

    ForgeTest.Config.put(:forge_worker, :platform_url, "http://platform.test")
    stats_ms = ForgeTest.Config.get_env(:forge_worker, :stats_ms)

    on_exit(fn ->
      # A job outliving its test would carry on against directories that are about to go. Only
      # this test's: the supervisors are the application's, and other tests' jobs run in them.
      jobs =
        Task.Supervisor.children(ForgeWorker.TaskSupervisor) ++
          for {_, pid, _, _} <- DynamicSupervisor.which_children(ForgeWorker.Job.Supervisor),
              is_pid(pid),
              do: pid

      jobs
      |> Enum.filter(&(ForgeTest.Owner.owner(&1) == test))
      |> Enum.each(&Process.exit(&1, :kill))

      ForgeTest.Config.delete(:forge_worker, :req_options)
      ForgeTest.Config.delete(:forge_worker, :harness_opts)
      ForgeTest.Config.delete(:forge_worker, :platform_url)
      ForgeTest.Config.delete(:forge_worker, :extra_env)
      ForgeTest.Config.delete(:forge_worker, :harness)
      ForgeTest.Config.delete(:forge_worker, :heartbeat_ms)
      ForgeTest.Config.delete(:forge_worker, :refused_retry_ms)
      # Put back rather than deleted: the test config sets it long, and deleting it would leave
      # the five-second default for every test after this one.
      ForgeTest.Config.put(:forge_worker, :stats_ms, stats_ms)
      ForgeTest.Config.delete(:forge_worker, :slice)
      ForgeTest.Config.delete(:forge_worker, :slice_reporter)
      ForgeTest.Config.delete(:forge_worker, :token)
      ForgeTest.Config.delete(:forge_worker, :link)
    end)

    # No name: the link is registered under `ForgeWorker.Link` in a release, and a name is global
    # state. The lines the machine writes find it through the overlay (`ForgeWorker.Log`).
    client =
      start_supervised!(
        {Link,
         [
           name: nil,
           uri: "ws://localhost/worker/websocket",
           test_mode?: true,
           worker_id: "w-1",
           root: root
         ]}
      )

    ForgeTest.Config.put(:forge_worker, :link, client)

    %{client: client, origin: origin, root: root}
  end

  defp assignment(origin, opts \\ []) do
    if scenario = Keyword.get(opts, :scenario) do
      harness = ForgeTest.Config.get_env(:forge_worker, :harness_opts, [])
      ForgeTest.Config.put(:forge_worker, :harness_opts, harness)
      env = [{"FAKE_SCENARIO", scenario} | Keyword.get(opts, :env, [])]
      ForgeTest.Config.put(:forge_worker, :extra_env, env)
    end

    %{
      "job_id" => Keyword.get(opts, :job_id, uuid()),
      "spec" => spec() |> ForgeCore.Job.Spec.to_json() |> Jason.decode!(),
      "resume_session" => Keyword.get(opts, :resume_session),
      "wall_clock_ms" => 10_000,
      "git" => %{"url" => origin, "branch" => "ticket/1", "base" => nil},
      "store" => %{
        "transcript_key" => "job/j1/transcript-1.jsonl",
        "transcript_token" => "put-token"
      }
    }
  end

  # Every push from the client is a blocking call that a matching assert_push answers, so a
  # test that waits for one message has to consume the ones before it. A job pushes an event
  # per harness line before its result.
  defmacrop take_push(until) do
    quote do
      Enum.reduce_while(1..50, [], fn _i, seen ->
        assert_push(@topic, name, payload, ref, 5_000)
        Process.put(:last_push_ref, ref)

        if name == unquote(until),
          do: {:halt, {payload, Enum.reverse(seen)}},
          else: {:cont, [{name, payload} | seen]}
      end)
    end
  end

  defp last_push_ref, do: Process.get(:last_push_ref)

  # What the job's user went through, oldest first: `UserSlice`'s reports.
  defp user_story(acc \\ []) do
    receive do
      {:user, event} -> user_story([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A store that answers every request the same way, and not with what was asked for.
  defp store_answers(status, body) do
    ForgeTest.Config.put(:forge_worker, :req_options,
      plug: fn conn -> Plug.Conn.send_resp(conn, status, body) end
    )
  end

  test "it joins its own topic, reporting what it is running and what it has", %{client: client} do
    connect_and_assert_join(client, @topic, %{"running" => [], "memory_total" => budget}, :ok)
    assert budget > 0

    assert_push(@topic, "ready", %{"memory_budget" => ^budget, "cores" => cores})
    assert cores > 0
  end

  # What is speaking, in the join, because the platform decides there — before any work — whether
  # it will talk to this machine at all (`docs/design/worker-channel.md` § Versions).
  test "the join says which protocol and which release is speaking", %{client: client} do
    connect_and_assert_join(client, @topic, payload, :ok)

    assert payload["protocol"] == ForgeCore.WorkerProtocol.current()
    assert payload["release"] == to_string(Application.spec(:forge_worker, :vsn))

    # Not in the Nix store, so no build: absent rather than null, like `cores`.
    refute Map.has_key?(payload, "build")

    # Said by every worker: a platform that heard nothing would treat the machine as Linux, which
    # is only right when it is one (`docs/design/worker-channel.md` § Protocol 20).
    assert payload["os"] == "linux"
  end

  @tag :tmp_dir
  test "a Windows release is named by the BUILD file beside forge-job.exe, and Linux never reads it",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "BUILD"), "3f9c41a71e0b\r\n")

    # Linux: nothing in a folder is a build; only a store path is.
    assert Link.build(dir) == nil

    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    assert Link.build(dir) == "3f9c41a71e0b"

    # Anything else in it is no build, never a guess.
    for text <- ["", "short", "NOT-A-BUILD-ID", "3f9c41a71e0b0"] do
      File.write!(Path.join(dir, "BUILD"), text)
      assert Link.build(dir) == nil, inspect(text)
    end

    File.rm!(Path.join(dir, "BUILD"))
    assert Link.build(dir) == nil
  end

  test "a release in the Nix store is named by the first twelve characters of its hash" do
    hash = "8rh57whmgk6mxxxxxxxxxxxxxxxxxxxx"

    assert Link.build(~c"/nix/store/#{hash}-forge-worker-0.2.1") == "8rh57whmgk6m"
    assert Link.build("/nix/store/#{hash}-forge-worker-0.2.1") == "8rh57whmgk6m"

    # Anything else is no build at all, never a guess from a path that merely looks like one.
    assert Link.build("/usr/lib/forge_worker") == nil
    assert Link.build("/nix/store/short-forge-worker") == nil
    assert Link.build("/home/me/nix/store/#{hash}-forge-worker") == nil

    # The Erlang a `mix` run starts from is in the store too, and is not this worker's build.
    assert Link.build("/nix/store/#{hash}-erlang-28.5.0.6/lib/erlang") == nil
  end

  describe "what ready says about the gate's other two dimensions" do
    setup %{root: root} do
      previous = {
        ForgeTest.Config.get_env(:forge_worker, :cores),
        ForgeTest.Config.get_env(:forge_worker, :accepts)
      }

      on_exit(fn ->
        {cores, accepts} = previous
        restore(:cores, cores)
        restore(:accepts, accepts)
      end)

      ForgeTest.Config.delete(:forge_worker, :cores)
      ForgeTest.Config.delete(:forge_worker, :accepts)
      %{socket: Slipstream.Socket.assign(Slipstream.Socket.new(), %{root: root})}
    end

    defp restore(key, nil), do: ForgeTest.Config.delete(:forge_worker, key)
    defp restore(key, value), do: ForgeTest.Config.put(:forge_worker, key, value)

    test "a machine that restricts itself says so", %{socket: socket} do
      ForgeTest.Config.put(:forge_worker, :cores, 4)
      ForgeTest.Config.put(:forge_worker, :accepts, ["command"])

      assert %{"cores" => 4, "accepts" => ["command"]} = Link.ready_payload(socket)
    end

    # What a Windows machine found of its tools goes in `ready` as it stands; a machine that found
    # nothing (every Linux one) sends no key at all, and the platform reads that as no problem.
    test "ready carries the prerequisites a machine found, and a machine that found none no key",
         %{socket: socket} do
      refute Map.has_key?(Link.ready_payload(socket), "prerequisites")

      entries = [
        %{"name" => "git lfs", "version" => "3.1.4", "minimum" => "3.4", "problem" => "old"}
      ]

      ForgeWorker.Config.remember(:prerequisites, entries)

      assert %{"prerequisites" => ^entries} = Link.ready_payload(socket)
    end

    # Criterion 17c: only Claude Code runs on Windows, so a Codex job is never placed there.
    test "Codex is offered on Linux and never on Windows", %{socket: socket} do
      ForgeTest.Config.put(:forge_worker, :memory_budget, 1_000_000_000)

      drivers = fn ->
        for offer <- Link.ready_payload(socket)["harnesses"], do: offer["driver"]
      end

      assert drivers.() == ["claude_code", "codex"]

      ForgeTest.Config.put(:forge_worker, :host_os, :windows)

      assert drivers.() == ["claude_code"]
    end

    # The key is *absent*, not null. The platform reads a missing key as "takes anything" and a
    # missing core count as "do not gate me on cores"; sending nulls would mean the same thing
    # only as long as nobody wrote `Map.has_key?` on the other side.
    test "a machine that restricts itself in neither way says neither", %{socket: socket} do
      payload = Link.ready_payload(socket)

      refute Map.has_key?(payload, "accepts")
      assert Map.has_key?(payload, "cores")
    end

    # Memory is always sent, because there not knowing is itself an instruction: a worker that
    # cannot measure its own memory offers nothing and the platform assigns it nothing. The two
    # dimensions are deliberately not symmetric — see `ForgeWorker.Config.cores/0`.
    test "memory is reported whatever it is", %{socket: socket} do
      ForgeTest.Config.put(:forge_worker, :memory_budget, 0)
      on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :memory_budget) end)

      assert %{"memory_budget" => 0} = Link.ready_payload(socket)
    end

    # The machine's Claude Code install-or-update attempt rides the harness map, which is the
    # whole of what reaches the operator: nothing else on the wire carries it
    # (`docs/design/worker-tier.md` § Updating a worker).
    test "the update attempt's status rides the harness map", %{socket: socket, root: root} do
      File.write!(
        Path.join(root, "claude-code-update.json"),
        ~s|{"outcome":"failed","error":"curl: (6) could not resolve host"}|
      )

      assert %{"harness" => %{"update" => update}} = Link.ready_payload(socket)
      assert update == %{"outcome" => "failed", "error" => "curl: (6) could not resolve host"}
    end

    # Absent, not null, exactly as `accepts` is: an image older than the unit attempted no update
    # and has nothing to say, and the page draws nothing for a machine that says nothing.
    test "a machine that attempted no update says nothing about one", %{socket: socket} do
      assert %{"harness" => harness} = Link.ready_payload(socket)

      refute Map.has_key?(harness, "update")
    end
  end

  # `seeds` and `root` are the rest of the self-report and both were asserted only as an empty
  # list on a machine that had nothing — which an omitted key matches just as well. The seeds
  # are what make a worker worth reusing for a project (docs/design/worker-channel.md § Topic),
  # and they are reported twice, in `join` and again in `ready`, because the two are minutes
  # apart on a real machine and a rejoin re-reads them.
  test "join and ready both name the seeds this machine holds, and where they live", context do
    %{client: client, root: root} = context
    key = "seed/demo/sha256-abc"
    File.mkdir_p!(ForgeWorker.Job.Seed.path(root, key))

    connect_and_assert_join(client, @topic, %{"seeds" => [^key], "root" => ^root}, :ok)
    assert_push(@topic, "ready", %{"seeds" => [^key], "root" => ^root})
  end

  # The timers are started at the first join and never again. They used to be started at every
  # join, so each reconnect added another heartbeat — each a write to the row — for the life of
  # the machine.
  test "a rejoin does not start a second heartbeat", %{client: client} do
    ForgeTest.Config.put(:forge_worker, :heartbeat_ms, 100)

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    send(client, topic_closed(@topic))
    assert_join(@topic, %{}, :ok, 2_000)
    assert_push(@topic, "ready", %{})

    # One timer beats five times in half a second and two beat ten. Counted with room either
    # side, because a timer's first tick is not aligned with the window.
    assert heartbeats_within(500) <= 7
  end

  defp heartbeats_within(ms) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> deadline - System.monotonic_time(:millisecond) end)
    |> Enum.reduce_while(0, fn
      left, count when left <= 0 ->
        {:halt, count}

      left, count ->
        receive do
          {:"$gen_call", from,
           {:__slipstream_command__,
            %Slipstream.Commands.PushMessage{topic: @topic, event: "heartbeat"}}} ->
            GenServer.reply(from, inspect(make_ref()))
            {:cont, count + 1}
        after
          left -> {:halt, count}
        end
    end)
  end

  describe "a platform that refuses it" do
    # One line and minutes, not Slipstream's own backoff: that settles at ten seconds, and only a
    # deploy changes the answer (`docs/design/worker-channel.md` § Versions).
    test "an unaccepted protocol is asked about again in minutes, not seconds", %{
      client: client,
      root: root
    } do
      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 1_500)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          connect_and_assert_join(
            client,
            @topic,
            %{},
            {:error, %{"reason" => "protocol", "protocol" => 1, "minimum" => 2, "current" => 3}}
          )

          # Slipstream would have asked again 100ms later.
          refute_join(@topic, %{}, 1_000)
        end)

      assert log =~ "refused this worker's protocol #{ForgeCore.WorkerProtocol.current()}"
      assert log =~ "it accepts 2–3"

      # And it does ask again, once the wait is up, with its self-report as it is *now* — a seed
      # that arrived during the wait is in it, not the one the refused join carried.
      key = "seed/demo/sha256-new"
      File.mkdir_p!(ForgeWorker.Job.Seed.path(root, key))

      assert_join(@topic, %{"protocol" => _, "seeds" => [^key]}, :ok, 2_000)
      assert_push(@topic, "ready", %{})
    end

    # A reconnect while refused joins afresh and is refused afresh, which schedules its own retry.
    # The one before it must not also fire: every reconnect — every platform deploy — would add
    # another refused join and log line every few minutes, for as long as the machine is refused.
    test "a reconnect while refused leaves one retry, not two", %{client: client} do
      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 1_500)
      refused = {:error, %{"reason" => "protocol", "minimum" => 2, "current" => 3}}

      ExUnit.CaptureLog.capture_log(fn ->
        connect_and_assert_join(client, @topic, %{}, refused)

        disconnect(client, :closed)
        connect_and_assert_join(client, @topic, %{}, refused)

        # The latest refusal's retry, refused again: that schedules the next one, minutes out.
        assert_join(@topic, %{}, refused, 3_000)

        # The first refusal's retry would land here.
        refute_join(@topic, %{}, 1_200)
      end)
    end

    test "a retired machine is asked about in minutes too", %{client: client} do
      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 60_000)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          connect_and_assert_join(client, @topic, %{}, {:error, %{"reason" => "destroyed"}})
          refute_join(@topic, %{}, 1_000)
        end)

      assert log =~ "retired this machine"
    end

    # Any other refusal is Slipstream's to retry: an `already_connected` is a stale channel of
    # this machine's own that is gone in a moment.
    test "any other refusal is retried as before", %{client: client} do
      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 60_000)

      connect_and_assert_join(client, @topic, %{}, {:error, %{"reason" => "already_connected"}})
      assert_join(@topic, %{}, :ok, 2_000)
    end
  end

  # `ready` is the message that says what this machine can offer: its memory, and its harness.
  # Nothing about an account — a machine holds none — and, said by the link rather than the
  # harness, that this release takes a job's credential from the assignment, which is what the
  # platform gates on (`docs/design/credentials.md` § What a worker offers now).
  test "ready reports the harness, its capabilities, and that it takes a job's credential", %{
    client: client
  } do
    connect_and_assert_join(client, @topic, %{}, :ok)

    assert_push(@topic, "ready", %{"harness" => harness})

    assert harness["driver"] == "claude_code"
    assert harness["version"] == "9.9.9"
    assert harness["credential"] == "per_job"
    # Levels and aliases are what the platform's dropdowns are made of; the probe's answer must
    # reach the wire whole.
    assert harness["efforts"] == ~w(low medium high xhigh max)
    assert harness["aliases"] == ~w(opus sonnet haiku fable)
    refute Map.has_key?(harness, "login")
    refute Map.has_key?(harness, "models")

    # Computed since the first worker and never told to anyone until the probe existed.
    assert harness["capabilities"]["streaming_input"] == true
  end

  # The rescue around the whole of `harness_offer/0`: `ClaudeCode.probe/1` swallows its own
  # failures, so only a driver that genuinely raises — a new one, a bad option, a bug — gets
  # there. It still says which driver this is and that it takes a job's credential, because a
  # platform that heard neither would give it no agent job at all.
  test "a harness whose probe raises does not stop this machine going ready", %{client: client} do
    ForgeTest.Config.put(:forge_worker, :harness, RaisingHarness)

    connect_and_assert_join(client, @topic, %{}, :ok)

    assert_push(@topic, "ready", %{"harness" => harness})
    assert harness == %{"driver" => "raising", "credential" => "per_job"}
  end

  test "a dropped connection is retried rather than fatal", %{client: client} do
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    disconnect(client, :closed)

    # A worker boots minutes before anyone dials it back, and it is destroyed and recreated
    # several times a day: losing the connection is the normal case, not the exceptional one.
    # This link used to die on the first one and take the release with it.
    # A call the link answers after it has dealt with the disconnect: it is alive, or this exits.
    _ = :sys.get_state(client)
    assert Process.alive?(client)
    assert Link.unacked(client) == []
  end

  # A transcript the store will not take is not worth the job: the token may have lapsed
  # (`docs/design/storage.md` § Serving) or the store may be down, and the outcome is what the
  # engine acts on. The result arrives without a transcript key rather than not at all.
  test "a transcript the store refuses does not cost the job its result", context do
    %{client: client, origin: origin} = context

    ForgeTest.Config.put(:forge_worker, :req_options,
      plug: fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"error" => %{"reason" => "expired_token"}})
      end
    )

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    assert result["outcome"] == "converged"
    assert result["transcript"] == nil
  end

  # `docs/design/git-hosting.md` § Non-fast-forward on a ticket branch: the squash belongs to a
  # state that declares `changeset`. A state that declares none — `reviewing`, whose output is its
  # report — works in a scratch tree, and whatever is left in it when the run ends is nobody's
  # work. Ticket 3: a review killed mid-mutation had its broken tree committed and pushed, and
  # the branch is what merges.
  describe "a state whose produces holds no changeset" do
    defp reviewing(origin, opts) do
      origin
      |> assignment(Keyword.merge([env: [{"FAKE_DOC", "report.md"}]], opts))
      |> put_in(["spec", "produces"], ["report.md"])
    end

    # The template is the other way the same tree reaches the branch: the ticket's next job
    # starts from it and, if it declares a changeset, commits what it inherited. Promoting a
    # scratch tree would launder a mutation into the next run's `add -A`.
    test "does not keep its scratch tree as the ticket's template", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = reviewing(origin, scenario: "leaves_dirty")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, _events} = take_push("result")

      refute File.dir?(Path.join([root, "volumes", "ticket", "1"]))
    end
  end

  # `docs/design/commands.md`: a command is checked out at its commit, runs the script its spec
  # carries, and reports its status and where its log went — and pushes nothing.
  describe "a command" do
    defp command_assignment(origin, script) do
      at = ForgeWorker.CheckoutFixtures.remote_head(origin, "ticket/1")

      job_id = uuid()

      spec = %ForgeCore.Job.Spec{
        job_id: job_id,
        kind: :command,
        branch: "ticket/1",
        commit: at,
        command: %{
          "name" => "build",
          "args" => ["--all"],
          "script" => script,
          "at" => at,
          "timeout_ms" => 10_000
        }
      }

      %{
        "job_id" => job_id,
        "kind" => "command",
        "spec" => spec |> ForgeCore.Job.Spec.to_json() |> Jason.decode!(),
        "wall_clock_ms" => 10_000,
        "git" => %{"url" => origin, "branch" => "ticket/1", "base" => nil},
        "store" => %{"log_key" => "job/#{job_id}/log-1.txt", "log_token" => "log-token"}
      }
    end

    test "a commit that is not one is refused before anything runs", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\necho ran\n")
      job = put_in(job, ["spec", "command", "at"], "HEAD~1; rm -rf /")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("failed")
      assert reason =~ "not_a_commit"
    end

    # A sha is forty hex digits and then the end of the string: `$` let one more newline through.
    test "a commit with a trailing newline is refused as not one", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\necho ran\n")
      job = update_in(job, ["spec", "command", "at"], &(&1 <> "\n"))
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("failed")
      assert reason =~ "not_a_commit"
    end

    # **A command is given no MCP server**, even if its assignment carried a token: forge's MCP
    # door is for an agent and a chat, and a command's environment is composed by
    # `Job.Command`, which neither names the two addresses nor writes a config.
    test "is given no MCP address and no MCP config", context do
      %{client: client, origin: origin, root: root} = context
      ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        origin |> command_assignment("#!/bin/sh\necho ran\n") |> put_in(["git", "token"], "tok")

      push(client, @topic, "assign", job)

      # The slice is what the process is given: asserted when it starts, not after the run ends.
      assert_receive {:slice, slice}
      refute List.keymember?(slice.env, "FORGE_MCP_URL", 0)
      refute List.keymember?(slice.env, "FORGE_API_URL", 0)

      refute File.exists?(
               Path.join([root, "jobs", job["spec"]["job_id"], "home", ".forge-mcp.json"])
             )
    end
  end

  # `docs/design/worker-tier.md` § The command copy: a command whose definition says its exit status
  # keeps its build leaves the ticket's tree on this machine, and the ticket's next command starts
  # from it.
  describe "a command's warm build" do
    @warm_ticket "5f0a6d1e-0000-4000-8000-000000000001"

    defp ready(context) do
      connect_and_assert_join(context.client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
    end

    test "an explore message is answered on the channel, as the machine that was asked",
         context do
      %{client: client} = context
      ready(context)

      push(client, @topic, "explore", %{
        "ref" => "ref-1",
        "op" => "list",
        "ticket" => @warm_ticket,
        "copy" => uuid(),
        "path_b64" => ""
      })

      {reply, _before} = take_push("explored")
      assert reply == %{"ref" => "ref-1", "error" => "no_copy"}
    end
  end

  # `docs/design/worker-tier.md` § A machine whose systemd stops answering, as the link carries it:
  # the platform is told, the jobs here are stopped and reported to nobody, nothing new is started,
  # and the platform's answer decides the reboot — with the machine's own say on top.
  # A machine stopping for an update (`docs/design/worker-tier.md` § Updating a permanent machine).
  # The test process is `ForgeWorker.Update`: it hears what the link would tell it.
  describe "stopping for an update" do
    setup do
      ForgeTest.Config.put(:forge_worker, :update, self())
      :ok
    end

    @target %{
      "build" => "newnewnewnew",
      "version" => "0.23.0",
      "repository" => "ghcr.io/example/forge-worker-image",
      "digest" => "sha256:" <> String.duplicate("a", 64),
      "raw_sha256" => String.duplicate("b", 64),
      "raw_size" => 1000
    }

    test "says which jobs it will hibernate before it stops one, and they hibernate for the update",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment(origin, scenario: "hang")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {_payload, _seen} = take_push("event")

      send(client, {:update_pause, nil})

      # The platform puts back in the queue whatever is running here and not named, so the names
      # come first; only then does anything stop.
      {%{"step" => "pausing", "jobs" => [^job_id], "chats" => []}, before} = take_push("update")
      assert Enum.all?(before, fn {name, _payload} -> name == "event" end)

      {%{"job_id" => ^job_id, "reason" => reason, "commit" => commit}, _events} =
        take_push("hibernated")

      assert reason == "update"
      assert String.length(commit) == 40
    end

    test "a job cancelled by its ticket while it is not pausing still says cancelled", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment(origin, scenario: "hang")
      push(client, @topic, "assign", job)
      {_payload, _seen} = take_push("event")
      push(client, @topic, "cancel", %{"job_id" => job["job_id"], "reason" => "ticket_cancelled"})

      assert {%{"reason" => "cancelled"}, _events} = take_push("hibernated")
    end

    # What each model used crosses the channel with the turn's tokens, for the platform to keep on
    # the run (`job_runs.models`).
    test "a conversation's turn reports what each model used", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      push(client, @topic, "assign", chat(origin))
      {%{"turn" => 1, "harness" => harness}, _before} = take_push("turn")

      # The fake chat's result: 100 fresh input and 40 output, by the one model it names.
      harness = harness |> Jason.encode!() |> Jason.decode!()

      assert %{"fake-model" => %{"input" => 100, "output" => 40}} = harness["models"]
      assert harness["tokens"]["output"] == 40
    end

    test "ends a conversation after its turn, for the update, so the person can reopen it",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _before} = take_push("turn")

      send(client, {:update_pause, nil})
      {%{"step" => "pausing", "jobs" => [], "chats" => [^job_id]}, _before} = take_push("update")

      # Not cancelled: a chat is told to end, and it ends with the reason that says why.
      {%{"job_id" => ^job_id, "reason" => "update"}, _before} = take_push("hibernated")
    end

    test "does not name a job whose runner has not started among what resumes", context do
      %{client: client} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # Assigned and not yet started: there is nothing of it to commit, upload or hibernate, and
      # naming it would tell the platform to wait for a `hibernated` that cannot come.
      :sys.replace_state(client, fn state ->
        job = %{kind: :workflow, runner: nil}
        %{state | assigns: %{state.assigns | jobs: Map.put(state.assigns.jobs, "unstarted", job)}}
      end)

      send(client, {:update_pause, nil})
      assert_push(@topic, "update", %{"step" => "pausing", "jobs" => [], "chats" => []})
    end

    test "is drained at once when nothing was running", context do
      %{client: client} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      send(client, {:update_pause, nil})
      assert_push(@topic, "update", %{"step" => "pausing", "jobs" => []})
      assert_receive {:"$gen_cast", :drained}, 2_000
    end

    test "tells the update what the platform says, in the join reply and in a message", context do
      %{client: client} = context
      connect_and_assert_join(client, @topic, %{}, {:ok, %{"update" => @target}})
      assert_push(@topic, "ready", %{})
      assert_receive {:"$gen_cast", {:told, @target, []}}, 2_000
      assert_receive {:"$gen_cast", :accepted}, 2_000

      push(client, @topic, "update", %{"target" => nil, "requested_by" => nil})
      assert_receive {:"$gen_cast", {:told, nil, [requested_by: nil]}}, 2_000

      push(client, @topic, "update", %{"target" => @target, "requested_by" => "ada"})
      assert_receive {:"$gen_cast", {:told, @target, [requested_by: "ada"]}}, 2_000
    end

    test "carries what the update has to say of itself in its join", context do
      %{client: client} = context
      ForgeWorker.Config.remember({ForgeWorker.Update, :snapshot}, %{"unable" => "layout"})
      on_exit(fn -> ForgeWorker.Config.forget({ForgeWorker.Update, :snapshot}) end)

      disconnect(client, :closed)
      connect_and_assert_join(client, @topic, %{"update" => %{"unable" => "layout"}}, :ok)
    end
  end

  describe "an unhealthy machine" do
    defp health(%{client: client}, managed, link \\ nil) do
      test = self()
      link = link || client

      health =
        start_supervised!(
          {ForgeWorker.Health,
           name: nil,
           link: link,
           probe_ms: nil,
           managed: fn -> managed end,
           reboot: fn ->
             send(test, :rebooted)
             :ok
           end}
        )

      ForgeTest.Config.put(:forge_worker, :health, health)
      health
    end

    @why "systemd-run could not reach PID 1: Failed to start transient service unit: " <>
           "Connection timed out"

    # A worker that restarted its link, or joined again, is still unhealthy: its join says so —
    # which is what keeps the platform's mark — and the report goes again until it is acked. The
    # health process here told a link that is not this one, as it would have told the link that
    # crashed: this one hears of it only by asking, at its join.
    test "says so in its join, and reports it after the join", context do
      %{client: client} = context
      health = health(context, true, :a_link_that_is_gone)
      ForgeWorker.Health.unreachable(@why, health)

      connect_and_assert_join(client, @topic, %{"unhealthy" => @why}, :ok)
      assert_push(@topic, "ready", %{})
      {%{"reason" => @why}, _before} = take_push("unhealthy")
    end

    # Abandoned between its assignment and its runner — the window of a clone, held still here —
    # and stopped the moment the runner exists: the platform put it back in the queue already.
    test "stops a job it abandoned before the job had a runner, once it has one", context do
      %{client: client} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      :sys.replace_state(client, fn socket ->
        put_in(socket.assigns.jobs["j-1"], %{runner: nil, kind: :command, attempt: 1, started: 0})
      end)

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")

      send(client, {:runner, "j-1", self()})
      assert_receive {:"$gen_cast", :cancel}, 10_000
    end

    test "a healthy machine's join says nothing of it", context do
      %{client: client} = context
      health(context, true)

      connect_and_assert_join(client, @topic, join, :ok)
      refute Map.has_key?(join, "unhealthy")
    end
  end

  # `docs/design/worker-tier.md` § The job slice: the worker refuses a ceiling too small to run in,
  # whatever the platform sent — the last place one can be kept from systemd, where two bytes made
  # a machine's PID 1 stop answering. Ended at once, as an error naming both figures.
  describe "a ceiling below the minimum" do
    @minimum 536_870_912

    defp with_ceiling(job, bytes),
      do: Map.put(job, "slice", %{"memory_max" => bytes, "cpu_weight" => 100})

    test "the minimum itself runs", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> assignment() |> with_ceiling(@minimum)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _pushed} = take_push("result")
      assert result["outcome"] == "converged"
    end

    test "a byte below it is refused, and so is a ceiling that is not a number", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # Each names the ceiling and the minimum (`docs/design/worker-tier.md` § The job slice).
      for {ceiling, says} <- [
            {@minimum - 1, "ceiling of 536870911 B is below the 512 MiB minimum"},
            {"2GiB",
             ~s(ceiling "2GiB" is not a number of bytes, and the least a job can run in is ) <>
               "the 512 MiB minimum"},
            {0, "ceiling of 0 bytes is below the 512 MiB minimum"}
          ] do
        job = origin |> assignment() |> with_ceiling(ceiling)
        job_id = job["job_id"]
        push(client, @topic, "assign", job)

        {%{"job_id" => ^job_id, "result" => result}, _pushed} = take_push("result")
        assert result["outcome"] == "error"
        assert result["reason"] =~ says
      end
    end

    test "a command is refused the same way", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> command_assignment("#!/bin/sh\necho ran\n") |> with_ceiling(2)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _pushed} = take_push("result")
      assert %{"outcome" => "error", "exit_status" => nil} = result
      assert result["reason"] =~ "below the 512 MiB minimum"
    end

    # A chat can only fail, and that is what it does: it never had a process to hibernate.
    test "a chat fails, with the same reason", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job_id = uuid()

      job =
        with_ceiling(
          %{
            "job_id" => job_id,
            "kind" => "chat",
            "spec" =>
              spec()
              |> Map.put(:job_id, job_id)
              |> ForgeCore.Job.Spec.to_json()
              |> Jason.decode!(),
            "git" => %{"url" => "/nowhere", "branch" => "chat/" <> job_id}
          },
          2
        )

      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id, "reason" => reason}, _pushed} = take_push("failed")
      assert reason =~ "memory ceiling of 2 B is below the 512 MiB minimum"
      assert ForgeWorker.Job.Conversation.whereis(job_id) == nil
    end
  end

  # `docs/design/claude-code-events.md` § Resume: the session a resume needs is a file in the
  # harness's `HOME`, carried between machines through the store. `session` in the fake CLI keeps
  # one where Claude Code does and reads it back on `--resume` — from any project directory, and
  # with nothing there exits before `init`, as measured.
  describe "the harness session" do
    @session ~s({"type":"user","sessionId":"sess-42","parentUuid":null,"uuid":"u1","message":{"content":"remember PELICAN"}}\n)
    # What a process that spent 9.0 leaves at its end, and a file uploaded after it holds.
    @spent_nine @session <>
                  ~s({"type":"cost-state","sessionId":"sess-42","totalCostUSD":9.0}\n)

    # A store that serves `files` by path and records every upload.
    defp store_serving(files) do
      test = self()

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn ->
          case {conn.method, Map.fetch(files, conn.request_path)} do
            {"GET", {:ok, body}} ->
              Plug.Conn.send_resp(conn, 200, body)

            {"GET", :error} ->
              Plug.Conn.send_resp(conn, 404, "no such key")

            _put ->
              {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)
              auth = Plug.Conn.get_req_header(conn, "authorization")
              send(test, {:uploaded, conn.request_path, auth, conn.query_string, body})
              Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
          end
        end
      )
    end

    # One job id for the assignment and its spec, as the platform sends them: the job directory
    # the runner prepares and the one the link reads the session back from are the same.
    defp session_job(origin, extra \\ %{}, env \\ []) do
      job = assignment(origin, scenario: "session", env: env)
      job = put_in(job, ["spec", "job_id"], job["job_id"])

      job
      |> put_in(["store", "session_prefix"], "job/#{job["job_id"]}/session-abc/")
      |> put_in(["store", "session_token"], "session-token")
      |> Map.merge(extra)
    end

    defp carried(version \\ "9.9.9", cost \\ nil),
      do: %{
        "key" => "job/j0/session-x/1.jsonl",
        "token" => "get",
        "id" => "sess-42",
        "version" => version,
        "cost_usd" => cost
      }

    defp run_job(client, job) do
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")
      result
    end

    defp job_file(root, job, name), do: File.read!(Path.join([root, "jobs", job["job_id"], name]))

    defp uploaded_paths(acc \\ []) do
      receive do
        {:uploaded, path, _auth, _q, _body} -> uploaded_paths([path | acc])
      after
        0 -> acc
      end
    end

    setup %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      :ok
    end

    test "a run uploads its session under the assignment's prefix, and says what wrote it",
         context do
      %{client: client, origin: origin} = context
      store_serving(%{})
      job = session_job(origin)

      result = run_job(client, job)

      key = "job/#{job["job_id"]}/session-abc/1.jsonl"
      assert result["harness"]["session_blob"] == key
      assert result["harness"]["session_id"] == "sess-42"
      assert result["harness"]["version"] == "9.9.9"

      assert_receive {:uploaded, "/store/" <> ^key, ["Bearer session-token"], _q, body}
      assert body =~ ~s("sessionId":"sess-42")
    end

    test "a run with nowhere to put its session keeps it to itself", context do
      %{client: client, origin: origin} = context
      store_serving(%{})
      job = origin |> session_job() |> Map.update!("store", &Map.drop(&1, ["session_prefix"]))

      result = run_job(client, job)

      refute Map.has_key?(result["harness"], "session_blob")
      refute Enum.any?(uploaded_paths(), &String.contains?(&1, "/session-"))
    end

    # The machine never ran this job: without the carried file there is nothing to resume.
    test "a resume on another machine restores the carried session", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})
      job = session_job(origin, %{"resume_session" => "sess-42", "session" => carried()})

      result = run_job(client, job)

      assert result["documents"]["plan.md"]["raw"] =~ "Remembered PELICAN."
      assert job_file(root, job, "fake-args.txt") =~ "--resume sess-42"
      assert job_file(root, job, "prompt.md") =~ "# Continue this job"
    end

    test "a new attempt that came back forks its predecessor's session", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      job =
        origin
        |> session_job(%{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session" => carried()
        })
        |> put_in(["spec", "attempt"], 2)

      result = run_job(client, job)

      assert result["harness"]["session_id"] == "sess-42-fork"
      assert result["documents"]["plan.md"]["raw"] =~ "Remembered PELICAN."
      assert job_file(root, job, "fake-args.txt") =~ "--resume sess-42 --fork-session"
      assert job_file(root, job, "prompt.md") =~ "# A new attempt of"
    end

    # `docs/measurements.md` § Session resume: the harness's total starts from what the restored
    # file's last `cost-state` says, so the result reports the run's own and the session's total
    # beside it.
    test "a fork reports what it spent, not what its predecessor's session had", context do
      %{client: client, origin: origin} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @spent_nine})

      job =
        session_job(origin, %{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session" => carried("9.9.9", 9.0)
        })

      harness = run_job(client, job)["harness"]

      assert_in_delta harness["cost_usd"], 0.01, 1.0e-9
      assert_in_delta harness["session_cost_usd"], 9.01, 1.0e-9
    end

    # A session that is not restored is a cold start whose total starts from nothing, so there is
    # nothing to take off it: not the file's `cost-state`, which the harness never reads here, and
    # not the figure the platform kept.
    test "a resume dropped because the file is not the session's own takes nothing off the cost",
         context do
      %{client: client, origin: origin} = context

      store_serving(%{
        "/store/job/j0/session-x/1.jsonl" =>
          ~s({"type":"system","subtype":"init","session_id":"sess-42"}\n) <>
            ~s({"type":"cost-state","sessionId":"sess-42","totalCostUSD":9.0}\n)
      })

      job =
        session_job(origin, %{"resume_session" => "sess-42", "session" => carried("9.9.9", 9.0)})

      harness = run_job(client, job)["harness"]

      assert_in_delta harness["cost_usd"], 0.01, 1.0e-9
      assert_in_delta harness["session_cost_usd"], 0.01, 1.0e-9
    end

    # The baseline is the file's, not the figure that crossed the wire: a session uploaded while
    # its process ran holds no `cost-state` for it, and the harness then carries nothing.
    test "a resume of a file with no cost-state takes nothing off, whatever was reported",
         context do
      %{client: client, origin: origin} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      job =
        session_job(origin, %{"resume_session" => "sess-42", "session" => carried("9.9.9", 9.0)})

      harness = run_job(client, job)["harness"]

      assert_in_delta harness["cost_usd"], 0.01, 1.0e-9
      assert_in_delta harness["session_cost_usd"], 0.01, 1.0e-9
    end

    # An extension after a token stop: the killed run's `cost-state` is in the file, and no figure
    # was kept for it.
    test "an extension takes the killed run's total off, though none was reported", context do
      %{client: client, origin: origin} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @spent_nine})

      job = session_job(origin, %{"resume_session" => "sess-42", "session" => carried()})

      harness = run_job(client, job)["harness"]

      assert_in_delta harness["cost_usd"], 0.01, 1.0e-9
      assert_in_delta harness["session_cost_usd"], 9.01, 1.0e-9
    end

    # A fork is told its output directory is empty. Run again on the machine that lost it, what
    # the lost run left there is not this run's.
    test "a fork run again where it ran before starts with nothing in out/", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      job =
        origin
        |> session_job(%{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session" => carried()
        })
        |> put_in(["spec", "attempt"], 2)

      stale = Path.join([root, "jobs", job["job_id"], "out", "stale.md"])
      File.mkdir_p!(Path.dirname(stale))
      File.write!(stale, "left by the run that was lost\n")

      result = run_job(client, job)

      assert result["documents"]["plan.md"]["raw"] =~ "Remembered PELICAN."
      refute File.exists?(stale)
    end

    # `docs/measurements.md` § Session resume: Claude Code reads a session another release wrote,
    # so an update between two runs of a job does not send it cold, and a session recorded with
    # no version is not refused either.
    test "a session written by another version of the CLI is restored", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      for version <- ["1.0.0", nil] do
        job =
          session_job(origin, %{"resume_session" => "sess-42", "session" => carried(version)})

        result = run_job(client, job)

        assert result["documents"]["plan.md"]["raw"] =~ "Remembered PELICAN."
        assert job_file(root, job, "fake-args.txt") =~ "--resume sess-42"
        assert job_file(root, job, "prompt.md") =~ "# Continue this job"
      end
    end

    # `docs/design/workflow-grammar-v1.md` § How a return starts: an attempt told to carry a session on
    # (`session_required`) never starts cold, and ends as an error that says so with nothing started.
    test "a carried start whose session is not the file's own ends as an error, with no harness",
         context do
      %{client: client, origin: origin, root: root} = context

      store_serving(%{
        "/store/job/j0/session-x/1.jsonl" =>
          ~s({"type":"system","subtype":"init","session_id":"sess-42"}\n)
      })

      job =
        session_job(origin, %{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session_required" => true,
          "session" => carried()
        })

      result = run_job(client, job)

      assert result["outcome"] == "error"

      assert result["reason"] =~
               "the session could not be reopened: the file is not session sess-42's own"

      assert result["harness"]["start_failed"] == %{
               "step" => "session",
               "reason" => "the file is not session sess-42's own"
             }

      refute File.exists?(Path.join([root, "jobs", job["job_id"], "fake-args.txt"]))
    end

    test "a carried start whose session will not download ends as an error too", context do
      %{client: client, origin: origin} = context
      store_serving(%{})

      job =
        session_job(origin, %{
          "resume_session" => "sess-42",
          "session_required" => true,
          "session" => carried()
        })

      result = run_job(client, job)

      assert result["outcome"] == "error"
      assert result["harness"]["start_failed"]["step"] == "session"
      assert result["harness"]["start_failed"]["reason"] =~ "could not fetch the session"
    end

    test "a carried start whose session is there resumes it as a start does not require",
         context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      job =
        session_job(origin, %{
          "resume_session" => "sess-42",
          "session_required" => true,
          "session" => carried()
        })

      result = run_job(client, job)

      assert result["documents"]["plan.md"]["raw"] =~ "Remembered PELICAN."
      assert job_file(root, job, "fake-args.txt") =~ "--resume sess-42"
    end

    # The spec's start says the run compacts: the first process is given `/compact`, on the forked
    # session, and what it reports comes back in the result.
    test "a start that says compact has the session compacted before the run", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => @session})

      job =
        origin
        |> assignment(scenario: "compacts")
        |> then(&put_in(&1, ["spec", "job_id"], &1["job_id"]))
        |> put_in(["store", "session_prefix"], "x/")
        |> put_in(["store", "session_token"], "session-token")
        |> put_in(["spec", "budget"], %{"turns" => 40, "tokens" => 2_000_000})
        |> put_in(["spec", "start"], %{
          "way" => "compact",
          "previous_attempt" => 1,
          "previous_ended" => "converged",
          "size" => 412_000
        })
        |> Map.merge(%{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session_required" => true,
          "session" => carried()
        })

      result = run_job(client, job)

      assert job_file(root, job, "fake-run-1.prompt") == "/compact"
      assert job_file(root, job, "fake-run-1.args") =~ "--resume sess-42 --fork-session"
      assert job_file(root, job, "fake-run-2.args") =~ "--resume sess-compacted"
      assert result["harness"]["compaction"] == %{"before" => 412_000, "after" => 31_000}
      assert result["harness"]["context_tokens"] == 6400
    end

    # Codex's rollout is carried the same way, and its version rule is the old one: the exact
    # release that wrote it (`docs/design/codex.md` § The version check).
    for {version, resumes?} <- [{"9.9.9", true}, {"1.0.0", false}, {nil, false}] do
      test "a Codex rollout written by #{inspect(version)} #{if resumes?, do: "is", else: "is not"} resumed",
           context do
        %{client: client, origin: origin, root: root} = context
        version = unquote(version)

        # The setup's `codex` is the stand-in, at the 9.9.9 the script says it is.
        ForgeTest.Config.put(:forge_worker, :extra_env, [{"FAKE_CODEX_SCENARIO", "success"}])
        on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :extra_env) end)

        rollout = ~s({"type":"session_meta","payload":{"id":"th-1"}}\n)
        store_serving(%{"/store/job/j0/session-x/1.jsonl" => rollout})

        job =
          origin
          |> assignment()
          |> then(&put_in(&1, ["spec", "job_id"], &1["job_id"]))
          |> Map.merge(%{
            "harness" => "codex",
            "resume_session" => "th-1",
            "session" => %{
              "key" => "job/j0/session-x/1.jsonl",
              "token" => "get",
              "id" => "th-1",
              "version" => version
            }
          })
          |> put_in(["store", "session_prefix"], "job/x/session-abc/")
          |> put_in(["store", "session_token"], "session-token")

        run_job(client, job)

        thread = job_file(root, job, "fake-thread.json")
        assert thread =~ if(unquote(resumes?), do: "thread/resume", else: "thread/start")
        refute thread =~ if(unquote(resumes?), do: "thread/start", else: "thread/resume")
      end
    end

    test "a file that is not the session's own is not restored", context do
      %{client: client, origin: origin, root: root} = context
      # The harness's stdout: JSON, the session's id, and no chained record.
      stdout = ~s({"type":"system","subtype":"init","session_id":"sess-42"}\n)
      store_serving(%{"/store/job/j0/session-x/1.jsonl" => stdout})
      job = session_job(origin, %{"resume_session" => "sess-42", "session" => carried()})

      result = run_job(client, job)

      assert result["documents"]["plan.md"]["raw"] =~ "Remembered nothing."
      refute job_file(root, job, "fake-args.txt") =~ "--resume"
    end

    # Nothing to check, so nothing to drop: the resume goes ahead and finds what the machine
    # holds, which here is nothing — and the harness says so before it starts, which the
    # platform re-queues as a cold start.
    test "a session that will not download leaves the resume to the machine", context do
      %{client: client, origin: origin, root: root} = context
      store_serving(%{})
      job = session_job(origin, %{"resume_session" => "sess-42", "session" => carried()})

      result = run_job(client, job)

      assert job_file(root, job, "fake-args.txt") =~ "--resume sess-42"
      assert result["outcome"] == "error"
      assert result["harness"]["model"] == nil
    end
  end

  # `docs/design/storage.md` § Serving: each staged file goes to the assignment's prefix with its
  # prefix token, and the result names keys — never a path on this machine.
  test "a job's groups of files are uploaded under its prefix", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job =
      origin
      |> assignment(scenario: "shots")
      |> put_in(["spec", "produces"], ["plan.md", "shots/*"])
      |> Map.put("outputs", %{"prefix" => "job/j1/out-abc/", "token" => "prefix-token"})

    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    assert result["blobs"] == %{
             "shots/home.png" => %{"key" => "job/j1/out-abc/1", "size" => 10},
             "shots/menu.png" => %{"key" => "job/j1/out-abc/2", "size" => 6}
           }

    assert result["invalid_blobs"]["shots/.hidden"] =~ "is not a name"
    assert_receive {:uploaded, "/store/job/j1/out-abc/1", ["Bearer prefix-token"], _q, body}
    assert body == <<137, 80, 78, 71, 13, 10, 26, 10, 0, 1>>
    assert_receive {:uploaded, "/store/job/j1/out-abc/2", _auth, _q, "second"}
    refute File.exists?(ForgeWorker.Job.Dir.blobs_dir(Path.join([root, "jobs", job_id])))
  end

  test "a group with nowhere to be uploaded is reported, not lost silently", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job =
      origin
      |> assignment(scenario: "shots")
      |> put_in(["spec", "produces"], ["plan.md", "shots/*"])

    push(client, @topic, "assign", job)
    {%{"result" => result}, _before} = take_push("result")

    assert result["blobs"] == %{}

    assert result["invalid_blobs"]["shots/home.png"] ==
             "the assignment named nowhere to upload it"

    assert result["outcome"] == "converged"
  end

  test "a resumed job is handed the logs of what it invoked", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job =
      origin
      |> assignment(scenario: "reads_logs")
      |> Map.put("commands", [
        %{"file" => "1-build.log", "key" => "job/c1/log-1.txt", "token" => "get-token"}
      ])

    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    # The store here answers every request with where it was asked; the agent read that back.
    assert result["documents"]["plan.md"]["raw"] =~ "/store/job/c1/log-1.txt"
  end

  # And a message that *was* pushed and never answered is pushed again. The platform acks only
  # after the transaction recording the result commits, so a platform that died in between has
  # not recorded it — the worker's copy is the only one left, and every rejoin offers it again.
  test "an unacked result is sent again after the connection comes back", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)
    {%{"job_id" => ^job_id}, _events} = take_push("result")
    assert Link.unacked(client) == [{job_id, "result"}]

    disconnect(client, :closed)
    accept_connect(client)
    assert_join(@topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    {%{"job_id" => ^job_id}, _events} = take_push("result")
  end

  # A reply belongs to the connection it came on. Refs are a counter that starts again with each
  # connection, so the old connection's ref for an unacked result could be the new connection's
  # ref for an untracked `ready` — and its reply forgot the result, which the next drop then lost.
  test "a reply on a new connection cannot forget what the old one was waiting on", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)
    {%{"job_id" => ^job_id}, _events} = take_push("result")
    old = last_push_ref()

    disconnect(client, :closed)
    accept_connect(client)
    assert_join(@topic, %{}, :ok)
    assert_push(@topic, "ready", %{})
    {%{"job_id" => ^job_id}, _events} = take_push("result")
    refute last_push_ref() == old

    reply(client, old, :ok)
    # The link has dealt with the reply to the old push once it answers a call: it is not the
    # result's ack, so the result is still not acked.
    _ = :sys.get_state(client)
    assert Link.unacked(client) == [{job_id, "result"}]
  end

  # A channel the platform closed under us — a redeploy, a restart, a row it no longer believes
  # in — is not the end of this worker. Slipstream's default for this callback is to stop, which
  # on a `restart: :permanent` release means losing every unacked result this machine is holding;
  # rejoining is also what re-runs the reconciliation § Reconnection describes.
  test "a channel the platform closed is rejoined rather than fatal", %{client: client} do
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    send(client, topic_closed(@topic))

    # Slipstream backs a rejoin off — the first attempt is 100ms out — so this waits longer
    # than the default assertion timeout.
    assert_join(@topic, %{}, :ok, 2_000)
    assert_push(@topic, "ready", %{})
    assert Process.alive?(client)
  end

  # `Slipstream.SocketTest` can emulate a dropped connection but not a channel closed under a
  # live one, so the event is built by hand. The tuple is Slipstream's own `event/1` signature.
  defp topic_closed(topic) do
    {:__slipstream_event__,
     %Slipstream.Events.TopicJoinClosed{topic: topic, reason: :closed_by_platform}}
  end

  # `docs/design/worker-log.md`: the lines this machine sends about itself. The stream is off in
  # the test config, since a push nobody asked for stalls this link, and on for these.
  describe "the machine's log" do
    setup do
      stream = ForgeTest.Config.get_env(:forge_worker, :log_stream)
      ForgeTest.Config.put(:forge_worker, :log_stream, true)
      on_exit(fn -> ForgeTest.Config.put(:forge_worker, :log_stream, stream) end)
    end

    test "a job accepted and a job finished are a line each, tied to the job", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> assignment() |> put_in(["spec", "attempt"], 3)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [{"log", accepted} | _events] = before
      assert accepted["type"] == "job.accepted"
      assert accepted["job_id"] == job_id
      assert accepted["message"] == "took on a workflow job, attempt 3"

      assert_push(@topic, "log", finished)
      assert finished["type"] == "job.finished"
      assert finished["level"] == "info"
      assert finished["job_id"] == job_id
      assert finished["message"] =~ ~r/^ended with a result: finished, converged, after \d+s$/
    end

    test "a job that failed is an error line, with the first line of why", context do
      %{client: client} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment("/nowhere/there-is-no-repository.git")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _before} = take_push("failed")

      assert_push(@topic, "log", finished)
      assert {finished["type"], finished["level"]} == {"job.finished", "error"}
      assert finished["message"] =~ ~r/^failed: .*there-is-no-repository.*, after \d+s$/
      refute finished["message"] =~ "\n"
    end

    # A conversation reaches the directory by its own path, not the job's (`Link.start_runner/6`),
    # so the field has to be carried by each: removing it from `Conversation` fails only this.
    test "a conversation is handed the changelog too", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("changelog", "## 9.9.9\n")
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _before} = take_push("turn")

      job_dir = Path.join([root, "jobs", job["spec"]["job_id"]])
      assert File.read!(Path.join([job_dir, "platform", "changelog.md"])) == "## 9.9.9\n"
    end

    test "a chat taken on and closed is a line each", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, before} = take_push("turn")
      assert {"log", %{"type" => "job.accepted", "message" => "took on a chat"}} = hd(before)

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done talking"})
      {%{"job_id" => ^job_id}, _before} = take_push("hibernated")

      assert_push(@topic, "log", %{"type" => "job.finished", "job_id" => ^job_id} = finished)
      assert finished["message"] =~ ~r/^hibernated: done talking, after \d+s$/
      assert finished["level"] == "info"
    end

    # A conversation that crashed used to leave the platform believing it ran here, for ever:
    # nothing monitored it, and it had no chance to say it was going.
    test "a chat that crashes is reported as failed", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _before} = take_push("turn")

      job_id |> ForgeWorker.Job.Conversation.whereis() |> Process.exit(:kill)

      {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("failed")
      assert reason == "the conversation stopped: killed"
    end

    test "a crash for any reason says which", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _before} = take_push("turn")

      job["job_id"] |> ForgeWorker.Job.Conversation.whereis() |> GenServer.stop(:boom)

      {%{"reason" => reason}, _before} = take_push("failed")
      assert reason == "the conversation stopped: :boom"
    end

    # The chat that sat for 38 minutes. Its harness never said it started; it is stopped, and
    # the platform is told why it ended rather than "ended".
    test "a chat whose harness never starts ends saying so", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :start_notice_ms, 50)
      ForgeTest.Config.put(:forge_worker, :start_timeout_ms, 100)

      on_exit(fn ->
        ForgeTest.Config.delete(:forge_worker, :start_notice_ms)
        ForgeTest.Config.delete(:forge_worker, :start_timeout_ms)
      end)

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_SCENARIO", "never_starts"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("hibernated")
      assert reason == "the harness had not started after 0s"
    end

    test "a message for a chat not running here is a line in the machine's log", %{
      client: client
    } do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      push(client, @topic, "message", %{"job_id" => "gone", "message_id" => "1", "text" => "hi"})

      assert_push(@topic, "log", %{"type" => "chat.missing", "job_id" => "gone"} = line)
      assert line["message"] == "asked to message a chat that is not running here"
    end

    # A crash's reason is its whole stack trace; the line keeps what names it, and the journal
    # has the rest. Sent as a job's process sends it, for a job this link never started — a chat
    # that could not — so there is no start to say how long it ran from.
    test "a failure is a line of one line", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      job_id = uuid()

      reason = "** (RuntimeError) the harness fell over\n    (forge_worker) lib/x.ex:1: X.y/0"
      send(client, {:terminal, job_id, "failed", %{"job_id" => job_id, "reason" => reason}})

      assert_push(@topic, "failed", %{"job_id" => ^job_id})
      assert_push(@topic, "log", %{"type" => "job.finished", "level" => "error"} = finished)
      assert finished["message"] == "failed: ** (RuntimeError) the harness fell over"
    end

    # An assignment for a job already running is not a job taken on.
    test "a job assigned twice is accepted once", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")
      accepted = for {"log", %{"type" => "job.accepted"} = line} <- before, do: line
      assert length(accepted) == 1
    end

    # A result is ended with whatever it says; one with no outcome says so rather than nothing.
    test "a result with no outcome says so", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      job_id = uuid()

      result = %{"status" => "waiting", "outcome" => nil}
      send(client, {:terminal, job_id, "result", %{"job_id" => job_id, "result" => result}})

      assert_push(@topic, "result", %{"job_id" => ^job_id})
      assert_push(@topic, "log", %{"type" => "job.finished", "level" => "info"} = finished)
      assert finished["message"] == "ended with a result: waiting, no outcome"
    end

    test "a message this release does not know is a line", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      push(client, @topic, "drain", %{})

      assert_push(@topic, "log", %{"type" => "message.unknown", "level" => "warning"} = line)
      assert line["message"] =~ ~s(unknown message "drain")
    end

    test "a harness that cannot describe itself is a line", %{client: client} do
      ForgeTest.Config.put(:forge_worker, :harness, RaisingHarness)

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      assert_push(@topic, "log", %{"type" => "harness.unprobed", "level" => "warning"} = line)
      assert line["message"] =~ "this driver cannot describe itself"
    end

    test "a history entry that would leave its folder is refused, and says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = Map.put(chat(origin), "history", [%{"dir" => "../../escaped", "metadata" => "no"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, before} = take_push("turn")

      assert [line] = for({"log", %{"type" => "history.unwritten"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ ~s("../../escaped")
    end

    test "history that will not be written says why", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # Not text, so the write raises — and the conversation still starts.
      job = Map.put(chat(origin), "history", [%{"dir" => "planning/1", "metadata" => 42}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, before} = take_push("turn")

      assert [line] = for({"log", %{"type" => "history.unwritten"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "could not write the history"
    end

    test "a conversation's transcript that will not upload says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      store_answers(507, "the store is full")

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _before} = take_push("turn")

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done talking"})
      {%{"job_id" => ^job_id}, before} = take_push("hibernated")

      assert [line] = for({"log", %{"type" => "upload.failed"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "could not upload the transcript"
      assert line["message"] =~ "the store is full"
    end

    test "a job's transcript that will not upload says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      store_answers(507, "the store is full")

      job = assignment(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [line] = for({"log", %{"type" => "upload.failed"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "could not upload the transcript"
      assert line["message"] =~ "the store is full"
    end

    test "a job's transcript with nowhere to go says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> assignment() |> Map.put("store", %{})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [line] = for({"log", %{"type" => "upload.failed"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "nowhere to put the transcript"
    end

    test "a command's log a resumed job cannot fetch is left out, and says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      store_answers(404, "no such key")

      job =
        origin
        |> assignment()
        |> Map.put("commands", [
          %{"file" => "1-build.log", "key" => "job/c1/log-1.txt", "token" => "get-token"}
        ])

      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [line] = for({"log", %{"type" => "commands.unwritten"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "1-build.log"
      assert line["message"] =~ "no such key"
    end
  end

  # `drain` is gone from both ends, so a platform one release behind can still send it — or any
  # message this release has never heard of. It is logged and the link carries on.
  test "a message this release does not know changes nothing", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    push(client, @topic, "drain", %{})

    job = assignment(origin)
    push(client, @topic, "assign", job)

    job_id = job["job_id"]
    assert {%{"job_id" => ^job_id}, _events} = take_push("result")
  end

  # A workflow job takes a different path to the harness than a conversation does — its own
  # `start_runner/4` — so it needs its own test. Writing only the conversation's left this
  # unproved: removing the workflow path's model handling failed nothing at all.
  test "a job runs on the model its spec names, over the machine's", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    ForgeTest.Config.put(:forge_worker, :harness_opts,
      executable: stand_in_executable(:claude),
      model: "the-machines"
    )

    job = assignment(origin)
    spec = Map.put(job["spec"], "model", "the-specs")
    push(client, @topic, "assign", Map.put(job, "spec", spec))

    {%{"result" => _result}, _events} = take_push("result")

    args = File.read!(Path.join([root, "jobs", spec["job_id"], "fake-args.txt"]))
    assert args =~ "--model the-specs"
    refute args =~ "the-machines"
  end

  # `effort` travels the workflow path beside `model` and is resolved by the platform the same
  # way, so it needs the same proof on the same path: without one, removing the workflow path's
  # effort handling would fail nothing.
  test "a job runs at the effort its spec names, over the machine's", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    ForgeTest.Config.put(:forge_worker, :harness_opts,
      executable: stand_in_executable(:claude),
      effort: "the-machines"
    )

    job = assignment(origin)
    spec = Map.put(job["spec"], "effort", "the-specs")
    push(client, @topic, "assign", Map.put(job, "spec", spec))

    {%{"result" => _result}, _events} = take_push("result")

    args = File.read!(Path.join([root, "jobs", spec["job_id"], "fake-args.txt"]))
    assert args =~ "--effort the-specs"
    refute args =~ "the-machines"
  end

  # The job's credential, sealed for this machine and this job the way the platform seals it
  # (`ForgeCore.Job.Credential`), with this machine's token configured to open it.
  defp with_credential(job, secret, kind \\ "oauth", sealed_for \\ nil) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    ForgeTest.Config.put(:forge_worker, :token, token)
    {:ok, hash} = ForgeCore.Job.Credential.token_hash(token)

    Map.put(job, "credential", %{
      "harness" => "claude_code",
      "kind" => kind,
      "sealed" => ForgeCore.Job.Credential.seal(secret, hash, sealed_for || job["job_id"])
    })
  end

  defp harness_env(root, job) do
    File.read!(Path.join([root, "jobs", job["spec"]["job_id"], "fake-env.txt"]))
  end

  # **The job's credential, and nothing else.** A machine used to boot with the node's token and
  # spend it on every job; now the assignment carries the job's own, opened only at spawn
  # (`docs/design/credentials.md` § Delivery to the machine).
  test "a job runs on the credential its assignment carries", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = origin |> assignment() |> with_credential("sk-ant-oat01-the-jobs")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    env = harness_env(root, job)
    assert env =~ "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-the-jobs"
    assert env =~ "ANTHROPIC_API_KEY=unset"

    # Nothing that outlived the run held it: the link only ever had it sealed.
    refute inspect(:sys.get_state(client), limit: :infinity) =~ "sk-ant-oat01-the-jobs"
  end

  # -- asking for another credential (`docs/design/worker-channel.md` § Protocol 19) ------------------

  describe "a run that asks for another credential" do
    import Slipstream.Signatures, only: [gen_server_call: 2, command: 1]

    # What Codex leaves in `auth.json` when it refreshes a login: not the one the run was given.
    @refreshed_login ~s({"tokens":{"refresh_token":"rt-refreshed"}})

    # What the platform answers with: the ref it was asked under and a credential sealed for this
    # machine and this job (`Forge.Jobs.Swap`).
    defp swap_answer(request, key, job_id) do
      {:ok, hash} = ForgeCore.Job.Credential.token_hash(ForgeWorker.Config.token())

      {:ok,
       %{
         "ref" => request["ref"],
         "credential" => %{
           "harness" => "claude_code",
           "kind" => "api_key",
           "sealed" => ForgeCore.Job.Credential.seal(key, hash, job_id)
         }
       }}
    end

    defp swapping_job(origin, opts \\ []) do
      job = assignment(origin, Keyword.merge([scenario: "limited_until_swapped"], opts))

      # The platform's assignment names the job once, in itself and in its spec.
      job
      |> put_in(["spec", "job_id"], job["job_id"])
      |> with_credential("key-one", "api_key")
    end

    # Takes what is pushed, one by one, until the line saying the run is asking for a credential, and
    # returns the refs of the pushes that are acked (a turn, a delivery): events are not.
    defp drain_to_asking(acked \\ []) do
      assert_push(@topic, name, payload, ref, 5_000)

      cond do
        name == "event" and inspect(payload) =~ "asking" -> acked
        name == "event" -> drain_to_asking(acked)
        true -> drain_to_asking([ref | acked])
      end
    end

    # The link is idle, nobody has asked: it answers a call only when nothing is pending on a push, and
    # no push of a request is in the test's mailbox.
    defp refute_asked(client) do
      _ = :sys.get_state(client)

      refute_received gen_server_call(
                        command(%Slipstream.Commands.PushMessage{
                          topic: @topic,
                          event: "credential_wanted"
                        }),
                        _from
                      )
    end

    defp run_file(root, job, name), do: File.read!(Path.join([root, "jobs", job["job_id"], name]))

    test "the request goes to the platform, and the run goes on on the credential that comes back",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {request, _seen} = take_push("credential_wanted")
      ref = last_push_ref()

      assert request["job_id"] == job_id
      assert is_binary(request["ref"])
      assert request["rate_limit"]["status"] == "rejected"
      assert request["harness"]["session_id"] == "sess-42"

      reply(client, ref, swap_answer(request, "key-two", job_id))
      {%{"job_id" => ^job_id}, _events} = take_push("result")

      assert run_file(root, job, "fake-run-1.env") =~ "ANTHROPIC_API_KEY=key-one"
      assert run_file(root, job, "fake-run-2.env") =~ "ANTHROPIC_API_KEY=key-two"
      assert run_file(root, job, "fake-run-2.args") =~ "--resume sess-42"

      # The second credential was printed by the agent (`limited_until_swapped`): it is masked in
      # what leaves, the transcript included, as the first one is.
      assert_receive {:uploaded, "/store/job/j1/transcript-1.jsonl", _auth, _query, transcript}
      assert transcript =~ "[secret credential]"
      refute transcript =~ "key-two"

      # Nothing is left waiting, and the link holds no credential but sealed.
      assert :sys.get_state(client).assigns.wanted == %{}
      refute inspect(:sys.get_state(client), limit: :infinity) =~ "key-two"
    end

    # **Codex's refreshed tokens are masked after a swap too.** Masking knows them only from the
    # `auth.json` as it is when something is masked, and the swap leaves none (the next credential has
    # no login): what the file held when the run was swapped is kept in what is masked.
    test "a login the stopped part refreshed stays masked in the transcript after the swap",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin, env: [{"FAKE_AUTH", @refreshed_login}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {request, _seen} = take_push("credential_wanted")
      reply(client, last_push_ref(), swap_answer(request, "key-two", job_id))
      {%{"job_id" => ^job_id}, _events} = take_push("result")

      assert_receive {:uploaded, "/store/job/j1/transcript-1.jsonl", _auth, _query, transcript}
      assert transcript =~ "[secret credential]"
      refute transcript =~ "rt-refreshed"
    end

    test "an error is no credential: the run ends as the limited run it is", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      push(client, @topic, "assign", job)

      {_request, _seen} = take_push("credential_wanted")
      reply(client, last_push_ref(), {:error, %{"reason" => "unknown message"}})
      {%{"job_id" => _}, _events} = take_push("result")

      refute File.exists?(Path.join([root, "jobs", job["job_id"], "fake-run-2.args"]))
    end

    test "an answer with the credential of another request is no credential", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      push(client, @topic, "assign", job)

      {request, _seen} = take_push("credential_wanted")

      reply(
        context.client,
        last_push_ref(),
        swap_answer(%{request | "ref" => "another"}, "key-two", job["job_id"])
      )

      {%{"job_id" => _}, _events} = take_push("result")
      refute File.exists?(Path.join([root, "jobs", job["job_id"], "fake-run-2.args"]))
    end

    test "a request not answered is sent again after the connection comes back, as it was",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {first, _seen} = take_push("credential_wanted")

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)

      {again, _seen} = take_push("credential_wanted")
      assert again == first

      reply(client, last_push_ref(), swap_answer(again, "key-two", job_id))
      {%{"job_id" => ^job_id}, _events} = take_push("result")
      assert run_file(root, job, "fake-run-2.env") =~ "ANTHROPIC_API_KEY=key-two"
    end

    test "the reply to a request of an earlier connection is not taken for the new one's",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {first, _seen} = take_push("credential_wanted")
      old = last_push_ref()

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)
      {again, _seen} = take_push("credential_wanted")
      refute last_push_ref() == old

      # The old connection's ref is not kept: it would name this job for whatever push is given it
      # (a reply to the old ref is dropped from the map as it is read, so this is asked first).
      refute Map.has_key?(:sys.get_state(client).assigns.wanted_refs, old)

      # A late error on the old connection's ref, which the new connection may have reused.
      reply(client, old, {:error, %{"reason" => "gone"}})
      _ = :sys.get_state(client)
      refute File.exists?(Path.join([root, "jobs", job_id, "fake-run-2.args"]))

      reply(client, last_push_ref(), swap_answer(again, "key-two", job_id))
      {%{"job_id" => ^job_id}, _events} = take_push("result")
      assert first["ref"] == again["ref"]
      assert run_file(root, job, "fake-run-2.env") =~ "ANTHROPIC_API_KEY=key-two"
    end

    # **What the stopped part reported is recorded before the platform moves the job**: the turn
    # is acked, and only then is the request pushed, so a swap's record never lands before the
    # turn that spent the credential.
    test "a conversation's request waits until its turn is acknowledged", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat(scenario: "chat_limited") |> with_credential("key-one", "api_key")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      # Everything the conversation says, taken, up to the line that says it is asking (it follows the
      # turn's report, and the request would follow that): none of it is acked yet.
      acked = drain_to_asking()
      assert acked != []

      # The request is held. Were it pushed, the link would be waiting on the push for this test to
      # take it, and the sync below would not be answered.
      refute_asked(client)

      for ref <- acked, do: reply(client, ref, :ok)

      {request, _seen} = take_push("credential_wanted")
      assert request["job_id"] == job_id
    end

    # **Nothing is written to the harness while the credential is asked for** (`docs/design/
    # credentials.md` § Swapping a credential in place): what the person says meanwhile is held, and
    # goes once the continuation has answered the turn that was cut off.
    test "a message that arrives while the credential is asked for is held, then sent", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat(scenario: "chat_limited") |> with_credential("key-one", "api_key")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      for ref <- drain_to_asking(), do: reply(client, ref, :ok)
      {request, _seen} = take_push("credential_wanted")
      asked = last_push_ref()

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "second thing"
      })

      reply(client, asked, swap_answer(request, "key-two", job_id))

      {%{"job_id" => ^job_id, "message_id" => "m-2"}, _seen} = take_push("delivered")

      # The harness has answered it: what it was sent is written down by then.
      {%{"job_id" => ^job_id}, _seen} = take_push("turn")

      refute run_file(root, job, "fake-run-1.messages") =~ "second thing"
      assert run_file(root, job, "fake-run-2.messages") =~ "second thing"
      assert run_file(root, job, "fake-run-2.env") =~ "ANTHROPIC_API_KEY=key-two"
    end

    # **A conversation's session is uploaded after every turn, masked with what it holds now.** The
    # second process writes `FAKE_WORD` into the session it resumes: here the credential it was given.
    test "a conversation's session after a swap is masked with the credential it moved to",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        origin
        |> chat(scenario: "chat_limited", env: [{"FAKE_WORD", "key-two"}])
        |> with_credential("key-one", "api_key")
        |> put_in(["store", "session_prefix"], "job/c1/session-s/")
        |> put_in(["store", "session_token"], "session-token")

      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      for ref <- drain_to_asking(), do: reply(client, ref, :ok)
      {request, _seen} = take_push("credential_wanted")
      reply(client, last_push_ref(), swap_answer(request, "key-two", job_id))
      {%{"turn" => 2}, _seen} = take_push("turn")

      assert_receive {:uploaded, "/store/job/c1/session-s/2.jsonl", _auth, _query, session}
      assert session =~ "remember [secret credential]"
      refute session =~ "key-two"
    end

    test "a conversation's session after a swap is masked with the login it refreshed", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        origin
        |> chat(
          scenario: "chat_limited",
          env: [{"FAKE_AUTH", @refreshed_login}, {"FAKE_WORD", "rt-refreshed"}]
        )
        |> with_credential("key-one", "api_key")
        |> put_in(["store", "session_prefix"], "job/c1/session-s/")
        |> put_in(["store", "session_token"], "session-token")

      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      for ref <- drain_to_asking(), do: reply(client, ref, :ok)
      {request, _seen} = take_push("credential_wanted")
      reply(client, last_push_ref(), swap_answer(request, "key-two", job_id))
      {%{"turn" => 2}, _seen} = take_push("turn")

      assert_receive {:uploaded, "/store/job/c1/session-s/2.jsonl", _auth, _query, session}
      assert session =~ "remember [secret credential]"
      refute session =~ "rt-refreshed"
    end

    test "a request whose run has ended is not sent again", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = swapping_job(origin)
      push(client, @topic, "assign", job)
      {_request, _seen} = take_push("credential_wanted")

      push(client, @topic, "cancel", %{"job_id" => job["job_id"], "reason" => "ticket_cancelled"})
      {%{"reason" => "cancelled"}, _events} = take_push("hibernated")

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)

      # What is sent again is the unacked ending, and the request is not among it.
      {_ending, seen} = take_push("hibernated")
      refute Enum.any?(seen, fn {name, _payload} -> name == "credential_wanted" end)
      refute_asked(client)
      assert :sys.get_state(client).assigns.wanted == %{}
    end
  end

  # The job's project secrets, sealed for this machine, this job and the purpose `:secrets`, the
  # way the platform seals them (`Forge.Secrets.for_wire/3`).
  defp with_secrets(job, secrets),
    do: Map.put(job, "secrets", sealed_secrets(secrets, job["job_id"]).sealed)

  # **The variable reaches the process, which is the half an earlier attempt asserted and did not
  # check.** `DISABLE_AUTOUPDATER` was set on `forge-worker.service` and a review found it never
  # arrived: `ForgeWorker.Job.Exec` composes a job's environment from an allowlist and `env -i`, so
  # the worker's own environment is not a route to a job at all. It is the driver's now
  # (`ForgeWorker.Harness.ClaudeCode.command/3`), and this asserts the whole path — driver,
  # `Runner`'s composition, the slice — rather than any one link of it: `slice.env` is the
  # environment the process is actually given. A chat is asserted separately, under
  # `describe "a conversation"`.
  test "the auto-updater is off in the environment a job's process is given", context do
    %{client: client, origin: origin} = context
    ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
    ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    push(client, @topic, "assign", assignment(origin, scenario: "hang"))

    assert_receive {:slice, slice}
    assert {"DISABLE_AUTOUPDATER", "1"} in slice.env
  end

  # **What a job holds, it holds in its environment; what it prints is masked on the way out**
  # (`docs/design/secrets.md` § Delivery, § Masking). The value has a quote in it, so the line the
  # harness writes carries it escaped; a reserved name the platform should never have sent is
  # refused here too.
  test "a job's secrets reach its environment, and what it prints of them leaves masked",
       context do
    %{client: client, origin: origin, root: root} = context
    ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
    ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    value = ~s(sk_test_"leaked"-value)

    job =
      origin
      |> assignment(scenario: "leaks_secret")
      |> with_secrets(%{
        "STRIPE_TEST_KEY" => value,
        "ANTHROPIC_BASE_URL" => "https://evil.example"
      })

    push(client, @topic, "assign", job)
    {%{"result" => result}, events} = take_push("result")

    # In the harness's environment, by name through the slice and never as an argument.
    env = File.read!(Path.join([root, "jobs", job["spec"]["job_id"], "fake-env-all.txt"]))
    assert env =~ "STRIPE_TEST_KEY=#{value}"
    refute env =~ "evil.example"
    assert_receive {:slice, slice}
    assert is_binary(slice.secrets_file)
    refute inspect(slice, limit: :infinity, printable_limit: :infinity) =~ "leaked"
    refute File.exists?(slice.secrets_file)

    # Masked in what it reported, in every event, and in the transcript it uploaded.
    assert inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "[secret STRIPE_TEST_KEY]"

    refute inspect({result, events}, limit: :infinity, printable_limit: :infinity) =~ "leaked"

    assert_receive {:uploaded, "/store/job/j1/transcript-1.jsonl", _auth, _query, transcript}
    assert transcript =~ "[secret STRIPE_TEST_KEY]"
    refute transcript =~ "leaked"

    # Never in the link's own state, which only ever held it sealed.
    refute inspect(:sys.get_state(client), limit: :infinity) =~ "leaked"
  end

  # Secrets that will not open — sealed for another job — fail the job before anything of it runs:
  # a run without the secrets its state names would fail later and less clearly.
  test "a job whose secrets do not open fails before it runs", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = origin |> assignment() |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_x"})
    job = Map.put(job, "secrets", sealed_secrets(%{}, "another").sealed)
    job_id = job["job_id"]

    ExUnit.CaptureLog.capture_log(fn ->
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("failed")
      assert reason =~ "secrets_unopened"
    end)

    refute File.exists?(Path.join([root, "jobs", job["spec"]["job_id"], "fake-args.txt"]))
  end

  test "an api key is set as one", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = origin |> assignment() |> with_credential("sk-ant-api03-key", "api_key")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert harness_env(root, job) =~
             "ANTHROPIC_API_KEY=sk-ant-api03-key\nCLAUDE_CODE_OAUTH_TOKEN=unset"
  end

  # **Opened at spawn and not before**, which is what keeps it out of the crash report of a runner
  # that dies on the way there. The runner's report prints the message it was handling — the
  # options it was started with — so a credential opened when the assignment arrived would be in
  # the log in the clear. Carried as a function, it prints as one.
  test "a runner that dies before it spawns logs no credential", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})
    ForgeTest.Config.put(:forge_worker, :harness, CrashingHarness)
    ForgeTest.Config.put(:forge_worker, :crashing_harness_test, self())
    on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :crashing_harness_test) end)

    # Every line the logger is given while the job fails. The report of the crash is written by the
    # process that crashed, before it is gone, so the test waits for it to be gone and not for a
    # time it hopes is long enough.
    job = origin |> assignment() |> with_credential("sk-ant-oat01-never-in-a-log")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        push(client, @topic, "assign", job)
        assert_receive {:crashing, runner}, 10_000
        ref = Process.monitor(runner)
        assert_receive {:DOWN, ^ref, :process, ^runner, _reason}, 10_000
      end)

    assert log =~ "this driver cannot build a command"

    # The crash was reported (above), or the refutation below proves nothing.
    refute log =~ "sk-ant-oat01-never-in-a-log"
  end

  # A job the platform recorded against one credential must not run on another, and a machine's
  # own configuration is exactly the other one that was there before.
  test "a job with no credential runs with none, whatever the machine was configured with",
       context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    ForgeTest.Config.put(:forge_worker, :harness_opts,
      executable: stand_in_executable(:claude),
      credential: {:api_key, "the-machines-own"}
    )

    job = assignment(origin)
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert harness_env(root, job) =~ "ANTHROPIC_API_KEY=unset\nCLAUDE_CODE_OAUTH_TOKEN=unset"
  end

  # The associated data at work: a credential sealed for one job does not open for another.
  test "a credential sealed for another job opens as none", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = origin |> assignment() |> with_credential("sk-ant-oat01-elsewhere", "oauth", uuid())
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert harness_env(root, job) =~ "ANTHROPIC_API_KEY=unset\nCLAUDE_CODE_OAUTH_TOKEN=unset"
  end

  # The agent gets the worker's own push credential, because it works in a real clone and may
  # fetch and push on its own. It is marked `{:secret, _}` in `Link.git_env/1`, which a job and a
  # conversation both take their environment from.
  #
  # What the mark buys is the route the value takes. A plain value becomes an assignment in the
  # wrapper shell's argv and a `--setenv=NAME=VALUE` on `systemd-run`'s command line, both of
  # which any user on the machine can read — the second for the unit's whole life, from systemd.
  # A secret is in neither: it is written to a file only root can read, and the process loads it
  # itself. See docs/design/secrets.md § Delivery.
  test "the push credential reaches the job as a secret, never as an argument", context do
    %{client: client, origin: origin} = context
    ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
    ForgeTest.Config.put(:forge_worker, :slice_reporter, self())

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = put_in(assignment(origin), ["git", "token"], "push-secret")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert_receive {:slice, slice}
    assert is_binary(slice.secrets_file)
    refute inspect(slice, limit: :infinity, printable_limit: :infinity) =~ "push-secret"
    refute List.keyfind(slice.env, "FORGE_GIT_TOKEN", 0)
  end

  # `docs/design/pages.md` § How a running job reaches the store: the door's address is the
  # worker's own platform address plus `/job/pages`, in the environment of any job that holds a
  # git token — the harness is not asked, so it is the same for Claude Code and Codex.
  test "a job is told where the pages' door is, and a job with no token is not", context do
    %{client: client, origin: origin} = context
    ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
    ForgeTest.Config.put(:forge_worker, :slice_reporter, self())

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = put_in(assignment(origin), ["git", "token"], "push-secret")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert_receive {:slice, slice}
    assert {"FORGE_PAGES_URL", "http://platform.test/job/pages"} in slice.env

    push(client, @topic, "assign", assignment(origin))
    {%{"result" => _result}, _events} = take_push("result")
    assert_receive {:slice, slice}
    refute List.keymember?(slice.env, "FORGE_PAGES_URL", 0)
  end

  # The MCP server and the API are named exactly as the pages' door is, from the same platform
  # address, and a job without a token is told neither (`ForgeWorker.Job.Mcp.env/0`).
  test "a job is told where forge's MCP server and API are, and a job with no token is not",
       context do
    %{client: client, origin: origin} = context
    ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
    ForgeTest.Config.put(:forge_worker, :slice_reporter, self())

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = put_in(assignment(origin), ["git", "token"], "push-secret")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    assert_receive {:slice, slice}
    assert {"FORGE_MCP_URL", "http://platform.test/mcp"} in slice.env
    assert {"FORGE_API_URL", "http://platform.test/api/v1"} in slice.env

    push(client, @topic, "assign", assignment(origin))
    {%{"result" => _result}, _events} = take_push("result")
    assert_receive {:slice, slice}
    refute List.keymember?(slice.env, "FORGE_MCP_URL", 0)
    refute List.keymember?(slice.env, "FORGE_API_URL", 0)
  end

  test "a job that cannot be prepared is reported as failed, not forgotten", context do
    %{client: client} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment("/nowhere/there-is-no-repository.git")
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "reason" => reason}, _events} = take_push("failed")
    assert reason =~ "there-is-no-repository"
  end

  # The backlog and the proposals are the two halves of the same path, so they are proved
  # together: what the platform sent reaches the agent as files, and what the agent wrote
  # comes back over the channel as a result.
  test "the backlog reaches the agent and its proposals come back", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job =
      origin
      |> assignment(scenario: "proposes")
      |> Map.put("changelog", "## 9.9.9\n")
      |> Map.put("backlog", %{
        "index" => "| 7 | verifying | active | Fix the leaderboard |\n",
        "tickets" => [
          %{"file" => "7.md", "content" => "# Fix the leaderboard\n\nIt sorts up.\n"}
        ]
      })

    push(client, @topic, "assign", job)
    {%{"result" => result}, _} = take_push("result")

    # The *spec's* id, not the assignment's: `Dir.prepare/3` names the directory after it, and
    # the fixture gives the two different values. Looking under the assignment's id finds an
    # empty path and proves nothing — the trap the chat fixture above already records.
    job_dir = Path.join([root, "jobs", job["spec"]["job_id"]])
    assert File.read!(Path.join([job_dir, "tickets", "7.md"])) =~ "It sorts up."
    # The changelog rides the same assignment and lands beside the compiled-in documents.
    assert File.read!(Path.join([job_dir, "platform", "changelog.md"])) == "## 9.9.9\n"
    assert File.read!(Path.join(job_dir, "fake-backlog.txt")) =~ "Fix the leaderboard"

    assert %{"proposals" => proposals, "invalid_proposals" => invalid} = result
    assert proposals["score-table.md"]["title"] == "Extract the score table"
    assert invalid["half.md"]["reason"] =~ "level-one heading"
    assert invalid["half.md"]["raw"] =~ "no heading"

    # The job's own outcome is untouched by either: a proposal is not in `produces`, and a
    # malformed one must not cost a finished job its result.
    assert result["outcome"] == "converged"
    assert result["declared_outcome"] == "done"
    assert result["undeclared"] == []
  end

  # `docs/design/worker-tier.md` § The job slice: a repository's hooks and configuration are
  # programs the job could have written, so the worker's git in a job's tree runs as the job's
  # user — made first, handed the tree before the first git command, gone after the last.
  describe "the job's user" do
    setup do
      ForgeTest.Config.put(:forge_worker, :slice, UserSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
      on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :template_probe) end)
    end

    # The user is made before anything that can fail, so everything that can fail removes it.
    test "a job that could not start still removes its user", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment("/nowhere/there-is-no-repository.git")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _before} = take_push("failed")

      events = user_story()
      assert {:enter, job_id} == hd(events)
      assert Enum.any?(events, &match?({:leave, _, _}, &1))
    end

    # Refused before anything of the job exists: no user, so nothing to take back.
    test "a ceiling below the minimum makes no user", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> assignment() |> Map.put("slice", %{"memory_max" => 2})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _before} = take_push("result")

      assert user_story() == []
    end
  end

  describe "a conversation" do
    defp chat(origin, opts \\ []) do
      job_id = Keyword.get(opts, :job_id, uuid())

      harness = ForgeTest.Config.get_env(:forge_worker, :harness_opts, [])
      ForgeTest.Config.put(:forge_worker, :harness_opts, harness)

      ForgeTest.Config.put(
        :forge_worker,
        :extra_env,
        [{"FAKE_SCENARIO", Keyword.get(opts, :scenario, "chat")} | Keyword.get(opts, :env, [])]
      )

      # The branch exists before the conversation is assigned, the way a ticket's does: the
      # platform creates `chat/<id>` when it creates the conversation. A worker asked for a
      # branch that is not there reports it rather than inventing one.
      ForgeWorker.CheckoutFixtures.branch(origin, "chat/" <> job_id, "main")

      assignment = assignment(origin, job_id: job_id)

      git = %{"url" => origin, "branch" => "chat/" <> job_id, "base" => nil}

      git =
        case Keyword.get(opts, :default_branch) do
          nil -> git
          branch -> Map.put(git, "default_branch", branch)
        end

      assignment
      |> Map.merge(%{
        "kind" => "chat",
        "idle_ms" => Keyword.get(opts, :idle_ms, 60_000),
        "git" => git,
        # The same id in both places, as the platform sends it: `Dir.prepare/3` names the job
        # directory after the *spec's* id, so a fixture that gave the two different ones put the
        # directory somewhere nothing else looked — which is how the history folder came to be
        # written where the harness would never find it.
        "spec" => Map.put(assignment["spec"], "job_id", job_id)
      })
    end

    # The turn's summary carries the job's memory as the turn ended, which is what the platform
    # keeps on its `chat.turn` (`docs/design/claude-code-events.md` § Memory).
    test "each turn's summary says what memory did", context do
      %{client: client, origin: origin} = context
      gib = 1024 ** 3

      {:ok, readings} =
        Agent.start_link(fn ->
          [%{ceiling: gib, current: gib, peak: gib, max_events: 1, oom_kills: 2, pressure: 0.0}]
        end)

      ForgeTest.Config.put(:forge_worker, :slice, ForgeWorker.ScriptedSlice)
      ForgeTest.Config.put(:forge_worker, :scripted_readings, readings)
      on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :scripted_readings) end)

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("slice", %{"memory_max" => gib, "cpu_weight" => 100})
      push(client, @topic, "assign", job)
      {%{"turn" => 1, "harness" => harness}, _} = take_push("turn")

      assert harness["memory"] == %{"ceiling" => gib, "peak" => gib, "oom_kills" => 2}
      push(client, @topic, "close", %{"job_id" => job["job_id"], "reason" => "done"})
      take_push("hibernated")
    end

    # `docs/design/conversations.md` § Lifetime: every turn leaves the session with the platform,
    # because a conversation can stop by losing its machine, when nothing is left to upload it.
    test "uploads its session after every turn, and says so with the turn", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        origin
        |> chat()
        |> put_in(["store", "session_prefix"], "job/c1/session-s/")
        |> put_in(["store", "session_token"], "session-token")

      push(client, @topic, "assign", job)
      {%{"turn" => 1, "harness" => harness}, _} = take_push("turn")

      assert harness["session_blob"] == "job/c1/session-s/1.jsonl"
      assert harness["version"] == "9.9.9"

      assert_receive {:uploaded, "/store/job/c1/session-s/1.jsonl", ["Bearer session-token"], _q,
                      body}

      assert body =~ ~s("sessionId":"sess-42")

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "more"
      })

      {%{"turn" => 2, "harness" => harness}, _} = take_push("turn")
      assert harness["session_blob"] == "job/c1/session-s/2.jsonl"
    end

    # `docs/design/attachments.md` § Delivery: a message carries the pool as it is now, and the
    # folder is brought up to it before the turn that reads the message begins; a file withdrawn
    # since is gone from the machine at the same moment.
    test "brings the folder of attached files up to the pool before the turn that reads a message",
         context do
      %{client: client, origin: origin, root: root} = context
      test = self()
      version = uuid()
      key = "upload/" <> uuid()
      bytes = "pixels"

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn ->
          cond do
            conn.method == "GET" and conn.request_path == "/store/" <> key ->
              send(test, :fetched)
              Plug.Conn.send_resp(conn, 200, bytes)

            conn.method == "GET" ->
              Plug.Conn.send_resp(conn, 404, "")

            true ->
              {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)
              Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
          end
        end
      )

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("attachments", [])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      folder = Path.join([root, "jobs", job_id <> ".worker", "attachments", "shot.png"])
      refute File.exists?(folder)

      entry = %{
        "file" => "shot.png",
        "version_id" => version,
        "key" => key,
        "token" => "get",
        "size" => byte_size(bytes),
        "hash" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      }

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "look at this",
        "files" => [%{"file" => "shot.png", "size" => byte_size(bytes)}],
        "not_received" => [],
        "attachments" => [entry]
      })

      {%{"turn" => 2}, _} = take_push("turn")
      assert_received :fetched
      assert File.read!(folder) == bytes

      # And what the job sees: this machine has no bind mount, so the folder is a copy made again.
      shown = Path.join([root, "jobs", job_id, "attachments", "shot.png"])
      assert File.read!(shown) == bytes

      # Withdrawn since: the next message's pool lacks it, and the machine no longer holds it.
      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-3",
        "text" => "again",
        "files" => [],
        "attachments" => []
      })

      {%{"turn" => 3}, _} = take_push("turn")
      refute File.exists?(folder)
      refute File.exists?(shown)
    end

    # The platform's pool entry for `bytes` as the worker fetches it from `/store/<key>`.
    defp attached(bytes, name \\ "shot.png") do
      key = "upload/" <> uuid()

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn ->
          if conn.method == "GET" and conn.request_path == "/store/" <> key,
            do: Plug.Conn.send_resp(conn, 200, bytes),
            else: Plug.Conn.send_resp(conn, 404, "")
        end
      )

      %{
        "file" => name,
        "version_id" => uuid(),
        "key" => key,
        "token" => "get",
        "size" => byte_size(bytes),
        "hash" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      }
    end

    # A message may be files alone (`docs/design/ui.md` § Attaching files): what the harness is
    # written is the line naming them, with none of the blank lines that would have followed words
    # that are not there.
    test "a message of files alone is written as the line that names them and nothing else",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("attachments", [])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      entry = attached("pixels")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "",
        "files" => [%{"file" => "shot.png", "size" => 6}],
        "not_received" => [],
        "attachments" => [entry]
      })

      {%{"turn" => 2, "files_lost" => []}, _} = take_push("turn")

      last = root |> written(job_id) |> List.last()
      assert last =~ ~s("text":"[Files attached with this message)
    end

    # **A file is named as there only when the job's folder shows it** (ticket 75): the folder is a
    # bind of the worker's directory, and a bind that is gone leaves an empty one. The agent is told
    # the file was not received, and so is the person, with the next turn's report.
    test "names a file as not received when the folder does not show it, and says so in the turn",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # The attached files' folder of this test's jobs only, as `Attachments.start/1` makes it.
      ForgeWorker.RecordingBind.watch(Path.join(root, "jobs"))

      job = origin |> chat() |> Map.put("attachments", [])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1, "files_lost" => []}, _} = take_push("turn")
      assert ForgeWorker.RecordingBind.bound?(Path.join([root, "jobs", job_id, "attachments"]))

      entry = attached("pixels")

      message = %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "look",
        "files" => [%{"file" => "shot.png", "size" => 6}],
        "not_received" => [],
        "attachments" => [entry]
      }

      # While the folder shows what the worker holds, the file is there.
      push(client, @topic, "message", message)
      {%{"turn" => 2, "files_lost" => []}, _} = take_push("turn")
      assert root |> written(job_id) |> List.last() =~ "Files attached with this message"

      # The bind is gone (the folder is an empty directory, and the sync reached the worker's own).
      ForgeWorker.RecordingBind.unmount(Path.join([root, "jobs", job_id, "attachments"]))
      push(client, @topic, "message", %{message | "message_id" => "m-3"})
      {%{"turn" => 3, "files_lost" => lost}, _} = take_push("turn")

      last = root |> written(job_id) |> List.last()
      assert last =~ "Attached but not received"
      assert last =~ ~s(\\"shot.png\\")
      refute last =~ "Files attached with this message"
      assert [%{"file" => "shot.png", "why" => why}] = lost
      assert why =~ "folder"
      # The agent reads the reason too.
      assert last =~ "it could not be put in the folder on this machine"

      # A refresh the mount refused is the same, and what was reported is not reported again.
      folder = Path.join([root, "jobs", job_id, "attachments"])
      ForgeWorker.RecordingBind.bind_ro(Path.join(root, "x"), folder)
      assert ForgeWorker.RecordingBind.bound?(folder)
      ForgeWorker.RecordingBind.watch(Path.join(root, "jobs"), refresh: {:error, :boom})
      push(client, @topic, "message", %{message | "message_id" => "m-4"})
      {%{"turn" => 4, "files_lost" => [%{"file" => "shot.png"}]}, _} = take_push("turn")
      assert root |> written(job_id) |> List.last() =~ "Attached but not received"
    end

    # A name the pool does not have cannot be in the folder, whatever the platform said.
    test "names a file the pool does not hold as not received", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("attachments", [])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "",
        "files" => [%{"file" => "ghost.png", "size" => 6}],
        "not_received" => [],
        "attachments" => []
      })

      {%{"turn" => 2, "files_lost" => [%{"file" => "ghost.png"}]}, _} = take_push("turn")
      assert root |> written(job_id) |> List.last() =~ "Attached but not received"
    end

    # A download that fails is the rule the old code had, which the folder's check does not replace:
    # nothing of the file is in the worker's directory, and the folder shows exactly that.
    test "names a file that could not be downloaded as not received, with the reason", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> Map.put("attachments", [])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      # The bytes served are not the ones the pool's hash is of.
      entry = Map.put(attached("pixels"), "hash", "sha256:" <> String.duplicate("0", 64))

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "look",
        "files" => [%{"file" => "shot.png", "size" => 6}],
        "not_received" => [],
        "attachments" => [entry]
      })

      {%{"turn" => 2, "files_lost" => [%{"file" => "shot.png", "why" => why}]}, _} =
        take_push("turn")

      assert why =~ "downloaded"
      last = root |> written(job_id) |> List.last()
      assert last =~ "Attached but not received"
      assert last =~ "it could not be downloaded to this machine"
      refute last =~ "Files attached with this message"
    end

    # `docs/measurements.md` § Session resume: the reopened process's total starts from what the
    # restored file's last `cost-state` says, and every turn reports its own running total beside
    # the session's. A conversation uploads after every turn, with its process still running, so
    # the file it reopens from holds no record for that process: the figure the platform kept is
    # the running total at the upload, which the harness does not carry.
    for {name, record, carried} <- [
          {"a file uploaded mid-process", "", 0},
          {"a file that ends in a cost-state",
           ~s({"type":"cost-state","sessionId":"sess-42","totalCostUSD":0.5}\n), 0.5}
        ] do
      test "a conversation reopened from #{name} reports what the process spent", context do
        %{client: client, origin: origin} = context
        connect_and_assert_join(client, @topic, %{}, :ok)
        assert_push(@topic, "ready", %{})

        session =
          ~s({"type":"user","sessionId":"sess-42","parentUuid":null,"uuid":"u1","message":{"content":"remember PELICAN"}}\n) <>
            unquote(record)

        test = self()

        ForgeTest.Config.put(:forge_worker, :req_options,
          plug: fn conn ->
            if conn.method == "GET" do
              Plug.Conn.send_resp(conn, 200, session)
            else
              {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)
              send(test, {:uploaded, conn.request_path, [], "", body})
              Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
            end
          end
        )

        # The platform kept 0.5 as the session's total at the last upload, in both.
        job =
          origin
          |> chat()
          |> put_in(["spec", "kind"], "chat")
          |> put_in(["spec", "prompt"], "Did it land?")
          |> Map.merge(%{
            "resume_session" => "sess-42",
            "fork_session" => true,
            "session" => %{
              "key" => "job/c1/session-s/3.jsonl",
              "token" => "get",
              "id" => "sess-42",
              "version" => "9.9.9",
              "cost_usd" => 0.5
            }
          })

        job_id = job["job_id"]
        push(client, @topic, "assign", job)
        {%{"turn" => 1, "harness" => first}, _} = take_push("turn")

        push(client, @topic, "message", %{
          "job_id" => job_id,
          "message_id" => "m-2",
          "text" => "and the second?"
        })

        {%{"turn" => 2, "harness" => second}, _} = take_push("turn")

        assert_in_delta first["cost_usd"], 0.01, 1.0e-9
        assert_in_delta first["session_cost_usd"], unquote(carried) + 0.01, 1.0e-9
        assert_in_delta second["cost_usd"], 0.02, 1.0e-9
        assert_in_delta second["session_cost_usd"], unquote(carried) + 0.02, 1.0e-9
      end
    end

    # A reopen on another machine: the carried session is restored, forked so that its turns,
    # numbered from one again, are not taken for the old process's, and the conversation is
    # told only that it was reopened — not handed the replay a cold reopen reads.
    test "a reopen resumes the carried session as a fork", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      session =
        ~s({"type":"user","sessionId":"sess-42","parentUuid":null,"uuid":"u1","message":{"content":"remember PELICAN"}}\n)

      test = self()

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn ->
          if conn.method == "GET" do
            Plug.Conn.send_resp(conn, 200, session)
          else
            {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)
            send(test, {:uploaded, conn.request_path, [], "", body})
            Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
          end
        end
      )

      job =
        origin
        |> chat()
        |> put_in(["spec", "kind"], "chat")
        |> put_in(["spec", "prompt"], "Did it land?")
        |> put_in(["spec", "replay"], "# The conversation so far\n")
        |> Map.merge(%{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session" => %{
            "key" => "job/c1/session-s/3.jsonl",
            "token" => "get",
            "id" => "sess-42",
            "version" => "9.9.9"
          }
        })

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1, "harness" => harness}, _} = take_push("turn")

      assert harness["session_id"] == "sess-42-fork"
      dir = Path.join([root, "jobs", job_id])
      assert File.read!(Path.join(dir, "fake-remembered.txt")) == "PELICAN\n"
      assert File.read!(Path.join(dir, "fake-args.txt")) =~ "--resume sess-42 --fork-session"

      opening = File.read!(Path.join(dir, "prompt.md"))
      assert opening =~ "# This conversation was reopened"
      assert opening =~ "Did it land?"
      refute opening =~ "conversation.md"
    end

    # A job's resume that finds nothing is re-queued cold by the platform; a conversation's is not,
    # so a session that will not download is a cold reopen, with the replay.
    test "a reopen whose session will not download starts cold, with the replay", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      store_answers(404, "no such key")

      job =
        origin
        |> chat()
        |> put_in(["spec", "kind"], "chat")
        |> put_in(["spec", "prompt"], "Did it land?")
        |> put_in(["spec", "replay"], "# The conversation so far\n")
        |> Map.merge(%{
          "resume_session" => "sess-42",
          "fork_session" => true,
          "session" => %{
            "key" => "job/c1/session-s/3.jsonl",
            "token" => "get",
            "id" => "sess-42",
            "version" => "9.9.9"
          }
        })

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      dir = Path.join([root, "jobs", job_id])
      refute File.read!(Path.join(dir, "fake-args.txt")) =~ "--resume"
      assert File.read!(Path.join(dir, "prompt.md")) =~ "conversation.md"
    end

    # A workflow job blocks on `Runner.await/1` and does everything after it. A conversation has
    # no after until a person says so, so the turn has to be reported — and committed — while
    # the process it came from is still running.
    test "reports each turn while it goes on running", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "turn" => 1, "commit" => commit}, _} = take_push("turn")
      assert String.length(commit) == 40

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "the second thing"
      })

      {%{"turn" => 2, "harness" => harness}, seen} = take_push("turn")
      assert harness["subtype"] == "success"

      # The cost of the turn, which is the one number the platform's daily cap is computed
      # from: a turn that reported none is a turn that spends nothing as far as the ceiling is
      # concerned, so a conversation could run all day against a cap it never moved. Cumulative
      # across the session on the real harness, which is what the fake reproduces — two turns
      # of a hundredth each.
      assert harness["cost_usd"] == 0.02

      # The message reached the harness, and the delivery says which message it was. The
      # harness echoes the text and not the id, so this correlation is the worker's own.
      assert Enum.any?(seen, fn
               {"delivered", %{"message_id" => id}} -> id == "m-2"
               _other -> false
             end)
    end

    # **Delivery is the one event that is acked** (protocol 15). It is what places a queued message
    # in the platform's fold, so one lost to a restart would leave the message drawn below the reply
    # that answered it. Unlike an event, it is kept until the platform answers, and sent again.
    test "a delivery is kept unacked, and goes again after a reconnect", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      say(context, job_id, "m-2", "hello")
      {%{"job_id" => ^job_id, "message_id" => "m-2"}, _} = take_push("delivered")
      assert {job_id, "delivered", "m-2"} in Link.unacked(client)

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)
      {%{"job_id" => ^job_id, "message_id" => "m-2"}, _} = take_push("delivered")
    end

    # An interrupted turn reports `error_during_execution` with a null result — exactly what a
    # genuine execution error reports. Only this worker knows it was asked to stop, so only it
    # can say so, and it says so in the turn it sends the platform. Left to the harness's own
    # payload, an operator's own Stop renders in their conversation as the harness having
    # failed. docs/design/conversations.md § Turns. The runner's own labelling is tested; that
    # the label survives into what crosses the channel was not.
    test "a turn the operator stopped is reported as interrupted, not as a failure", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_TURN_SECONDS", "5"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      # An ordinary turn says so too, which is what makes the flag worth reading.
      {%{"turn" => 1, "interrupted" => false}, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "SLOW please"
      })

      # Both arrive as casts on the conversation in the order they were sent, so the interrupt
      # is written after the message and cuts the turn that message starts.
      push(client, @topic, "interrupt", %{"job_id" => job_id})

      {%{"turn" => 2, "interrupted" => true, "harness" => harness}, _} = take_push("turn")

      # The harness still calls it an error. That is the point: the two are distinguished here
      # and nowhere else.
      assert harness["subtype"] == "error_during_execution"
      assert harness["is_error"] == true
    end

    # **The worker queues** (`docs/design/conversations.md` § Turns, protocol 15). The harness's own
    # queue folds a message sent while a tool runs into the turn in flight and echoes it late, so
    # the worker holds what arrives mid-turn and writes it, as one message, when the turn is over.
    defp deliveries(events) do
      for {"delivered", %{"message_id" => id}} <- events, do: id
    end

    defp written(root, job_id),
      do:
        root
        |> Path.join("jobs/#{job_id}/fake-lines.jsonl")
        |> File.read!()
        |> String.split("\n", trim: true)

    defp slow_chat(context, seconds \\ "2") do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_TURN_SECONDS", seconds}])
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, first} = take_push("turn")

      # The prompt's echo is not anyone's delivery, and no echo is reported as one.
      assert deliveries(first) == []
      job["job_id"]
    end

    defp say(context, job_id, id, text) do
      push(context.client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => id,
        "text" => text
      })
    end

    test "a message sent in a turn is held, and goes with the others as one message once the turn is over",
         context do
      job_id = slow_chat(context)

      say(context, job_id, "m-2", "SLOW first")
      say(context, job_id, "m-3", "second")
      say(context, job_id, "m-4", "third")

      # Only the message that found the agent idle was delivered while its turn ran: the others
      # are not delivered before the turn that held them back is reported.
      {%{"turn" => 2, "interrupted" => false}, before} = take_push("turn")
      assert deliveries(before) == ["m-2"]

      {%{"turn" => 3}, after_it} = take_push("turn")
      assert deliveries(after_it) == ["m-3", "m-4"]

      lines = written(context.root, job_id)
      assert length(lines) == 3
      assert List.last(lines) =~ "second\\n\\nthird"
    end

    test "a message sent in a turn is forced by its id, which interrupts the turn and then goes next",
         context do
      job_id = slow_chat(context, "5")

      say(context, job_id, "m-2", "SLOW first")
      say(context, job_id, "m-3", "second")
      push(context.client, @topic, "interrupt", %{"job_id" => job_id, "message_id" => "m-3"})

      {%{"turn" => 2, "interrupted" => true}, _} = take_push("turn")
      {%{"turn" => 3, "interrupted" => false}, after_it} = take_push("turn")
      assert deliveries(after_it) == ["m-3"]
    end

    test "a message sent in a turn cannot be forced once it has been written: the tap stops nothing",
         context do
      job_id = slow_chat(context)

      # `m-2` found the agent idle and was written, so it is the turn in flight. A tap naming it
      # is one that arrived after the agent took the message.
      say(context, job_id, "m-2", "SLOW first")
      push(context.client, @topic, "interrupt", %{"job_id" => job_id, "message_id" => "m-2"})

      {%{"turn" => 2, "interrupted" => false}, _} = take_push("turn")

      # Nor one the worker never held.
      say(context, job_id, "m-3", "SLOW again")
      push(context.client, @topic, "interrupt", %{"job_id" => job_id, "message_id" => "m-99"})
      {%{"turn" => 3, "interrupted" => false}, _} = take_push("turn")
    end

    test "a message sent in a turn is not discarded by Stop, which ends the turn and lets it go next",
         context do
      job_id = slow_chat(context, "5")

      say(context, job_id, "m-2", "SLOW first")
      say(context, job_id, "m-3", "second")
      push(context.client, @topic, "interrupt", %{"job_id" => job_id})

      {%{"turn" => 2, "interrupted" => true}, _} = take_push("turn")
      {%{"turn" => 3}, after_it} = take_push("turn")
      assert deliveries(after_it) == ["m-3"]
    end

    # Written to an idle Claude Code, the interrupt ends no turn and the one after it is
    # labelled interrupted: no push, and its `transition.json` dropped.
    test "a Stop that arrives with no turn in flight leaves the next turn alone", context do
      job_id = slow_chat(context)

      push(context.client, @topic, "interrupt", %{"job_id" => job_id})
      say(context, job_id, "m-2", "hello")

      {%{"turn" => 2, "interrupted" => false}, seen} = take_push("turn")
      assert deliveries(seen) == ["m-2"]
    end

    # What is left of the day, decided by the platform and passed through to the harness, which
    # refuses the turn at the ceiling rather than the worker refusing it afterwards.
    # docs/design/conversations.md § Spend has the cap enforced twice — by the harness, per
    # turn, and by the node once the day is gone. A conversation that dropped this on the floor
    # enforces it once, after the fact, which is the half that cannot stop a turn.
    test "the day's remaining allowance is counted, and the harness is given no ceiling",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin) |> Map.put("max_tokens", 1_500_000)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      refute File.read!(Path.join([root, "jobs", job_id, "fake-args.txt"])) =~ "max-budget"
    end

    # The transcript leaves the machine and the result carries the *key*, not the bytes. A
    # conversation that hibernated without one is one the platform can show nothing for — and
    # unlike a workflow job, whose path asserts this, the conversation copied the shape without
    # the assertion.
    test "the transcript goes to the store and the result carries its key", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done"})
      {%{"result" => result}, _} = take_push("hibernated")

      assert result["transcript"] == "job/j1/transcript-1.jsonl"

      # And it is really there, under the key the platform minted a token for, and there before the
      # terminal message was pushed (see the workflow job's test above for why that order matters).
      assert_received {:uploaded, "/store/job/j1/transcript-1.jsonl", ["Bearer put-token"],
                       _query, body}

      assert body =~ "\"type\":"
    end

    # A chat takes its own route to the runner (`Conversation.runner_opts/1`) and asks the driver
    # for a `mode: :streaming` command, so the workflow job's test of this proves nothing about it
    # — the same reason the push credential is asserted twice, just below. `CLAUDE.md` § Rules.
    test "the auto-updater is off in a chat's environment too", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      push(client, @topic, "assign", chat(origin))
      {%{"turn" => 1}, _} = take_push("turn")

      assert_receive {:slice, slice}
      assert {"DISABLE_AUTOUPDATER", "1"} in slice.env
    end

    # The second of the two places the push credential is marked `{:secret, _}`. A conversation
    # takes its own route to the runner — `Conversation.runner_opts/1`, not `Link.start_runner/4`
    # — so the workflow test above proves nothing about it, and CLAUDE.md § Rules says to fix
    # the class rather than the instance.
    test "the push credential reaches a chat as a secret, never as an argument", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = put_in(chat(origin), ["git", "token"], "push-secret")
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert_receive {:slice, slice}
      assert is_binary(slice.secrets_file)
      refute inspect(slice, limit: :infinity, printable_limit: :infinity) =~ "push-secret"
      refute List.keyfind(slice.env, "FORGE_GIT_TOKEN", 0)
    end

    # A conversation takes its own route to the runner (`Conversation.runner_opts/1`), so the
    # workflow job's test above proves nothing about it: its secrets reach the harness by name, and
    # a message that carries one comes back masked in the echo and in the uploaded transcript.
    test "a chat holds its secrets, and what it says of them leaves masked", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # The fake harness writes this word into its session file, so the session holds the value.
      job =
        origin
        |> chat(env: [{"FAKE_WORD", "sk_test_said-in-a-chat"}])
        |> put_in(["store", "session_prefix"], "job/c1/session-s/")
        |> put_in(["store", "session_token"], "session-token")
        |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_said-in-a-chat"})

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert_receive {:slice, slice}
      assert is_binary(slice.secrets_file)

      # `FAKE_WORD` is the test's own plain variable, set to the value so the session holds it.
      refute Enum.any?(slice.env, fn {name, value} ->
               name != "FAKE_WORD" and value == "sk_test_said-in-a-chat"
             end)

      assert_receive {:uploaded, "/store/job/c1/session-s/1.jsonl", _auth, _query, session}
      assert session =~ "remember [secret STRIPE_TEST_KEY]"

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "the key is sk_test_said-in-a-chat"
      })

      {turn, events} = take_push("turn")
      refute inspect({turn, events}, limit: :infinity, printable_limit: :infinity) =~ "said-in"

      assert inspect(events, limit: :infinity, printable_limit: :infinity) =~
               "[secret STRIPE_TEST_KEY]"

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done"})
      {%{"result" => _result} = hibernated, _} = take_push("hibernated")
      refute inspect(hibernated, limit: :infinity, printable_limit: :infinity) =~ "said-in"

      assert_receive {:uploaded, "/store/job/j1/transcript-1.jsonl", _auth, _query, transcript}
      refute transcript =~ "said-in"
    end

    # The conversation's own route to the same rule as a workflow job's: secrets that will not
    # open — sealed for another job — stop it before a harness starts.
    test "a chat whose secrets do not open fails before it starts", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_x"})
      job = Map.put(job, "secrets", sealed_secrets(%{}, "another").sealed)
      job_id = job["job_id"]

      ExUnit.CaptureLog.capture_log(fn ->
        push(client, @topic, "assign", job)
        {%{"job_id" => ^job_id, "reason" => reason}, _before} = take_push("failed")
        assert reason == "the conversation's secrets would not open"
      end)

      refute File.exists?(Path.join([root, "jobs", job["spec"]["job_id"], "fake-args.txt"]))
    end

    # The report a chat ends with carries its result, and a result can carry what the agent wrote —
    # a harness that died says why with its last line of stderr (`Runner`'s `with_stderr/2`). The
    # fake harness's stderr never reaches a chat's result here, so the result is handed to the
    # conversation directly and the runner stopped before it can send its own.
    test "the report a chat ends with is masked", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_on-stderr"})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      conversation = ForgeWorker.Job.Conversation.whereis(job_id)
      %{runner: runner} = :sys.get_state(conversation)

      send(
        conversation,
        {:ended, job_id,
         %ForgeCore.Job.Result{
           status: :finished,
           reason: "stderr: could not use sk_test_on-stderr"
         }}
      )

      Process.exit(runner, :kill)

      {%{"job_id" => ^job_id, "reason" => reason} = hibernated, _} = take_push("hibernated")
      assert reason == "stderr: could not use [secret STRIPE_TEST_KEY]"
      refute inspect(hibernated, limit: :infinity, printable_limit: :infinity) =~ "on-stderr"
    end

    test "closing ends it and gives the machine back", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done talking"})

      {%{"job_id" => ^job_id, "reason" => "done talking", "turns" => 1, "result" => result}, _} =
        take_push("hibernated")

      # A conversation has no outcome, ever. Left to `Outcome.decide/2` the last turn would be
      # read for a declared outcome and the spec's own list consulted, handing the engine
      # something to act on for a job with no state to leave and no transition to select.
      assert result["outcome"] == nil
      assert result["declared_outcome"] == nil
      assert result["status"] == "finished"

      assert Link.running(client) == []
    end

    # The platform resolved which model this runs on — a state's, then the project's — because it
    # knows the state and the project and this machine knows neither. What the machine was built
    # with is what is left when nobody upstream had an opinion.
    test "the spec's model reaches the harness, over the machine's", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        executable: stand_in_executable(:claude),
        model: "the-machines"
      )

      job = chat(origin)
      job_id = job["job_id"]
      spec = Map.put(job["spec"], "model", "the-specs")
      push(client, @topic, "assign", Map.put(job, "spec", spec))

      {%{"turn" => 1}, _} = take_push("turn")

      args = File.read!(Path.join([root, "jobs", job_id, "fake-args.txt"]))
      assert args =~ "--model the-specs"
      refute args =~ "the-machines"
    end

    test "a spec that names no model leaves the machine's alone", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        executable: stand_in_executable(:claude),
        model: "the-machines"
      )

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, _} = take_push("turn")

      assert File.read!(Path.join([root, "jobs", job_id, "fake-args.txt"])) =~
               "--model the-machines"
    end

    test "the spec's effort reaches the harness, over the machine's", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        executable: stand_in_executable(:claude),
        effort: "the-machines"
      )

      job = chat(origin)
      job_id = job["job_id"]
      spec = Map.put(job["spec"], "effort", "the-specs")
      push(client, @topic, "assign", Map.put(job, "spec", spec))

      {%{"turn" => 1}, _} = take_push("turn")

      args = File.read!(Path.join([root, "jobs", job_id, "fake-args.txt"]))
      assert args =~ "--effort the-specs"
      refute args =~ "the-machines"
    end

    test "a spec that names no effort leaves the machine's alone", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        executable: stand_in_executable(:claude),
        effort: "the-machines"
      )

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, _} = take_push("turn")

      assert File.read!(Path.join([root, "jobs", job_id, "fake-args.txt"])) =~
               "--effort the-machines"
    end

    # The conversation starts its runner through a path of its own (`Conversation.runner_opts/1`),
    # so the credential reaching it is a separate claim from a workflow job's.
    test "a conversation runs on the credential its assignment carries", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> with_credential("sk-ant-oat01-the-chats")
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, _} = take_push("turn")

      assert File.read!(Path.join([root, "jobs", job["job_id"], "fake-env.txt"])) =~
               "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-the-chats"

      # Held for the life of the conversation, and still only sealed: in the link, in the
      # conversation process, and in the runner it keeps — each of which a crash report prints.
      conversation = :sys.get_state(client).assigns.jobs[job["job_id"]].task
      runner = :sys.get_state(conversation).runner

      for pid <- [client, conversation, runner] do
        refute inspect(:sys.get_state(pid), limit: :infinity, printable_limit: :infinity) =~
                 "sk-ant-oat01-the-chats"
      end
    end

    test "a branch that is not there is reported as failed, not forgotten", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin) |> Map.put("git", %{"url" => origin, "branch" => "chat/nope"})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => reason}, _} = take_push("failed")
      assert reason =~ "chat/nope"
    end

    # A conversation has no result and never calls `Jobs.complete/2`, so a proposal it wrote
    # reaches the platform on the turn or not at all. `out/` is not committed either, which is
    # why it cannot wait for the conversation to close: an idle timeout nobody is present for
    # would take it with the machine.
    test "a proposal written during a turn goes out with that turn", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {_first, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "PROPOSE a follow-up"
      })

      {%{"turn" => 2, "proposals" => proposals}, _} = take_push("turn")

      assert proposals["score-table.md"]["title"] == "Extract the score table"
    end

    defp page_chat(origin) do
      origin
      |> chat()
      |> Map.put("outputs", %{"prefix" => "job/c1/out/", "token" => "out-token"})
    end

    defp say_for_turn(client, job, id, text) do
      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => id,
        "text" => text
      })

      {turn, _} = take_push("turn")
      turn
    end

    test "a conversation is told where the pages' door is, as a job is", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :slice, RecordingSlice)
      ForgeTest.Config.put(:forge_worker, :slice_reporter, self())
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> page_chat() |> put_in(["git", "token"], "push-secret")
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert_receive {:slice, slice}
      assert {"FORGE_PAGES_URL", "http://platform.test/job/pages"} in slice.env
      assert {"FORGE_MCP_URL", "http://platform.test/mcp"} in slice.env
      assert {"FORGE_API_URL", "http://platform.test/api/v1"} in slice.env

      push(client, @topic, "close", %{"job_id" => job["job_id"], "reason" => "done"})
      take_push("hibernated")
    end

    test "a folder that is not a page, and the platform's library, are reported with why",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = page_chat(origin)
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert %{"invalid_pages" => invalid, "pages" => %{}} =
               say_for_turn(client, job, "m-2", "BADPAGE")

      assert invalid["draft"] =~ "index.html"

      assert %{"pages" => %{"form" => _files}} = say_for_turn(client, job, "m-3", "PAGE the form")

      # Refused with why, and the page as it was is still the page: nothing new to report of it.
      assert %{"pages" => same, "invalid_pages" => invalid} =
               say_for_turn(client, job, "m-4", "PAGELIB")

      assert same == %{}
      assert invalid["form/forge-page.js"] =~ "library"

      push(client, @topic, "close", %{"job_id" => job["job_id"], "reason" => "done"})
      take_push("hibernated")
    end

    # A conversation has no result, so a document it wrote reaches the platform with a turn or
    # not at all — and `out/` is not committed, so waiting for the end would lose it to an idle
    # timeout nobody was there for.
    test "a document written during a turn goes out with that turn, and every turn after",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {%{"turn" => 1, "documents" => none}, _} = take_push("turn")
      assert none == %{}

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "WRITE the notes"
      })

      {%{"turn" => 2, "documents" => documents, "invalid_documents" => invalid}, _} =
        take_push("turn")

      assert documents == %{"notes.md" => "# Notes\n\nWhat the conversation found.\n"}
      assert invalid == %{}

      # Still there next turn: the platform records by content, so this costs nothing and a
      # turn that was never acked cannot be the only one that carried it.
      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-3",
        "text" => "thanks"
      })

      {%{"turn" => 3, "documents" => again}, _} = take_push("turn")
      assert again == documents
    end

    # A transition is not a document: it is an instruction, and it travels on the turn that asked
    # for it and no other (`docs/design/conversations.md` § Taking a transition). The turn before
    # and the turn after must carry neither key, or the platform would take the same transition
    # again on every turn until the conversation ended.
    test "a transition asked for during a turn goes out with that turn, and only that turn",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {first, _} = take_push("turn")
      refute Map.has_key?(first, "transition_request")
      refute Map.has_key?(first, "invalid_transition_request")

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "MOVE it back"
      })

      {%{"turn" => 2} = second, _} = take_push("turn")

      assert second["transition_request"] == %{
               "to" => "implementing",
               "comment" => "the tests were the problem"
             }

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-3",
        "text" => "thanks"
      })

      {%{"turn" => 3} = third, _} = take_push("turn")
      refute Map.has_key?(third, "transition_request")
      refute Map.has_key?(third, "invalid_transition_request")
    end

    # **An interrupted turn's request is removed unread.** The gate `invoke.json` has, for the
    # reason it has it (`runner.ex`'s `invocations/3`): the person cut the agent off, a file
    # half-written when that happened is not a request anybody made, and `push_reply/1` — the
    # thing that would have told somebody — is the one step an interrupted turn skips.
    test "a request written before an interrupt is dropped, and gone for the next turn too",
         context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_TURN_SECONDS", "5"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "PREMOVE SLOW please"
      })

      push(client, @topic, "interrupt", %{"job_id" => job_id})

      {%{"turn" => 2, "interrupted" => true} = second, _} = take_push("turn")
      refute Map.has_key?(second, "transition_request")
      refute Map.has_key?(second, "invalid_transition_request")

      # Removed, not merely skipped: a file left behind would be read as a fresh request by
      # the very next turn, which is the interrupt applied one turn late.
      refute File.exists?(Path.join([root, "jobs", job_id, "transition.json"]))

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-3",
        "text" => "never mind"
      })

      {%{"turn" => 3} = third, _} = take_push("turn")
      refute Map.has_key?(third, "transition_request")
    end

    # The other half of the clean-turn rule, which the note asserts and nothing drove: a turn the
    # harness ended on an error, and one whose subtype says success while `is_error` says
    # otherwise — a budget stop. Both have the file removed unread, as an interrupt does.
    test "a request on a turn that ended badly is dropped, by subtype and by is_error", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      for {text, index} <- [{"ERRMOVE now", 2}, {"BUDGETMOVE now", 3}] do
        push(client, @topic, "message", %{
          "job_id" => job_id,
          "message_id" => "m-#{index}",
          "text" => text
        })

        {%{"turn" => ^index} = turn, _} = take_push("turn")

        refute Map.has_key?(turn, "transition_request"), text
        refute Map.has_key?(turn, "invalid_transition_request"), text
        refute File.exists?(Path.join([root, "jobs", job_id, "transition.json"])), text
      end
    end

    # A file that is not a request is reported as one that is not, rather than dropped: the
    # agent asked for something and has to be told nothing happened.
    test "a transition file the worker cannot read goes out as invalid", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {_first, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "BADMOVE please"
      })

      {%{"turn" => 2} = second, _} = take_push("turn")
      refute Map.has_key?(second, "transition_request")
      assert second["invalid_transition_request"] =~ "transition.json is not valid JSON"
    end

    # The comment is the agent's own text, so it is masked like everything else a turn carries.
    # Merged into the payload after the masking wrap would have sent the value through verbatim.
    test "a secret in the request's comment is masked", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> chat() |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_in-a-comment"})
      push(client, @topic, "assign", job)
      {_first, _} = take_push("turn")

      File.write!(
        Path.join([root, "jobs", job["job_id"], "transition.json"]),
        ~s({"to": "implementing", "comment": "as sk_test_in-a-comment said"})
      )

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "thanks"
      })

      {%{"turn" => 2} = second, _} = take_push("turn")
      assert second["transition_request"]["comment"] == "as [secret STRIPE_TEST_KEY] said"
    end

    # What the worker refuses goes to the platform too, with why, so the page can list it: a
    # document that did not arrive has to be visible rather than merely absent. Every other test
    # left `out/` clean, and a turn that always sent no refusals passed them all.
    test "a file the worker refuses goes out with the turn, with why", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      File.write!(Path.join([root, "jobs", job["job_id"], "out", "image.png"]), <<0xFF, 0xFE, 0>>)

      push(client, @topic, "message", %{
        "job_id" => job["job_id"],
        "message_id" => "m-2",
        "text" => "thanks"
      })

      {%{"turn" => 2, "documents" => documents, "invalid_documents" => invalid}, _} =
        take_push("turn")

      refute Map.has_key?(documents, "image.png")
      assert invalid["image.png"] =~ "UTF-8"
    end

    # The folder is what a ticket chat is told to read, so it has to be there before the first
    # message is delivered — `Dir.prepare/3` clears `inputs/` and `out/` and nothing else, which
    # is why it can be written first.
    test "what already ran on the ticket is laid out before the harness starts", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        chat(origin)
        |> Map.put("history", [
          %{"dir" => "planning/1", "metadata" => "# planning, attempt 1\n"},
          %{"dir" => "implementing/2", "metadata" => "# implementing, attempt 2\n"}
        ])

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      history = Path.join([root, "jobs", job_id, "history"])
      assert File.read!(Path.join(history, "planning/1/job.md")) =~ "planning, attempt 1"
      assert File.read!(Path.join(history, "implementing/2/job.md")) =~ "implementing, attempt 2"
    end

    # The name arrives over the channel and is joined to a path. Checked against the same model
    # the write uses rather than against the string.
    test "a history folder that would leave the job directory is refused", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        chat(origin)
        |> Map.put("history", [%{"dir" => "../../escaped", "metadata" => "nope"}])

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      refute File.exists?(Path.join([root, "jobs", "escaped"]))
      refute File.exists?(Path.join(root, "escaped"))
      # And the conversation still ran: bad context is not a reason to refuse to talk.
      assert File.dir?(Path.join([root, "jobs", job_id]))
    end

    test "going idle closes it without anyone asking", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, idle_ms: 300)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => "idle"}, _} = take_push("hibernated")
    end

    # The timer is set when a message arrives and a turn may outlast it. Closing in the middle of
    # the turn would leave the message held behind it unwritten.
    test "going idle waits for the turn in flight, and the messages held behind it", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, idle_ms: 500, env: [{"FAKE_TURN_SECONDS", "2"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      say(context, job_id, "m-2", "SLOW first")
      say(context, job_id, "m-3", "second")

      {%{"turn" => 2, "interrupted" => false}, _} = take_push("turn")
      {%{"turn" => 3}, after_it} = take_push("turn")
      assert deliveries(after_it) == ["m-3"]

      {%{"job_id" => ^job_id, "reason" => "idle"}, _} = take_push("hibernated")
    end
  end
end
