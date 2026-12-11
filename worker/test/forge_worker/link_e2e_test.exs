defmodule ForgeWorker.LinkE2ETest do
  @moduledoc """
  The worker's end of the protocol, against a simulated platform: what it says on joining,
  what it does with an assignment, and what it keeps saying until it is acked.

  What of the link needs the real thing — the git the job's checkout is made with, a wait on the
  link's own state that nothing in this BEAM drives, the files a job may link — is here;
  `ForgeWorker.LinkTest` has the rest, on the seams.

  **Why end to end.** A worker's link run against real git on a real repository, real harness
  scripts and real timers: each test below does one of them itself (`git!`, a wait on a state the
  test does not drive, a `refute` that is a deadline, a link to a file outside the job), which is
  what the inventory (`docs/design/testing/inventory-95.tsv`) records for it.
  """

  use ForgeTest.Case, tier: :e2e, async: true

  import Slipstream.SocketTest

  import ForgeWorker.Fixtures

  alias ForgeWorker.Link
  alias ForgeWorker.LinkTest.UserSlice

  @topic "worker:w-1"

  setup do
    origin = Path.join(tmp_dir("origin"), "project.git")
    work = tmp_dir("seed")
    git!(nil, ["init", "--bare", "--quiet", origin])
    git!(nil, ["clone", "--quiet", origin, work])
    git!(work, ["config", "user.name", "seed"])
    git!(work, ["config", "user.email", "seed@forge"])
    File.write!(Path.join(work, "README.md"), "# Game\n")
    git!(work, ["add", "."])
    git!(work, ["commit", "--quiet", "-m", "seed"])
    git!(work, ["branch", "-M", "main"])
    git!(work, ["push", "--quiet", "origin", "main"])
    git!(work, ["push", "--quiet", "origin", "main:ticket/1"])
    git!(nil, ["-C", origin, "symbolic-ref", "HEAD", "refs/heads/main"])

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

    ForgeTest.Config.put(:forge_worker, :harness_opts, executable: fake_executable())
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
  # per harness line before its result. `within` is how long each wait may take: a wait ends the
  # moment its push arrives, so a long one costs a passing test nothing.
  defmacrop take_push(until, within \\ 5_000) do
    quote do
      Enum.reduce_while(1..50, [], fn _i, seen ->
        assert_push(@topic, name, payload, ref, unquote(within))
        Process.put(:last_push_ref, ref)

        if name == unquote(until),
          do: {:halt, {payload, Enum.reverse(seen)}},
          else: {:cont, [{name, payload} | seen]}
      end)
    end
  end

  defp last_push_ref, do: Process.get(:last_push_ref)

  # The request Codex was started with is kept by the stand-in (`test/support/fake_codex.sh`).
  defp assert_codex_thread_has_no_machine_dials(root, job_id) do
    request = File.read!(Path.join([root, "jobs", job_id, "fake-thread.json"]))
    # Both requests are there: the model goes in the first and the effort in the second.
    assert request =~ ~s("method":"thread/start")
    assert request =~ ~s("method":"turn/start")
    refute request =~ "from-the-machine"
    refute request =~ ~s("model")
    refute request =~ ~s("effort")
  end

  defp wait_until(fun, attempts \\ 1_500) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      # outside: the link's own state, which nothing in this BEAM announces (a reason this module is end to end)
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  # What the job's user went through, oldest first: `UserSlice`'s reports.
  defp user_story(acc \\ []) do
    receive do
      {:user, event} -> user_story([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp as_user(events), do: for({:as, command} <- events, do: command)

  # Nothing ran as the user once it was gone, and nothing ran before it had the tree.
  defp in_order!(events) do
    first_own = Enum.find_index(events, &match?({:own, _}, &1))
    first_as = Enum.find_index(events, &match?({:as, _}, &1))
    first_leave = Enum.find_index(events, &match?({:leave, _, _}, &1))

    last_as =
      events |> Enum.with_index() |> Enum.filter(&match?({{:as, _}, _}, &1)) |> List.last()

    assert match?({:enter, _}, hd(events)), "the user was not made first: #{inspect(events)}"
    assert first_own < first_as, "git ran before the tree was the user's: #{inspect(events)}"
    assert first_leave, "the user never went: #{inspect(events)}"
    assert elem(last_as, 1) < first_leave, "git ran after the user went: #{inspect(events)}"
  end

  # A store that answers every request the same way, and not with what was asked for.
  defp store_answers(status, body) do
    ForgeTest.Config.put(:forge_worker, :req_options,
      plug: fn conn -> Plug.Conn.send_resp(conn, status, body) end
    )
  end

  defp git!(dir, args) do
    args = if dir, do: ["-C", dir | args], else: args
    {out, status} = System.cmd("git", args, stderr_to_stdout: true)
    if status != 0, do: raise("git #{Enum.join(args, " ")} failed: #{out}")
    out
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

    # Every harness the machine can run, each with its version: the configured one always, and
    # Codex when its binary answers (`docs/design/worker-channel.md` § Protocol 11).
    test "the harnesses it can run are offered, each with its version", %{socket: socket} do
      previous = ForgeTest.Config.get_env(:forge_worker, :harness_opts)

      on_exit(fn ->
        if previous,
          do: ForgeTest.Config.put(:forge_worker, :harness_opts, previous),
          else: ForgeTest.Config.delete(:forge_worker, :harness_opts)
      end)

      # No `codex` here: the one harness it has is offered alone, and the old key is its first.
      ForgeTest.Config.put(:forge_worker, :harness_opts, codex_executable: "/nonexistent/codex")
      assert %{"harness" => primary, "harnesses" => [offered]} = Link.ready_payload(socket)
      assert offered == primary

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        codex_executable: fake_codex_executable()
      )

      assert %{"harnesses" => [^primary, codex]} = Link.ready_payload(socket)

      assert %{
               "driver" => "codex",
               "name" => "Codex",
               "version" => "9.9.9",
               "credential" => "per_job"
             } = codex

      assert "high" in codex["efforts"]

      # Claude Code's own binary, model and effort are not Codex's: with them configured and no
      # `codex` of its own, the machine offers no Codex, rather than probing `claude`. The Codex
      # path is named and absent, because the default is whatever `codex` is on this machine's `PATH`
      # — and a worker image has one.
      ForgeTest.Config.put(:forge_worker, :harness_opts,
        codex_executable: "/nonexistent/codex",
        executable: fake_codex_executable(),
        model: "opus",
        effort: "high"
      )

      assert %{"harnesses" => [_only]} = Link.ready_payload(socket)

      # And with no `:codex_executable` at all the probe asks `codex` on the PATH, which a worker
      # image puts a real one on, so the gate's own command machine may offer it. What must not be
      # offered is Codex answering from Claude Code's binary.
      ForgeTest.Config.put(:forge_worker, :harness_opts,
        executable: fake_codex_executable(),
        model: "opus",
        effort: "high"
      )

      %{"harnesses" => harnesses} = Link.ready_payload(socket)
      refute Enum.any?(harnesses, &match?(%{"driver" => "codex", "version" => "9.9.9"}, &1))
    end

    # `FORGE_CLAUDE_MODEL` and `FORGE_CLAUDE_EFFORT` are Claude Code's dials. A Codex job whose spec
    # names neither is to get Codex's own default (`docs/design/codex.md`), and every site that
    # builds a driver's options goes through `Harness.machine_opts/2` to get that: a workflow job
    # (`Link.start_runner/6`) and a chat (`Conversation.runner_opts/1`) take their own routes.
    test "a Codex job is not given the machine's Claude model or effort", %{
      client: client,
      origin: origin,
      root: root
    } do
      previous = ForgeTest.Config.get_env(:forge_worker, :harness_opts)

      on_exit(fn ->
        if previous,
          do: ForgeTest.Config.put(:forge_worker, :harness_opts, previous),
          else: ForgeTest.Config.delete(:forge_worker, :harness_opts)

        ForgeTest.Config.delete(:forge_worker, :extra_env)
      end)

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        codex_executable: fake_codex_executable(),
        model: "opus-from-the-machine",
        effort: "effort-from-the-machine"
      )

      ForgeTest.Config.put(:forge_worker, :extra_env, [{"FAKE_CODEX_SCENARIO", "success"}])
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      workflow = Map.put(assignment(origin), "harness", "codex")
      push(client, @topic, "assign", workflow)
      {%{"result" => _result}, _events} = take_push("result")

      assert_codex_thread_has_no_machine_dials(root, workflow["spec"]["job_id"])
    end

    # `codex-update.service`'s report rides Codex's own entry: with its version when it is installed,
    # and alone — without a `credential`, so that the platform gives it no job — when the install
    # failed and there is no binary to answer (`docs/design/codex.md` § On the image).
    test "Codex's update attempt rides its own offer", %{socket: socket, root: root} do
      previous = ForgeTest.Config.get_env(:forge_worker, :harness_opts)

      on_exit(fn ->
        if previous,
          do: ForgeTest.Config.put(:forge_worker, :harness_opts, previous),
          else: ForgeTest.Config.delete(:forge_worker, :harness_opts)
      end)

      File.write!(
        Path.join(root, "codex-update.json"),
        ~s|{"outcome":"failed","error":"curl: (6) could not resolve host"}|
      )

      ForgeTest.Config.put(:forge_worker, :harness_opts, codex_executable: "/nonexistent/codex")
      assert %{"harnesses" => [primary, failed]} = Link.ready_payload(socket)
      refute Map.has_key?(primary, "update")

      assert failed == %{
               "driver" => "codex",
               "name" => "Codex",
               "update" => %{"outcome" => "failed", "error" => "curl: (6) could not resolve host"}
             }

      File.write!(Path.join(root, "codex-update.json"), ~s|{"outcome":"succeeded"}|)

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        codex_executable: fake_codex_executable()
      )

      assert %{"harnesses" => [_primary, codex]} = Link.ready_payload(socket)
      assert codex["update"] == %{"outcome" => "succeeded"}
      assert codex["credential"] == "per_job"
    end

    # A `codex` that answers `--version` with no `codex-code-mode-host` beside it was offered, and
    # took Codex jobs it could run no command for. Now its entry says why and carries **no
    # `credential`**, which `Forge.Workers.runs?/2` reads as "does not run it", and keeps whatever
    # the update said so the operator reads both.
    test "a codex with no host beside it is listed with its problem and no credential", %{
      socket: socket,
      root: root
    } do
      previous = ForgeTest.Config.get_env(:forge_worker, :harness_opts)

      on_exit(fn ->
        if previous,
          do: ForgeTest.Config.put(:forge_worker, :harness_opts, previous),
          else: ForgeTest.Config.delete(:forge_worker, :harness_opts)
      end)

      File.write!(Path.join(root, "codex-update.json"), ~s|{"outcome":"succeeded"}|)
      codex = stage_fake_codex(tmp_dir("codex"), host: false)
      ForgeTest.Config.put(:forge_worker, :harness_opts, codex_executable: codex)

      assert %{"harnesses" => [_primary, entry]} = Link.ready_payload(socket)

      assert entry == %{
               "driver" => "codex",
               "name" => "Codex",
               "version" => "9.9.9",
               "problem" => "codex-code-mode-host missing beside #{Path.dirname(codex)}",
               "update" => %{"outcome" => "succeeded"}
             }

      # The same machine with the host put there is offered, with no `problem` key at all.
      File.write!(Path.join(Path.dirname(codex), "codex-code-mode-host"), "#!/bin/sh\n")
      File.chmod!(Path.join(Path.dirname(codex), "codex-code-mode-host"), 0o755)
      assert %{"harnesses" => [_primary, whole]} = Link.ready_payload(socket)
      assert whole["credential"] == "per_job"
      refute Map.has_key?(whole, "problem")
    end
  end

  # `last_seen_at` is written by every heartbeat, and a worker the platform has not heard from
  # within `worker_timeout_ms` has its jobs re-queued, its machine destroyed and its row marked
  # `destroyed` — docs/design/worker-channel.md § When the machine goes away. Nothing in this
  # suite had ever seen one sent, so a worker that stopped heartbeating would have been swept
  # mid-job with the suite green. The interval is shortened for the test; see `Link.heartbeat_ms/0`.
  test "it heartbeats on its own, saying what it is running", context do
    %{client: client, origin: origin, root: root} = context
    ForgeTest.Config.put(:forge_worker, :heartbeat_ms, 100)

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin, scenario: "hang")
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"running" => running}, _events} = take_push("heartbeat")
    assert running == [%{"job_id" => job_id, "attempt" => 1}]

    # A job is running from the moment it is taken, so the heartbeat can arrive while its clone
    # and its harness are still writing under `root` — which `on_exit` removes, and a removal
    # racing a write fails this test for nothing it asserts. The fake's last new file is the mark
    # that both are done.
    last = Path.join([root, "jobs", job["spec"]["job_id"], "fake-env-all.txt"])
    wait_until(fn -> File.exists?(last) end)
  end

  # How full the machine is, for the workers page, on a timer of its own and apart from the
  # heartbeat: the heartbeat is written to the row and this is written nowhere
  # (`docs/design/worker-channel.md` § Live figures).
  test "it reports how full it is on its own, and a CPU figure from the second reading", %{
    client: client
  } do
    ForgeTest.Config.put(:forge_worker, :stats_ms, 100)

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    assert_push(@topic, "stats", first, _ref, 10_000)
    refute Map.has_key?(first, "cpu")
    assert first["memory_total"] > 0
    assert first["memory_used"] <= first["memory_total"]
    assert first["disk_used"] <= first["disk_total"]

    assert_push(@topic, "stats", second, _ref, 10_000)
    assert is_float(second["cpu"])
  end

  describe "a platform that refuses it" do
    # And it stops what it is running: nothing it reports from here can reach the platform, which
    # puts a refused machine's jobs back in the queue (`docs/design/worker-channel.md` § Versions).
    # A permanent machine that ran on would spend their credentials on runs nobody records.
    test "a refused join stops what the machine is running, and reports none of it", context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 60_000)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        disconnect(client, :closed)
        accept_connect(client)
        assert_join(@topic, %{}, {:error, %{"reason" => "destroyed"}})
      end)

      wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
      assert Link.unacked(client) == []
    end

    # After a reconnect a retired row is turned away at the socket — `WorkerSocket.connect/3`
    # answers 403 before any join — so the refused-join path above never hears of it.
    test "a connection the platform refuses stops what the machine is running", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        disconnect(client, {:error, {:upgrade_failure, %{status_code: 403}}})
        wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
      end)

      assert Link.unacked(client) == []
    end
  end

  test "a worker whose harness binary is missing still goes ready, and says whose it is", %{
    client: client
  } do
    ForgeTest.Config.put(:forge_worker, :harness_opts, executable: "/nonexistent/claude")

    connect_and_assert_join(client, @topic, %{}, :ok)

    assert_push(@topic, "ready", %{"harness" => harness})

    # A version nobody could read is `nil` on the wire and not the string "nil": the offer is
    # encoded by walking it and turning atoms into strings, and `nil` is an atom. The platform
    # renders this figure straight onto the workers page, where "nil" would read as a version.
    assert harness["version"] == nil
    assert harness["driver"] == "claude_code"
    assert harness["credential"] == "per_job"
  end

  # A branch somebody else moved during the run (`docs/design/worker-channel.md` § Protocol 17):
  # nothing is pushed to it, the run's work is kept under the job's own ref, and the result — a
  # finished one, with no commit — says where everything is and the outcome the run ended on.
  test "a branch that moved during the run reports branch_moved and keeps the work", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin, scenario: "moves_branch")
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    assert %{"lease" => lease, "kept" => kept, "remote" => remote, "outcome" => "done"} =
             result["branch_moved"]

    assert result["commit"] == nil
    assert length(Enum.uniq([lease, kept, remote])) == 3

    {branch, 0} = System.cmd("git", ["-C", origin, "rev-parse", "refs/heads/ticket/1"])
    {held, 0} = System.cmd("git", ["-C", origin, "rev-parse", "refs/forge/kept/#{job_id}"])
    # The person's commit is still the branch; the job's work is under its own ref.
    assert String.trim(branch) == remote
    assert String.trim(held) == kept

    {message, 0} = System.cmd("git", ["-C", origin, "log", "-1", "--format=%s", remote])
    assert message =~ "A person's commit"
  end

  # And with nowhere to put it — an assignment with no key — nothing is attempted.
  test "a transcript with no key to go to is not uploaded", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = origin |> assignment() |> Map.put("store", %{})
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    assert result["outcome"] == "converged"
    assert result["transcript"] == nil
    refute_received {:uploaded, _path, _authorization, _query, _body}
  end

  test "an assignment is run, and its events and result reported", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, before} = take_push("result")

    # Everything the harness said, in order, as events on this job.
    assert [{"event", %{"event" => %{"type" => "job.harness.started"}}} | _rest] = before

    assert Enum.all?(before, fn {name, payload} ->
             name == "event" and payload["job_id"] == job_id
           end)

    assert result["status"] == "finished"
    assert result["outcome"] == "converged"
    assert result["transcript"] == "job/j1/transcript-1.jsonl"

    # The transcript went to the key the platform minted a token for, and nowhere else — and it was
    # in the store *before* the result that says the run is over was pushed: `assert_received`, not
    # `assert_receive`, which would wait for it. The platform ends a job's store tokens when it
    # records the job as ended, which is this result (`docs/design/storage.md` § Serving), so a
    # worker that reported first and uploaded after would find its token refused.
    assert_received {:uploaded, "/store/job/j1/transcript-1.jsonl", authorization, query, body}

    # In the header, and *not* in the URL: a query string reaches every proxy log between the
    # worker and the platform. docs/design/storage.md § The token is a header.
    assert authorization == ["Bearer put-token"]
    refute query =~ "put-token"
    assert body =~ "\"type\":"

    # The agent's work reached the branch before the result was sent.
    assert git!(nil, ["-C", origin, "show", "refs/heads/ticket/1:CHANGED.md"]) =~ "by the agent"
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

    test "leaves the ticket branch where it found it, whatever the run left in the tree",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"])
      job = reviewing(origin, scenario: "leaves_dirty")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _events} = take_push("result")

      # The run itself converged: its document is its output, and it was accepted.
      assert %{"status" => "finished", "outcome" => "converged"} = result

      # And nothing of its tree reached the branch — not the tracked file it modified, not the
      # untracked one it wrote, and no commit at all.
      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) == before
    end

    # **Criterion 1's workflow half.** An integrating run that ends with its conflict still open
    # fails with the paths in its reason, not with `fatal: Cannot do a soft reset in the middle of
    # a merge` — which is what forge#2 was left holding, and what a person reading the ticket's
    # error had to work out for themselves. `inspect/1` of the reason is what crosses the channel.
    test "a run that ends mid-conflict fails with the paths in its reason", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = diverge(origin, "ticket/1", "# Game, the ticket's\n")
      diverge(origin, "main", "# Game, another ticket's\n")

      job =
        origin
        |> assignment(scenario: "conflicted_merge")
        |> put_in(["git", "default_branch"], "main")

      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "reason" => reason}, _events} = take_push("failed")

      assert reason =~ "merge_unresolved"
      assert reason =~ "README.md"
      assert reason =~ "push"
      refute reason =~ "soft reset"

      # And the conflicted tree reached nothing: the branch is where the run found it.
      assert rev(origin, "refs/heads/ticket/1") == before
    end

    # The second of criterion 1's three endings: the run fails on its own, with the tree dirty.
    # It reaches `keep/4` through the same join as a converged one, so this is cover by
    # construction rather than a separate path — but the criterion names the ending, and an
    # argument is not a test.
    test "a failed run leaves the ticket branch where it found it too", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"])
      job = reviewing(origin, scenario: "dirties_then_fails")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _events} = take_push("result")

      refute result["outcome"] == "converged"
      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) == before
    end

    # Criterion 1 names three endings — converged, failed, and killed partway through with the
    # tree left dirty. The test above drives the first; this drives the third, which is the
    # ticket's own reproduction: a review stopped from outside between breaking the code and
    # restoring it. `terminal(%Result{killed: :operator}, head)` now reports the base for such a
    # state, and its only other test uses the default changeset spec.
    test "a cancelled run hibernates at the head it started from, committing nothing", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim()
      job = reviewing(origin, scenario: "dirties_then_hangs")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      # **Not on a channel event: the scenario emits none, so the first event to arrive is the
      # runner's own, on a timer, and says nothing about what the harness has done.** Cancelling
      # on one left this test passing against the unconditional-commit mutation whenever the
      # timer won, which is a test that cannot be relied on to fail. The marker is written after
      # the two files are dirtied, so waiting for it is the ordering the assertion needs.
      dirtied = Path.join([root, "jobs", job["spec"]["job_id"], "fake-dirtied.txt"])
      wait_until(fn -> File.exists?(dirtied) end, 500)

      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim() ==
               before

      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "ticket_cancelled"})

      {%{"job_id" => ^job_id, "commit" => commit}, _events} = take_push("hibernated")

      # It still says what it spent, and it names the head it started from rather than one of
      # its own — because it made none.
      assert commit == before

      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim() ==
               before
    end

    # Criterion 3 of the refinement: the head a run reports is the one it started from, and a
    # state that never calls the push still has to name it. A parked run is where that head is
    # read — the commands it asked for run at it.
    #
    # The agent commits one of its own, which is what makes this the branch head and not the
    # worktree's: reporting `HEAD` here would name a commit that is on no ref anybody else can
    # fetch, and the commands would be asked to run at it.
    test "a parked run reports the head it started from", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim()

      job =
        origin
        |> reviewing(
          scenario: "invokes",
          env: [{"FAKE_DOC", "report.md"}, {"FAKE_COMMIT", "NOTES.md"}]
        )
        |> put_in(["spec", "may_invoke"], %{"build" => %{"max" => 2}, "test" => %{"max" => 2}})

      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _events} = take_push("result")

      assert result["status"] == "parked"
      assert result["commit"] == before
    end
  end

  # `docs/design/commands.md`: a command is checked out at its commit, runs the script its spec
  # carries, and reports its status and where its log went — and pushes nothing.
  describe "a command" do
    defp command_assignment(origin, script) do
      at =
        origin
        |> then(&git!(nil, ["-C", &1, "rev-parse", "refs/heads/ticket/1"]))
        |> String.trim()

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

    test "runs at its commit and reports its status and log", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"])
      job = command_assignment(origin, "#!/bin/sh\ncat README.md\necho \"args: $*\"\nexit 4\n")
      job_id = job["job_id"]
      log_key = job["store"]["log_key"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

      assert %{"status" => "finished", "outcome" => "converged", "exit_status" => 4} = result
      assert result["log"] == log_key
      assert is_integer(result["duration_ms"])

      path = "/store/" <> log_key
      assert_receive {:uploaded, ^path, ["Bearer log-token"], _query, log}

      # The worker's own lines bracket the script's output: where its tree came from, and what
      # became of its build (`docs/design/commands.md` § Events and the timeline).
      assert log ==
               "forge: started from a fresh clone\n# Game\nargs: --all\n" <>
                 "forge: did not keep this build as the ticket's warm build: " <>
                 "the command keeps nothing\n"

      # A command writes its log, not the branch.
      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) == before
    end

    # The script holds its secret in its environment, and a log that prints it leaves masked: the
    # log is what an agent that invoked the command reads, and what every member can open.
    test "a command's log leaves masked", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        origin
        |> command_assignment("#!/bin/sh\necho \"token: $CARGO_REGISTRY_TOKEN\"\n")
        |> with_secrets(%{"CARGO_REGISTRY_TOKEN" => "cio_printed-by-a-build"})

      push(client, @topic, "assign", job)
      {%{"result" => %{"exit_status" => 0}}, _before} = take_push("result")

      path = "/store/" <> job["store"]["log_key"]
      assert_receive {:uploaded, ^path, _auth, _query, log}
      assert log =~ "token: [secret CARGO_REGISTRY_TOKEN]\n"
      refute log =~ "cio_printed-by-a-build"
    end

    # A packaging command's build, uploaded as a workflow job's groups are: without the upload the
    # result would carry a path on this machine, which the platform drops.
    test "uploads the groups of files its script wrote", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      script =
        "#!/bin/sh\nmkdir -p \"$FORGE_OUT/pkg\"\nprintf built > \"$FORGE_OUT/pkg/app.bin\"\n"

      job = command_assignment(origin, script)
      job = put_in(job, ["spec", "command", "outputs"], ["pkg/*"])
      job = Map.put(job, "outputs", %{"prefix" => "job/j1/out-abc/", "token" => "prefix-token"})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

      assert result["blobs"] == %{"pkg/app.bin" => %{"key" => "job/j1/out-abc/1", "size" => 5}}
      assert_receive {:uploaded, "/store/job/j1/out-abc/1", ["Bearer prefix-token"], _q, "built"}
      refute File.exists?(ForgeWorker.Job.Dir.blobs_dir(Path.join([root, "jobs", job_id])))
    end

    # `docs/design/worker-channel.md` § Reconnection: a run the platform has given up on — no
    # longer this machine's, or its row retired — is stopped and its ending reported to nobody. It
    # used to be reported, and the report landed on the job as it then was: a re-queued job
    # finished as an error, or left hibernated where nothing resumes it.
    test "a run the platform gave up on is stopped and reports nothing", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      for reason <- ["not_ours", "retired"] do
        job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
        job_id = job["job_id"]
        push(client, @topic, "assign", job)

        wait_until(fn ->
          match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
        end)

        push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => reason})

        wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
        refute_push(@topic, "result", _payload, 300)
        assert Link.unacked(client) == []
      end
    end

    # The scheduler prefers the machine a job last ran on, so a job re-queued off this machine can
    # come straight back while its old run is stopping. Dropped as *already running*, the platform
    # held a job marked `running` that nothing ran; it starts once the old run has stopped.
    test "a job assigned again while its given-up run stops is started once it has", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "not_ours"})
      push(client, @topic, "assign", put_in(job, ["spec", "command", "script"], "#!/bin/sh\n"))

      # The second run's answer — it exits 0 — and not the first's, which was cancelled.
      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")
      assert result["exit_status"] == 0
    end

    # A give-up that arrives while the old run is still stopping is the platform giving up the
    # held assignment too; started anyway, it ran on a credential the platform had let go of.
    test "a held assignment goes when the platform gives the job up again", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "not_ours"})
      push(client, @topic, "assign", put_in(job, ["spec", "command", "script"], "#!/bin/sh\n"))
      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "retired"})

      wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
      refute_push(@topic, "result", _payload, 500)
      assert :sys.get_state(client).assigns.deferred == %{}
    end

    # Any cancel ends the platform's interest in the job here: a held assignment goes with a
    # ticket's cancel as surely as with a give-up.
    test "a held assignment goes when the job's ticket is cancelled", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "not_ours"})
      push(client, @topic, "assign", put_in(job, ["spec", "command", "script"], "#!/bin/sh\n"))
      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "ticket_cancelled"})

      wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
      refute_push(@topic, "result", _payload, 500)
    end

    # A held assignment is taken as any assignment is when it starts — the ceiling, the machine's
    # health — not started as it stood when it was held.
    test "a held assignment is checked like any other when it starts", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "not_ours"})
      push(client, @topic, "assign", Map.put(job, "slice", %{"memory_max" => 1}))

      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")
      assert result["outcome"] == "error"
      assert result["reason"] =~ "minimum"
    end

    test "is stopped by a cancel, and says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id})

      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")
      assert %{"outcome" => "cancelled", "exit_status" => nil} = result
    end
  end

  # `docs/design/worker-tier.md` § The command copy: a command whose definition says its exit status
  # keeps its build leaves the ticket's tree on this machine, and the ticket's next command starts
  # from it.
  describe "a command's warm build" do
    @warm_ticket "5f0a6d1e-0000-4000-8000-000000000001"

    defp warm(job, opts \\ []) do
      job
      |> put_in(["spec", "command", "keep_build"], Keyword.get(opts, :keep, [0]))
      |> Map.put("warm", %{
        "ticket" => Keyword.get(opts, :ticket, @warm_ticket),
        "epoch" => Keyword.get(opts, :epoch, 0)
      })
    end

    defp run_command(client, job) do
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      # A command's script is a real process, and the Mix build of `warm_start` runs `mix deps.get`
      # and `mix compile` in it: with no push between its start and its result, a busy machine took
      # more than the 5 s a push is otherwise given.
      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result", 60_000)
      path = "/store/" <> job["store"]["log_key"]
      assert_receive {:uploaded, ^path, _auth, _query, log}
      {result, log}
    end

    # Writes a build into an ignored directory, an untracked file and a change to a tracked one.
    @leaves "#!/bin/sh\necho '_build/' >> .git/info/exclude\nmkdir -p _build\necho built > _build/x\n" <>
              "echo debris > stray.txt\necho edited > README.md\n"

    # Fails unless the tree is the one a warm command is to find.
    @finds "#!/bin/sh\ntest -f _build/x || exit 11\ntest ! -e stray.txt || exit 12\n" <>
             "test \"$(cat README.md)\" = \"# Game\" || exit 13\n"

    defp ready(context) do
      connect_and_assert_join(context.client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
    end

    # `docs/design/worker-tier.md` § Looking into a copy: every step around the script, timed.
    test "reports each step of the run in order, the remainder last, and what did not happen as skipped",
         context do
      %{client: client, origin: origin} = context
      ready(context)

      {first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())

      steps = first["steps"]
      names = Enum.map(steps, & &1["name"])
      assert names == Enum.filter(ForgeCore.CommandSteps.names(), &(&1 in names))
      assert List.last(names) == "other"
      assert ForgeCore.CommandSteps.sanitize(steps) == steps

      by_name = Map.new(steps, &{&1["name"], &1})

      # A clone has no snapshot to take, and a command run without an environment no devshell:
      # neither is a step that took no time.
      assert %{"skipped" => "no_source"} = by_name["snapshot"]
      refute Map.has_key?(by_name["snapshot"], "ms")
      assert %{"skipped" => "no_env"} = by_name["devshell"]

      for name <- ~w(fetch own script ignored hand_back keep upload discard sweep other) do
        assert is_integer(by_name[name]["ms"]), name
      end

      assert is_integer(by_name["other"]["at"])

      second_job = origin |> command_assignment(@finds) |> warm()
      {second, _log} = run_command(client, second_job)

      assert %{"name" => "snapshot", "source" => "copy", "ms" => ms} =
               Enum.find(second["steps"], &(&1["name"] == "snapshot"))

      assert is_integer(ms)
    end

    test "a build that is not kept says so in its steps, and lists nothing", context do
      %{client: client, origin: origin} = context
      ready(context)

      {result, _log} =
        run_command(client, origin |> command_assignment(@leaves) |> warm(keep: [3]))

      by_name = Map.new(result["steps"], &{&1["name"], &1})
      assert %{"skipped" => "status"} = by_name["keep"]
      assert %{"skipped" => "not_kept"} = by_name["ignored"]
      assert %{"kept" => false, "unkept" => "status", "folders" => nil} = result["warm"]
    end

    test "a kept build says how big its ignored folders are, and they add up to its size",
         context do
      %{client: client, origin: origin} = context
      ready(context)

      {result, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())

      assert %{"kept" => true, "size" => size, "folders" => folders} = result["warm"]
      assert [%{"path" => "_build", "bytes" => bytes}] = folders["folders"]
      assert bytes > 0

      assert size ==
               bytes + folders["more"]["bytes"] + folders["loose"]["bytes"] + folders["rest"]

      assert ForgeCore.WarmBuild.folders(folders) == folders
    end

    test "the time of each line of the log is kept beside it, one for each line", context do
      %{client: client, origin: origin} = context
      ready(context)

      job = origin |> command_assignment("#!/bin/sh\necho one\necho two\n") |> warm()

      job =
        put_in(job, ["store"], %{
          "log_key" => "job/#{job["job_id"]}/log-1.txt",
          "log_token" => "log-token",
          "times_key" => "job/#{job["job_id"]}/times-1-x.txt",
          "times_token" => "times-token"
        })

      {result, log} = run_command(client, job)
      path = "/store/" <> job["store"]["times_key"]

      assert_received {:uploaded, ^path, ["Bearer times-token"], _query, times}
      assert result["times"] == job["store"]["times_key"]

      lines = String.split(times, "\n", trim: true)
      assert length(lines) == length(String.split(log, "\n", trim: true))
      assert Enum.all?(lines, &match?({_ms, ""}, Integer.parse(&1)))
      assert lines == Enum.sort_by(lines, &String.to_integer/1)
    end

    test "a secret that spans lines joins them in the log, so its times are not kept", context do
      %{client: client, origin: origin} = context
      ready(context)

      job =
        origin
        |> command_assignment("#!/bin/sh\nprintf 'first\\nsecond\\nafter\\n'\n")
        |> warm()

      job =
        job
        |> put_in(["store", "times_key"], "job/#{job["job_id"]}/times-1-x.txt")
        |> put_in(["store", "times_token"], "times-token")
        |> Map.put("secrets", sealed_secrets(%{"TWO" => "first\nsecond"}, job["job_id"]).sealed)

      {result, log} = run_command(client, job)

      refute log =~ "first\nsecond"
      assert log =~ "[secret TWO]"
      assert result["times"] == nil
      path = "/store/" <> job["store"]["times_key"]
      refute_received {:uploaded, ^path, _auth, _query, _times}
    end

    test "a command's lines go to the platform as they are written, from the first",
         context do
      %{client: client, origin: origin} = context
      ForgeTest.Config.put(:forge_worker, :lines_stream, true)
      ready(context)

      job = origin |> command_assignment("#!/bin/sh\necho one\necho two\n") |> warm()
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, seen} = take_push("result")

      batches = for {"lines", %{"job_id" => ^job_id} = batch} <- seen, do: batch
      assert [%{"from" => 0} | _] = batches

      texts = batches |> Enum.flat_map(& &1["lines"]) |> Enum.map(fn [_ms, text] -> text end)
      assert hd(texts) == "forge: started from a fresh clone"
      assert Enum.slice(texts, 1, 2) == ["one", "two"]
      assert List.last(texts) == "forge: kept this build as the ticket's warm build"
    end

    test "a command that failed before its script says where its time went", context do
      %{client: client, origin: origin} = context
      ready(context)

      job = origin |> command_assignment("#!/bin/sh\n") |> warm()
      job = put_in(job, ["spec", "command", "at"], String.duplicate("0", 40))
      push(client, @topic, "assign", job)

      {%{"steps" => steps}, _before} = take_push("failed")

      names = Enum.map(steps, & &1["name"])
      assert "fetch" in names
      assert List.last(names) == "other"
      assert ForgeCore.CommandSteps.sanitize(steps) == steps
    end

    test "there are no times for a platform that sent no key for them", context do
      %{client: client, origin: origin} = context
      ready(context)

      {result, _log} = run_command(client, origin |> command_assignment("#!/bin/sh\n") |> warm())

      assert result["times"] == nil
    end

    test "the next command finds the build, not the debris, and says where its tree came from",
         context do
      %{client: client, origin: origin, root: root} = context
      ready(context)

      first_job = origin |> command_assignment(@leaves) |> warm()
      {first, first_log} = run_command(client, first_job)

      assert first["exit_status"] == 0
      assert first["warm"]["source"] == "clone"
      assert %{"kept" => true, "unkept" => nil, "size" => size} = first["warm"]
      assert size > 0
      assert String.starts_with?(first_log, "forge: started from a fresh clone\n")
      assert String.ends_with?(first_log, "forge: kept this build as the ticket's warm build\n")

      second_job = origin |> command_assignment(@finds) |> warm()
      {second, second_log} = run_command(client, second_job)

      assert second["exit_status"] == 0, second_log

      assert second["warm"]["source"] == "copy"
      assert second["warm"]["from"] == first_job["job_id"]

      assert String.starts_with?(
               second_log,
               "forge: started from this ticket's warm build, left by job " <> first_job["job_id"]
             )

      # The copy is a command's only: the ticket's own volume is untouched and nothing was pushed.
      refute File.exists?(Path.join([root, "volumes", "ticket", "1"]))
    end

    test "the marker names the last command that kept, and who left what the next one used",
         context do
      %{client: client, origin: origin, root: root} = context
      ready(context)

      job = origin |> command_assignment(@leaves) |> warm()
      {_result, _log} = run_command(client, job)

      marker = Path.join([root, "volumes", "command", @warm_ticket <> ".json"])

      assert %{"job_id" => job_id, "command" => "build", "epoch" => 0, "commit" => commit} =
               marker |> File.read!() |> Jason.decode!()

      assert job_id == job["job_id"]
      assert commit == job["spec"]["command"]["at"]
    end

    test "a command stopped by its timeout keeps nothing, whatever it listed", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)

      job =
        origin
        |> command_assignment("#!/bin/sh\nexec sleep 30\n")
        |> put_in(["spec", "command", "timeout_ms"], 300)
        |> warm(keep: Enum.to_list(0..255))

      {result, log} = run_command(client, job)

      assert %{"kept" => false, "unkept" => "timeout"} = result["warm"]
      assert log =~ "it was stopped by its timeout"
      refute File.exists?(Path.join([root, "volumes", "command", @warm_ticket]))
    end

    test "a command that is cancelled keeps nothing", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)

      job = origin |> command_assignment("#!/bin/sh\nexec sleep 30\n") |> warm(keep: [0, 143])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      push(client, @topic, "cancel", %{"job_id" => job_id})
      {%{"result" => result}, _before} = take_push("result")

      assert %{"kept" => false, "unkept" => "cancelled"} = result["warm"]
      refute File.exists?(Path.join([root, "volumes", "command", @warm_ticket]))
    end

    # The unit's last reading says SIGKILL and an OOM kill, so the 255 is not the script's own answer
    # even though the command lists it: a killed build must never replace the copy.
    test "a command killed at its memory ceiling keeps nothing, though it lists 255", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)

      {:ok, readings} = Agent.start_link(fn -> [nil] end)
      ForgeTest.Config.put(:forge_worker, :slice, ForgeWorker.ScriptedSlice)
      ForgeTest.Config.put(:forge_worker, :scripted_readings, readings)

      ForgeTest.Config.put(:forge_worker, :scripted_ending, %{
        exit: %{code: "killed", status: "KILL", result: "signal"},
        memory: %{peak: 1_073_741_824, oom_kills: 1}
      })

      on_exit(fn ->
        ForgeTest.Config.delete(:forge_worker, :scripted_readings)
        ForgeTest.Config.delete(:forge_worker, :scripted_ending)
      end)

      job =
        origin
        |> command_assignment("#!/bin/sh\nexit 255\n")
        |> warm(keep: [255])
        |> Map.put("slice", %{"memory_max" => 1_073_741_824})

      {result, log} = run_command(client, job)

      assert %{"outcome" => "converged", "exit_status" => 255} = result
      assert %{"kept" => false, "unkept" => "killed"} = result["warm"]
      assert log =~ "it was killed"
      refute File.exists?(Path.join([root, "volumes", "command", @warm_ticket]))
    end

    # Any command of the ticket restarts the copy's two days, kept or not: the platform reads "two
    # days after the last command there" from its own rows and trusts the worker to say the same.
    test "a command that keeps nothing still touches the copy the ticket has", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)
      {_first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())
      copy = Path.join([root, "volumes", "command", @warm_ticket])
      File.touch!(copy, {{2020, 1, 1}, {0, 0, 0}})

      {_result, _log} =
        run_command(client, origin |> command_assignment("#!/bin/sh\nexit 0\n") |> warm(keep: []))

      assert File.stat!(copy, time: :posix).mtime > System.os_time(:second) - 3_600
    end

    test "a conversation's command keeps nothing", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)
      git!(nil, ["-C", origin, "branch", "chat/abc", "refs/heads/ticket/1"])

      job =
        origin
        |> command_assignment("#!/bin/sh\nexit 0\n")
        |> warm()
        |> put_in(["git", "branch"], "chat/abc")

      {result, _log} = run_command(client, job)

      assert %{"kept" => false, "unkept" => "not_a_ticket"} = result["warm"]
      refute File.exists?(Path.join([root, "volumes", "command"]))
    end

    test "a command run by a platform that sends no `warm` keeps nothing, and still runs",
         context do
      %{client: client, origin: origin} = context
      ready(context)

      job =
        origin
        |> command_assignment("#!/bin/sh\nexit 0\n")
        |> put_in(["spec", "command", "keep_build"], [0])

      {result, _log} = run_command(client, job)

      assert %{"exit_status" => 0, "warm" => %{"kept" => false, "unkept" => "not_a_ticket"}} =
               result
    end

    # Failing to keep or use a copy is a warning and a colder next command, never a failed one.
    test "a build the machine cannot keep leaves the copy and the command's result as they were",
         context do
      %{client: client, origin: origin, root: root} = context
      # Before the first run: a copy made by another volume is a plain directory to this one.
      ForgeWorker.Volume.Memory.install()
      ready(context)
      {_first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())
      marker = Path.join([root, "volumes", "command", @warm_ticket <> ".json"])
      before = File.read!(marker)

      ForgeTest.Config.put(:forge_worker, :refuse_snapshot, "/worktrees/")

      on_exit(fn ->
        ForgeTest.Config.delete(:forge_worker, :volume)
        ForgeTest.Config.delete(:forge_worker, :refuse_snapshot)
      end)

      job = origin |> command_assignment("#!/bin/sh\nexit 0\n") |> warm()

      # The line is written before the result is pushed, so the logger had it by then.
      {result, machine_log} =
        ExUnit.CaptureLog.with_log(fn ->
          push(client, @topic, "assign", job)
          {%{"result" => result}, _before} = take_push("result")
          result
        end)

      path = "/store/" <> job["store"]["log_key"]
      assert_receive {:uploaded, ^path, _auth, _query, log}

      # And the machine's own log says so, so an operator can see why the next command is cold.
      assert machine_log =~ "could not keep the build as the ticket's warm build"

      assert %{"outcome" => "converged", "exit_status" => 0} = result
      assert %{"kept" => false, "unkept" => "failed"} = result["warm"]
      assert log =~ "keeping it failed on the machine"
      assert File.read!(marker) == before
    end

    # The criterion the whole ticket is for: a Mix build that one command made is not redone by the
    # next, with no network and no Hex. The dependency is a local git repository.
    test "a real Mix build's dependency is not compiled again", context do
      %{client: client, origin: origin} = context
      ready(context)

      dep = tmp_dir("warm-dep")
      git!(nil, ["init", "--quiet", dep])
      git!(dep, ["config", "user.name", "dep"])
      git!(dep, ["config", "user.email", "dep@forge"])

      File.write!(Path.join(dep, "mix.exs"), """
      defmodule WarmDep.MixProject do
        use Mix.Project
        def project, do: [app: :warm_dep, version: "0.1.0", elixir: "~> 1.14"]
        def application, do: []
      end
      """)

      File.mkdir_p!(Path.join(dep, "lib"))

      File.write!(
        Path.join(dep, "lib/warm_dep.ex"),
        "defmodule WarmDep do\n  def hi, do: :hi\nend\n"
      )

      git!(dep, ["add", "."])
      git!(dep, ["commit", "--quiet", "-m", "dep"])

      project = tmp_dir("warm-project")
      git!(nil, ["clone", "--quiet", "-b", "ticket/1", origin, project])
      git!(project, ["config", "user.name", "p"])
      git!(project, ["config", "user.email", "p@forge"])

      File.write!(Path.join(project, "mix.exs"), """
      defmodule WarmApp.MixProject do
        use Mix.Project
        def project, do: [app: :warm_app, version: "0.1.0", elixir: "~> 1.14", deps: deps()]
        def application, do: []
        defp deps, do: [{:warm_dep, git: "file://#{dep}"}]
      end
      """)

      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "lib/warm_app.ex"), "defmodule WarmApp do\nend\n")
      File.write!(Path.join(project, ".gitignore"), "_build/\ndeps/\n.mix-home/\n.hex-home/\n")

      # A project tracks its mix.lock, which is what keeps `mix deps.get` from fetching the
      # dependency again; an untracked one would be cleaned away with the rest of a command's debris.
      env = [
        {"MIX_HOME", Path.join(project, ".mix-home")},
        {"HEX_HOME", Path.join(project, ".hex-home")}
      ]

      {_out, 0} = System.cmd("mix", ["deps.get"], cd: project, env: env, stderr_to_stdout: true)
      File.rm_rf!(Path.join(project, "deps"))

      git!(project, ["add", "."])
      git!(project, ["commit", "--quiet", "-m", "app"])
      git!(project, ["push", "--quiet", "origin", "ticket/1"])

      script = """
      #!/bin/sh
      export MIX_HOME="$PWD/.mix-home" HEX_HOME="$PWD/.hex-home" MIX_ENV=dev
      mix deps.get || exit 21
      mix compile || exit 22
      """

      {first, first_log} = run_command(client, origin |> command_assignment(script) |> warm())
      assert first["exit_status"] == 0, first_log
      assert first_log =~ "==> warm_dep"
      assert first["warm"]["kept"] == true

      {second, second_log} = run_command(client, origin |> command_assignment(script) |> warm())
      assert second["exit_status"] == 0, second_log
      assert second["warm"]["source"] == "copy"
      refute second_log =~ "==> warm_dep", second_log
      refute second_log =~ ~r/Compiling \d+ files? \(\.ex\)\n.*warm_dep/s
    end

    test "a command sweeps what is stale, as an agent job does", context do
      %{client: client, origin: origin, root: root} = context
      ready(context)
      stale = Path.join([root, "volumes", "command", "5f0a6d1e-0000-4000-8000-0000000000bb"])
      File.mkdir_p!(stale)
      File.write!(stale <> ".json", ~s({"epoch":0}))
      File.touch!(stale, {{2020, 1, 1}, {0, 0, 0}})

      {_result, _log} =
        run_command(client, origin |> command_assignment("#!/bin/sh\nexit 0\n") |> warm())

      refute File.exists?(stale)
      refute File.exists?(stale <> ".json")
    end

    # Each of these must start cold: the copy is there, and something says it is not this
    # command's to use.
    for {name, change} <- [
          {"a copy kept before a clear", {:epoch, 1}},
          {"another ticket with the same branch name",
           {:ticket, "5f0a6d1e-0000-4000-8000-0000000000aa"}},
          {"a command that turns the copy off", :warm_start_off}
        ] do
      test "does not start from the copy for #{name}", context do
        %{client: client, origin: origin} = context
        ready(context)
        {_first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())

        second = origin |> command_assignment(@finds) |> warm()

        second =
          case unquote(Macro.escape(change)) do
            {:epoch, n} -> put_in(second, ["warm", "epoch"], n)
            {:ticket, id} -> put_in(second, ["warm", "ticket"], id)
            :warm_start_off -> put_in(second, ["spec", "command", "warm_start"], false)
          end

        {result, log} = run_command(client, second)

        assert result["exit_status"] == 11, log
        assert result["warm"]["source"] == "clone"
        assert String.starts_with?(log, "forge: started from a fresh clone\n")
      end
    end

    # The copy the ticket has stays, whatever happens to the command that would have replaced it.
    for {name, script, keep, reason} <- [
          {"an exit status it does not list", "#!/bin/sh\nexit 3\n", [0], "status"},
          {"a command that keeps nothing", "#!/bin/sh\nexit 0\n", [], "keeps_nothing"}
        ] do
      test "does not replace the copy for #{name}", context do
        %{client: client, origin: origin, root: root} = context
        ready(context)
        {_first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())
        marker = Path.join([root, "volumes", "command", @warm_ticket <> ".json"])
        before = File.read!(marker)

        job = origin |> command_assignment(unquote(script)) |> warm(keep: unquote(keep))
        {result, log} = run_command(client, job)

        assert %{"kept" => false, "unkept" => unquote(reason)} = result["warm"]
        assert log =~ "forge: did not keep this build as the ticket's warm build: "
        assert File.read!(marker) == before
      end
    end
  end

  # `docs/design/commands.md` § How an agent invokes: the run parks, and what it asked for runs at
  # the commit it pushed.
  test "an agent that invokes pushes its work and parks with what it asked for", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job =
      origin
      |> assignment(scenario: "invokes")
      |> put_in(["spec", "may_invoke"], %{"build" => %{"max" => 2}, "test" => %{"max" => 2}})

    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")

    assert result["status"] == "parked"
    assert [%{"command" => "build"}, %{"command" => "test"}] = result["invocations"]

    assert result["commit"] ==
             String.trim(git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]))
  end

  # Ticket 88: the agent pushed its own commit with the job's token before it parked. That is the
  # run's own push and not somebody else's: the squash sits on it, the park is a park, and the
  # commands run at the head the worker pushed. It used to be taken for a moved branch, reported
  # `finished` with no outcome (which the platform refused), and the work went to a kept ref.
  test "a parked run whose agent pushed itself parks at the head the worker pushed", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim()

    job =
      origin
      |> assignment(scenario: "pushes_then_invokes", env: [{"FAKE_COMMIT", "OWN.md"}])
      |> put_in(["spec", "may_invoke"], %{"build" => %{"max" => 2}})

    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "result" => result}, _events} = take_push("result")

    branch = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim()
    refute branch == before

    assert result["status"] == "parked"
    assert result["branch_moved"] == nil
    assert result["commit"] == branch
    assert git!(nil, ["-C", origin, "show", "#{branch}:OWN.md"]) == "OWN.md\n"

    # The agent's own commit is in the pushed history, and nothing was kept aside.
    git!(nil, ["-C", origin, "merge-base", "--is-ancestor", before, branch])
    assert git!(nil, ["-C", origin, "for-each-ref", "refs/forge/kept"]) == ""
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

    test "gives a command up unreported, and does not name it among what resumes", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      wait_until(fn -> :sys.get_state(client).assigns.jobs[job_id][:runner] end)

      send(client, {:update_pause, nil})

      assert_push(@topic, "update", %{"step" => "pausing", "jobs" => [], "chats" => []})
      refute_push(@topic, _anything, %{"job_id" => ^job_id}, 500)
      wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
    end

    test "takes no assignment while it pauses", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      send(client, {:update_pause, nil})
      assert_push(@topic, "update", %{"step" => "pausing"})

      push(client, @topic, "assign", assignment(origin))
      refute_push(@topic, _anything, %{}, 300)
      assert :sys.get_state(client).assigns.jobs == %{}

      # And does again once the update has failed and says so.
      send(client, :update_resume)
      job = assignment(origin)
      push(client, @topic, "assign", job)
      assert {_payload, _seen} = take_push("result")
    end

    test "says it is drained once nothing runs and the platform has acked what it reported",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = assignment(origin, scenario: "hang")
      push(client, @topic, "assign", job)
      {_payload, _seen} = take_push("event")

      send(client, {:update_pause, nil})
      take_push("update")
      refute_received {:"$gen_cast", :drained}

      # Hibernated, and not acked: the platform may not have recorded it, and a reboot now would
      # lose it.
      {_hibernated, _events} = take_push("hibernated")
      ref = last_push_ref()
      refute_receive {:"$gen_cast", :drained}, 300

      reply(client, ref, {:ok, %{}})
      assert_receive {:"$gen_cast", :drained}, 2_000
    end

    test "says nothing to a platform that gave no word, and is told even when refused", context do
      %{client: client} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      refute_receive {:"$gen_cast", {:told, _target, _opts}}, 200
      assert_receive {:"$gen_cast", :accepted}, 2_000
      disconnect(client, :closed)
      assert_receive {:"$gen_cast", :link_down}, 2_000

      ForgeTest.Config.put(:forge_worker, :refused_retry_ms, 60_000)

      ExUnit.CaptureLog.capture_log(fn ->
        connect_and_assert_join(
          client,
          @topic,
          %{},
          {:error,
           %{"reason" => "protocol", "minimum" => 12, "current" => 13, "update" => @target}}
        )
      end)

      assert_receive {:"$gen_cast", {:told, @target, []}}, 2_000
      refute_receive {:"$gen_cast", :accepted}, 200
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

    test "says so, stops its jobs and reports none of them", context do
      %{client: client, origin: origin} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # A command, because it says nothing while it runs: an agent's events are pushes the test
      # would have to answer, and the stopping is the same either way.
      job = command_assignment(origin, "#!/bin/sh\nexec sleep 30\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      wait_until(fn ->
        match?(%{runner: pid} when is_pid(pid), :sys.get_state(client).assigns.jobs[job_id])
      end)

      ForgeWorker.Health.unreachable(@why, health)
      {%{"reason" => @why}, _before} = take_push("unhealthy")

      # Stopped, and its ending reported to nobody: the platform has put it back in the queue,
      # and a result from here would be recorded as the job's own.
      wait_until(fn -> :sys.get_state(client).assigns.jobs == %{} end)
      refute_push(@topic, "result", _payload, 200)
      assert Link.unacked(client) == [{:machine, "unhealthy"}]
    end

    test "starts nothing it is given afterwards, and reports nothing of it", context do
      %{client: client, origin: origin} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")

      push(client, @topic, "assign", assignment(origin))
      refute_push(@topic, "result", _payload, 500)
      assert Link.running(client) == []
    end

    test "reboots on the platform's yes when a driver made it", context do
      %{client: client} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      reply(client, last_push_ref(), {:ok, %{"reboot" => true, "why" => "told to reboot"}})

      assert_receive :rebooted, 10_000
      wait_until(fn -> Link.unacked(client) == [] end)
    end

    # **An unmanaged machine never reboots itself**, whatever the platform says.
    test "does not reboot on the platform's yes when no driver made it", context do
      %{client: client} = context
      health = health(context, false)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      reply(client, last_push_ref(), {:ok, %{"reboot" => true}})

      refute_receive :rebooted, 500
    end

    test "does not reboot on the platform's no", context do
      %{client: client} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      reply(client, last_push_ref(), {:ok, %{"reboot" => false, "why" => "within the hour"}})

      refute_receive :rebooted, 500
    end

    # Re-sent after a reconnect because it was not acked — and once: the join asks too, and a
    # report still waiting is not made again.
    test "an unacked report goes again after a reconnect, once", context do
      %{client: client} = context
      health = health(context, true)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      disconnect(client, :closed)

      accept_connect(client)
      assert_join(@topic, %{"unhealthy" => @why}, :ok)
      {%{"reason" => @why}, _before} = take_push("unhealthy")
      refute_push(@topic, "unhealthy", _again, 200)
    end

    # Answered is answered: a rejoin keeps the platform's mark by its join alone, and asking again
    # would move the time it said to reboot, and with it the hour and the grace.
    test "an answered report is not made again after a reconnect", context do
      %{client: client} = context
      health = health(context, false)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      reply(client, last_push_ref(), {:ok, %{"reboot" => false, "why" => "not ours"}})
      wait_until(fn -> Link.unacked(client) == [] end)

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{"unhealthy" => @why}, :ok)
      assert_push(@topic, "ready", %{})
      refute_push(@topic, "unhealthy", _again, 300)
    end

    # A health process that restarted has forgotten, and a mark it makes again is a new episode —
    # said again, or a platform whose mark a healthy-looking join cleared would never hear of it.
    test "a new mark after an answered one is reported again", context do
      %{client: client} = context
      health = health(context, false)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      ForgeWorker.Health.unreachable(@why, health)
      take_push("unhealthy")
      reply(client, last_push_ref(), {:ok, %{"reboot" => false, "why" => "not ours"}})
      wait_until(fn -> Link.unacked(client) == [] end)

      stop_supervised!(ForgeWorker.Health)
      health = health(context, false)
      ForgeWorker.Health.unreachable(@why, health)
      {%{"reason" => @why}, _before} = take_push("unhealthy")
    end
  end

  # `docs/design/worker-tier.md` § The job slice: the worker refuses a ceiling too small to run in,
  # whatever the platform sent — the last place one can be kept from systemd, where two bytes made
  # a machine's PID 1 stop answering. Ended at once, as an error naming both figures.
  describe "a ceiling below the minimum" do
    defp with_ceiling(job, bytes),
      do: Map.put(job, "slice", %{"memory_max" => bytes, "cpu_weight" => 100})

    test "a workflow job is not started, and ends as an error naming the ceiling and the minimum",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      before = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"])
      job = origin |> assignment() |> with_ceiling(2)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id, "result" => result}, pushed} = take_push("result")

      assert %{"status" => "finished", "outcome" => "error"} = result
      assert result["reason"] =~ "memory ceiling of 2 B is below the 512 MiB minimum"
      # Nothing ran: no harness said a word, and nothing reached the branch.
      refute Enum.any?(pushed, &match?({"event", _}, &1))
      assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) == before
      assert Link.running(client) == []
    end
  end

  test "a result is held until the platform acks it on the channel", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)
    {%{"job_id" => ^job_id}, _events} = take_push("result")

    # The reply the transport made above is not the platform's: nothing came back on the
    # channel, so the client is still holding the message for the next join to re-send.
    assert Link.unacked(client) == [{job_id, "result"}]

    reply(client, last_push_ref(), {:ok, %{}})
    wait_until(fn -> Link.unacked(client) == [] end)
  end

  # The other half of § Delivery, and the one that is easy to lose: a terminal message the
  # socket would not take is *kept*, not dropped. A worker outlives its connection by design —
  # the platform is redeployed, the machine's network blips — and the result is the whole
  # record of what a billed run produced. Dropping it here loses the job's outcome silently;
  # what the platform then sees is a job that runs for ever until the rejoin reconciliation
  # re-queues it and pays for it twice.
  test "a result produced while the platform is away is delivered on the next join", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)
    disconnect(client, :closed)

    # The job runs to its end against a socket that is not there: its events go nowhere and
    # the result has nowhere to go but the unacked map.
    wait_until(fn -> Link.unacked(client) == [{job_id, "result"}] end, 300)

    accept_connect(client)
    assert_join(@topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    {%{"job_id" => ^job_id, "result" => result}, _events} = take_push("result")
    assert result["status"] == "finished"
  end

  # `docs/design/worker-log.md`: the lines this machine sends about itself. The stream is off in
  # the test config, since a push nobody asked for stalls this link, and on for these.
  describe "the machine's log" do
    setup do
      stream = ForgeTest.Config.get_env(:forge_worker, :log_stream)
      ForgeTest.Config.put(:forge_worker, :log_stream, true)
      on_exit(fn -> ForgeTest.Config.put(:forge_worker, :log_stream, stream) end)
    end

    # `job.abandoned`, once per run whichever give-up comes first: a second word about a run
    # already given up neither says it again nor cancels it again.
    test "a run given up on is a line once, and cancelled once", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      test = self()

      :sys.replace_state(client, fn socket ->
        put_in(socket.assigns.jobs["j-1"], %{
          runner: test,
          kind: :command,
          attempt: 1,
          started: 0
        })
      end)

      push(client, @topic, "cancel", %{"job_id" => "j-1", "reason" => "not_ours"})

      assert_push(@topic, "log", %{"type" => "job.abandoned", "job_id" => "j-1", "message" => why})

      assert why =~ "no longer has it running here"
      assert_receive {:"$gen_cast", :cancel}, 10_000

      push(client, @topic, "cancel", %{"job_id" => "j-1", "reason" => "retired"})
      refute_push(@topic, "log", %{"type" => "job.abandoned"}, 300)
      refute_receive {:"$gen_cast", :cancel}, 300
    end

    # **Held while the platform is away, and sent after `ready` at the next join**, so a job that
    # finished meanwhile is in the log at the time the machine says it finished. A hundred at
    # most, and a line saying how many more there were.
    test "lines written while not joined are held, and sent at the next join", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      disconnect(client, :closed)

      for n <- 1..102, do: send(client, {:log, %{"type" => "line", "message" => "#{n}"}})

      accept_connect(client)
      assert_join(@topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      assert_push(@topic, "log", %{"type" => "log.dropped", "message" => dropped})
      assert dropped =~ "2 line(s)"

      for n <- 3..102 do
        message = to_string(n)
        assert_push(@topic, "log", %{"type" => "line", "message" => ^message})
      end

      refute_push(@topic, "log", _anything)

      # Sent once: the next join has nothing held.
      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      refute_push(@topic, "log", _anything)
    end

    test "with the stream off, nothing is sent and nothing is held", %{client: client} do
      ForgeTest.Config.put(:forge_worker, :log_stream, false)
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      send(client, {:log, %{"type" => "line", "message" => "joined"}})
      refute_push(@topic, "log", _anything)

      disconnect(client, :closed)
      send(client, {:log, %{"type" => "line", "message" => "away"}})
      accept_connect(client)
      assert_join(@topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      refute_push(@topic, "log", _anything)
    end

    # What the worker could not do for a job, tied to the job (`docs/design/worker-log.md` § What
    # goes in, and what does not). What a process reaches without a link is in
    # `ForgeWorker.JobLinesTest`; these need the job run the way the link runs it.
    test "a turn it could not push is an error line, and the turn carries no commit", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      # The repository refuses every push. A worker whose git will not run in the worktree at
      # all ends in the same place: the turn's work never leaves the machine.
      hook = Path.join([origin, "hooks", "pre-receive"])
      File.write!(hook, "#!/bin/sh\necho 'refused by the test' >&2\nexit 1\n")
      File.chmod!(hook, 0o755)

      job = chat(origin, env: [{"FAKE_COMMIT", "1"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1, "commit" => nil} = turn, before} = take_push("turn")

      # The turn says it did not reach the branch, and says nothing about a conflict: this is the
      # common failure — a refused push — and the conflicted one is the only one with paths to
      # name (`docs/design/conversations.md` § Commits).
      assert turn["uncommitted"] == %{"reason" => "not_committed"}

      assert [line] = for({"log", %{"type" => "turn.uncommitted"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["level"] == "error"
      assert line["message"] =~ "could not commit turn 1"
      assert line["message"] =~ "refused by the test"
    end

    # The same line, when what the push was refused with names one of the chat's secrets: the
    # machine's log is read off the machine, by its owner, who need not be in the project.
    test "a turn refused on output naming its secret logs it masked", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      hook = Path.join([origin, "hooks", "pre-receive"])
      File.write!(hook, "#!/bin/sh\necho 'refused: found sk_test_in-a-turn' >&2\nexit 1\n")
      File.chmod!(hook, 0o755)

      job =
        origin
        |> chat(env: [{"FAKE_COMMIT", "1"}])
        |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_in-a-turn"})

      push(client, @topic, "assign", job)
      {%{"turn" => 1, "commit" => nil}, before} = take_push("turn")

      assert [line] = for({"log", %{"type" => "turn.uncommitted"} = l} <- before, do: l)
      assert line["message"] =~ "refused: found [secret STRIPE_TEST_KEY]"
      refute line["message"] =~ "in-a-turn"
    end

    test "a command's log that will not upload says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      store_answers(507, "the store is full")

      job = command_assignment(origin, "#!/bin/sh\necho built\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [line] = for({"log", %{"type" => "upload.failed"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "could not upload the command's log"
      assert line["message"] =~ "the store is full"
    end

    test "a command's log with nowhere to go says so", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = origin |> command_assignment("#!/bin/sh\necho built\n") |> Map.put("store", %{})
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"job_id" => ^job_id}, before} = take_push("result")

      assert [line] = for({"log", %{"type" => "upload.failed"} = l} <- before, do: l)
      assert line["job_id"] == job_id
      assert line["message"] =~ "nowhere to put the command's log"
    end
  end

  test "a job already running is not started twice", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    push(client, @topic, "assign", job)
    push(client, @topic, "assign", job)

    job_id = job["job_id"]
    {%{"job_id" => ^job_id}, before} = take_push("result")

    # Nothing but the run's own events before its result, and nothing about the job after it. A
    # second run started over the first fails on the worktree they share, and its `failed` lands
    # among the pushes `take_push/1` walks past on the way to the result — so refuting a second
    # result alone passed with the guard removed.
    assert Enum.all?(before, fn {name, _payload} -> name == "event" end)
    refute_push(@topic, _anything, %{"job_id" => ^job_id}, 500)

    # Nor held for later: only a job whose run was given up has its next assignment held.
    assert :sys.get_state(client).assigns.deferred == %{}
  end

  test "a cancelled job commits what it has and hibernates", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin, scenario: "hang")
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    # Wait until the harness is really running before asking for it to stop. A ticket cancelled
    # is the reason that is still reported: it is how the platform settles what the run spent.
    {_payload, _seen} = take_push("event")
    push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "ticket_cancelled"})

    {%{"job_id" => ^job_id, "commit" => commit}, _events} = take_push("hibernated")
    assert String.length(commit) == 40

    assert git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim() ==
             commit
  end

  # Cancelling a ticket revokes its jobs' credentials as it sends the `cancel`, so a run with work
  # to push is refused when it gets there. It still says what it spent — the platform settles a
  # cancelled run's cost from its `hibernated` — where it used to crash into a `failed` that
  # carried nothing.
  test "a cancelled run whose push is refused hibernates with its result", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})
    refuse_pushes(origin)

    # A run with work to push: it commits, then hangs until the cancel.
    job = assignment(origin, scenario: "hang")

    ForgeTest.Config.put(:forge_worker, :extra_env, [
      {"FAKE_SCENARIO", "hang"},
      {"FAKE_COMMIT", "work.txt"}
    ])

    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {_payload, _seen} = take_push("event")
    push(client, @topic, "cancel", %{"job_id" => job_id, "reason" => "ticket_cancelled"})

    {%{"job_id" => ^job_id, "commit" => nil, "result" => result}, _events} =
      take_push("hibernated")

    assert result["killed"] == "operator"
  end

  # Any other run whose push is refused has lost its work, and says so as what it is.
  test "a run whose push is refused fails, naming the push", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})
    refuse_pushes(origin)

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "reason" => reason}, _events} = take_push("failed")
    assert reason =~ ":push"
    assert reason =~ "pre-receive hook declined"
  end

  # A failure's reason can quote what the run wrote — here a remote's secret scanner naming what
  # it found in the push — and it leaves masked like a result (`ForgeWorker.Link`'s `report/4`).
  test "a run that fails on output naming its secret reports it masked", context do
    %{client: client, origin: origin} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    hook = Path.join([origin, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\necho 'refused: found sk_test_in-a-hook' >&2\nexit 1\n")
    File.chmod!(hook, 0o755)

    job = origin |> assignment() |> with_secrets(%{"STRIPE_TEST_KEY" => "sk_test_in-a-hook"})
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id, "reason" => reason}, _events} = take_push("failed")
    assert reason =~ "refused: found [secret STRIPE_TEST_KEY]"
    refute reason =~ "in-a-hook"
  end

  defp refuse_pushes(origin) do
    hook = Path.join([origin, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)
  end

  # The job's project secrets, sealed for this machine, this job and the purpose `:secrets`, the
  # way the platform seals them (`Forge.Secrets.for_wire/3`).
  defp with_secrets(job, secrets),
    do: Map.put(job, "secrets", sealed_secrets(secrets, job["job_id"]).sealed)

  # The continuation names the commit the agent will find, and the only place that knows it is
  # the tree this machine just made: the platform's idea of the branch is not what the harness
  # runs in. See docs/design/job-prompt.md § The continuation prompt.
  test "a resumed job is told the commit its worktree is at", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    tip = git!(nil, ["-C", origin, "rev-parse", "refs/heads/ticket/1"]) |> String.trim()
    job = assignment(origin, resume_session: "sess-42")
    push(client, @topic, "assign", job)

    {%{"result" => _result}, _events} = take_push("result")

    prompt = File.read!(Path.join([root, "jobs", job["spec"]["job_id"], "prompt.md"]))
    assert String.starts_with?(prompt, "# Continue this job")
    assert prompt =~ ", at `#{tip}`, checked out in the worktree"
  end

  # The job's own token is its credential for forge's MCP server, so it has to reach the driver by
  # the route the job really takes (`docs/design/tokens.md`): a missing `Mcp.put/2` in
  # `Link.start_runner/6` leaves a job with no server and nothing else failing. The file is the
  # job user's alone, the command line names only its path, and a job with no token has neither.
  test "a workflow job is given its MCP config, and one with no token is not", context do
    %{client: client, origin: origin} = context

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = put_in(assignment(origin), ["git", "token"], "job-token")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    job_dir = Path.join([context.root, "jobs", job["spec"]["job_id"]])
    config = Path.join([job_dir, "home", ".forge-mcp.json"])
    assert File.stat!(config).mode |> Bitwise.band(0o777) == 0o600

    assert %{"mcpServers" => %{"forge" => server}} = config |> File.read!() |> Jason.decode!()

    assert server == %{
             "type" => "http",
             "url" => "http://platform.test/mcp",
             "headers" => %{"Authorization" => "Bearer job-token"}
           }

    args = File.read!(Path.join(job_dir, "fake-args.txt"))
    assert args =~ "--mcp-config #{config} --strict-mcp-config"
    refute args =~ "job-token"

    without = assignment(origin)
    push(client, @topic, "assign", without)
    {%{"result" => _result}, _events} = take_push("result")

    job_dir = Path.join([context.root, "jobs", without["spec"]["job_id"]])
    refute File.exists?(Path.join([job_dir, "home", ".forge-mcp.json"]))
    refute File.read!(Path.join(job_dir, "fake-args.txt")) =~ "mcp"
  end

  # The promotion is wired after the push and before the worktree goes, and the order is the
  # whole of what makes it safe: promote before `commit_and_push` and the template holds the
  # agent's own commits and its untracked files, which the next job would inherit into a tree
  # that is deliberately not cleaned. See docs/design/worker-tier.md § The ticket volume.
  test "a finished run leaves the ticket a clean template for its next job", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = assignment(origin)
    job_id = job["job_id"]
    push(client, @topic, "assign", job)

    {%{"job_id" => ^job_id}, _events} = take_push("result")

    template = Path.join([root, "volumes", "ticket", "1"])
    assert File.dir?(template)
    assert git!(template, ["status", "--porcelain"]) == ""
    assert git!(template, ["show", "HEAD:CHANGED.md"]) =~ "by the agent"

    # And the worktree it came from is still thrown away: the template is a copy, not a reprieve.
    refute File.exists?(ForgeWorker.Job.Workspace.dir(job, root))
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

    test "a job's git is its user's, and the user goes before the tree is kept", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      %{root: root} = context
      job = assignment(origin)
      ForgeTest.Config.put(:forge_worker, :extra_env, [{"FAKE_COMMIT", "NOTES.md"}])
      template = ForgeWorker.Job.Workspace.template(job, root)
      ForgeTest.Config.put(:forge_worker, :template_probe, template)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _events} = take_push("result")

      events = user_story()
      in_order!(events)
      assert {:enter, job_id} == hd(events)
      assert "commit" in as_user(events)
      assert "push" in as_user(events)

      # The clone is the worker's, so the first git as the user is the head the harness is told.
      assert hd(as_user(events)) == "rev-parse"

      # Handed back before the tree became the ticket's template, not after — and it did become
      # it, or the first half says nothing.
      assert {:leave, _paths, false} = Enum.find(events, &match?({:leave, _, _}, &1))
      assert File.dir?(template)
    end

    test "every turn is committed as the conversation's user, and it goes at the end", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_COMMIT", "1"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1, "commit" => commit}, _before} = take_push("turn")
      assert is_binary(commit)
      turn = user_story()
      assert "commit" in as_user(turn)
      assert "push" in as_user(turn)
      refute Enum.any?(turn, &match?({:leave, _, _}, &1))

      push(client, @topic, "close", %{"job_id" => job_id, "reason" => "done talking"})
      {%{"job_id" => ^job_id}, _before} = take_push("hibernated")

      ending = user_story()
      in_order!(turn ++ ending)

      # The head the ending reports is read as the user too, and before it goes.
      assert [{:as, "rev-parse"}, {:leave, _paths, _kept} | _rest] = ending

      # At the ending, with the tree still there to give back: before the discard, not after it.
      {:leave, paths, _kept} = Enum.find(ending, &match?({:leave, _, _}, &1))
      assert Enum.any?(paths, &String.ends_with?(&1, "/worktrees/" <> job_id))
    end

    test "a conversation that could not start still removes its user", %{client: client} do
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job_id = uuid()

      job = %{
        "job_id" => job_id,
        "kind" => "chat",
        "spec" =>
          spec() |> Map.put(:job_id, job_id) |> ForgeCore.Job.Spec.to_json() |> Jason.decode!(),
        "git" => %{"url" => "/nowhere/there-is-no-repository.git", "branch" => "chat/" <> job_id}
      }

      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _before} = take_push("failed")

      wait_until(fn -> ForgeWorker.Job.Conversation.whereis(job_id) == nil end)
      events = user_story()
      assert {:enter, job_id} == hd(events)
      assert Enum.any?(events, &match?({:leave, _, _}, &1))
    end

    test "a command's checkout is its user's", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = command_assignment(origin, "#!/bin/sh\necho built\n")
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"job_id" => ^job_id}, _before} = take_push("result")

      events = user_story()
      in_order!(events)
      assert "checkout" in as_user(events)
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
        [{"FAKE_SCENARIO", "chat"} | Keyword.get(opts, :env, [])]
      )

      # The branch exists before the conversation is assigned, the way a ticket's does: the
      # platform creates `chat/<id>` when it creates the conversation. A worker asked for a
      # branch that is not there reports it rather than inventing one.
      git!(nil, ["-C", origin, "branch", "chat/" <> job_id, "main"])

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

    # Everything said had been answered, so the process waits for the person — and what it sends
    # with their message is still a resume's opening, not the cold one with the replay.
    test "a reopen with nothing waiting resumes with the person's next message", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      session =
        ~s({"type":"user","sessionId":"sess-42","parentUuid":null,"uuid":"u1","message":{"content":"remember PELICAN"}}\n)

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn ->
          if conn.method == "GET",
            do: Plug.Conn.send_resp(conn, 200, session),
            else: Req.Test.json(conn, %{"key" => conn.request_path, "size" => 0})
        end
      )

      job =
        origin
        |> chat()
        |> put_in(["spec", "kind"], "chat")
        |> put_in(["spec", "prompt"], nil)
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
      dir = Path.join([root, "jobs", job_id])
      wait_until(fn -> File.exists?(Path.join(dir, "fake-args.txt")) end)
      refute File.exists?(Path.join(dir, "prompt.md"))

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-1",
        "text" => "What now?"
      })

      {%{"turn" => 1}, _} = take_push("turn")

      opening = File.read!(Path.join(dir, "prompt.md"))
      assert opening =~ "# This conversation was reopened"
      assert String.ends_with?(opening, "What now?\n")
      refute opening =~ "conversation.md"
    end

    # Each branch gains a commit on the same file, as a chat and the trunk that moved under it
    # do: a merge of the two conflicts.
    defp diverge(origin, branch, content) do
      work = tmp_dir("diverge-" <> String.replace(branch, "/", "-"))
      git!(nil, ["clone", "--quiet", "--branch", branch, origin, work])
      git!(work, ["config", "user.name", "elsewhere"])
      git!(work, ["config", "user.email", "elsewhere@forge"])
      git!(work, ["config", "commit.gpgsign", "false"])
      File.write!(Path.join(work, "README.md"), content)
      git!(work, ["commit", "--quiet", "-am", "the other side"])
      git!(work, ["push", "--quiet", "origin", branch])
      rev(origin, "refs/heads/" <> branch)
    end

    defp rev(dir, ref), do: git!(nil, ["-C", dir, "rev-parse", ref]) |> String.trim()

    defp diverged(origin, job_id) do
      chat = diverge(origin, "chat/" <> job_id, "# Game, the chat's\n")
      %{chat: chat, main: diverge(origin, "main", "# Game, another ticket's\n")}
    end

    # A conversation is the one job kind whose agent fetches and merges the default branch on its
    # own initiative, and until ticket 11 nothing told it to fetch one or kept the merge: every
    # turn's squash flattened the agent's merge into one parent, and the next merge found the same
    # conflict again (`docs/design/conversations.md` § Commits).
    test "a turn that merged keeps both parents, and the conflict stays resolved", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, default_branch: "main")
      job_id = job["job_id"]
      %{chat: before, main: main} = diverged(origin, job_id)

      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      # The merge is resolved and staged and the turn ends there, which is where an agent that
      # ran out of turn leaves it. The squash finishes it rather than dying on the reset.
      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "MERGE and RESOLVE it"
      })

      {%{"turn" => 2, "commit" => head, "uncommitted" => nil}, _} = take_push("turn")

      assert rev(origin, "refs/heads/chat/" <> job_id) == head

      # What keeping the merge is for, asserted before its shape is: git's own merge logic finds
      # nothing left to resolve. Status 1 is a conflict, which is what a flattened merge leaves.
      assert {_tree, 0} =
               System.cmd(
                 "git",
                 ["-C", origin, "merge-tree", "--write-tree", head, "refs/heads/main"],
                 stderr_to_stdout: true
               )

      assert rev(origin, head <> "^1") == before
      assert rev(origin, head <> "^2") == main
      assert git!(nil, ["-C", origin, "show", head <> ":README.md"]) == "# Game, both\n"
    end

    # The turn whose work was lost on production: the merge is still conflicted when the turn
    # ends, nothing can be committed, and the only record was a line in the machine's log that
    # nobody in the conversation reads. The turn now carries why, and the paths.
    test "a conflict it left open is reported with the turn, not only logged", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, default_branch: "main")
      job_id = job["job_id"]
      %{chat: before} = diverged(origin, job_id)

      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "MERGE it"
      })

      {%{"turn" => 2} = turn, _seen} = take_push("turn")

      assert turn["commit"] == nil
      assert turn["uncommitted"] == %{"reason" => "merge_unresolved", "paths" => ["README.md"]}

      # And nothing was pushed: the work is on the machine, and the next turn can finish the
      # merge. The same failure as a line in the machine's log is the describe above's, where
      # the log stream is on ("a turn it could not push is an error line").
      assert rev(origin, "refs/heads/chat/" <> job_id) == before
    end

    # A reopened conversation whose last word was the agent's has nothing to answer, and the
    # platform says so with a spec that has no prompt. Started the way a first start is, it would
    # answer its opening message again as though it were new, and bill a turn for it.
    test "reopened with nothing waiting, it answers nothing until the person speaks", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]

      spec =
        Map.merge(job["spec"], %{
          "kind" => "chat",
          "prompt" => nil,
          "replay" => "# The conversation so far\n\nhello\n"
        })

      push(client, @topic, "assign", Map.put(job, "spec", spec))

      # The replay is on the machine once the job has begun, which a busy machine took longer
      # over than the half second below: the file is waited for, and the half second is then
      # spent after the start rather than before it.
      conversation = Path.join([root, "jobs", job_id, "conversation.md"])
      wait_until(fn -> match?({:ok, text} when text != "", File.read(conversation)) end)

      # Not a turn and not an event: the harness has been given nothing to answer.
      refute_push(@topic, _event, _payload, 500)
      assert File.read!(conversation) =~ "hello"

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-7",
        "text" => "and now?"
      })

      {%{"turn" => 1}, seen} = take_push("turn")

      # The first echo is the person's message with the prompt riding in it, so it is that
      # message's delivery. Taken for the prompt's own echo it would be dropped, and the page
      # would say "queued" beside a message that had been answered.
      assert Enum.any?(seen, fn
               {"delivered", %{"message_id" => id}} -> id == "m-7"
               _other -> false
             end)
    end

    # Nothing to answer is also a prompt of nothing but whitespace — the messages after the last
    # reply, joined, with nothing in them. Started with it, the harness would take a blank line as
    # the person's words and bill a turn answering it.
    test "a prompt of nothing but whitespace is held like no prompt", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)

      spec =
        Map.merge(job["spec"], %{
          "kind" => "chat",
          "prompt" => " \n\n ",
          "replay" => "# The conversation so far\n\nhello\n"
        })

      push(client, @topic, "assign", Map.put(job, "spec", spec))

      refute_push(@topic, _event, _payload, 500)
    end

    # `Link.send_terminal/4` keyed unacked messages `{job_id, message}`, which is sound when a
    # job sends exactly one. A conversation sends a `turn` per turn, so two unacked turns would
    # collide and one would be lost for ever — with the cost the daily cap is computed from.
    test "two unacked turns both survive a rejoin", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)

      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => "m-2",
        "text" => "again"
      })

      {%{"turn" => 2}, _} = take_push("turn")

      # Neither was acked: `assert_push` reads them off the socket without replying.
      # (The second message's delivery is unacked too, under its own key.)
      wait_until(fn -> {job_id, "turn", 2} in Link.unacked(client) end)
      unacked = Link.unacked(client)
      assert {job_id, "turn", 1} in unacked
      assert {job_id, "turn", 2} in unacked
    end

    # Sent again in the order first sent. A map yields `{job, "delivered", id}` before
    # `{job, "turn", n}`, so a resend in key order would have the platform record a message's delivery
    # before the turn it followed, and read the chat as idle while the agent answers it.
    test "what is unacked goes again in the order it was sent", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin)
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")
      say(context, job_id, "m-2", "hello")
      {%{"turn" => 2}, _} = take_push("turn")
      wait_until(fn -> length(Link.unacked(client)) == 3 end)

      disconnect(client, :closed)
      accept_connect(client)
      assert_join(@topic, %{}, :ok)

      {%{"turn" => 1}, first} = take_push("turn")
      refute Enum.any?(first, &match?({"delivered", _payload}, &1))
      {%{"turn" => 2}, between} = take_push("turn")
      delivered = Enum.filter(between, &match?({"delivered", _payload}, &1))
      assert [{"delivered", %{"message_id" => "m-2"}}] = delivered
    end

    defp say(context, job_id, id, text) do
      push(context.client, @topic, "message", %{
        "job_id" => job_id,
        "message_id" => id,
        "text" => text
      })
    end

    test "a Codex chat is not given the machine's Claude model or effort either", context do
      %{client: client, origin: origin, root: root} = context
      previous = ForgeTest.Config.get_env(:forge_worker, :harness_opts)

      on_exit(fn ->
        if previous,
          do: ForgeTest.Config.put(:forge_worker, :harness_opts, previous),
          else: ForgeTest.Config.delete(:forge_worker, :harness_opts)

        ForgeTest.Config.delete(:forge_worker, :extra_env)
      end)

      ForgeTest.Config.put(:forge_worker, :harness_opts,
        codex_executable: fake_codex_executable(),
        model: "opus-from-the-machine",
        effort: "effort-from-the-machine"
      )

      job = origin |> chat() |> Map.put("harness", "codex")
      ForgeTest.Config.put(:forge_worker, :extra_env, [{"FAKE_CODEX_SCENARIO", "success"}])

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert_codex_thread_has_no_machine_dials(root, job["job_id"])
    end

    # The MCP config is the third thing a chat takes by its own route to the runner.
    test "a chat is given its MCP config", context do
      %{client: client, origin: origin} = context

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = put_in(chat(origin), ["git", "token"], "chat-token")
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      job_dir = Path.join([context.root, "jobs", job["job_id"]])
      config = Path.join([job_dir, "home", ".forge-mcp.json"])
      assert File.stat!(config).mode |> Bitwise.band(0o777) == 0o600

      assert %{
               "mcpServers" => %{
                 "forge" => %{"url" => "http://platform.test/mcp", "headers" => headers}
               }
             } =
               config |> File.read!() |> Jason.decode!()

      assert headers == %{"Authorization" => "Bearer chat-token"}
      args = File.read!(Path.join(job_dir, "fake-args.txt"))
      assert args =~ "--mcp-config #{config} --strict-mcp-config"
      refute args =~ "chat-token"
    end

    # Preparation that *raises* rather than returning an error — a root that cannot be created,
    # a full disk. A workflow job runs in a task with a catch-all around it; this is a process
    # and needs its own, or the platform believes the conversation is running for ever and holds
    # a slice against it. Driven directly, because the link's root is the whole worker's.
    test "a conversation whose preparation raises is reported as failed too", context do
      %{origin: origin} = context
      job = chat(origin)

      {:ok, pid} =
        ForgeWorker.Job.Conversation.start_link(
          assignment: job,
          link: self(),
          root: "/proc/forge-cannot-exist"
        )

      ref = Process.monitor(pid)
      job_id = job["job_id"]

      assert_receive {:terminal, ^job_id, "failed", %{"reason" => reason}}, 5_000
      assert reason =~ "Error"
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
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

    # `docs/design/pages.md` § Recording a publish: a page travels with the turn that wrote it, its files
    # uploaded under the chat's prefix by their hash, and a turn that changed nothing says nothing.
    test "a page written in a turn goes out with it, and only a changed page after that",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = page_chat(origin)
      push(client, @topic, "assign", job)
      {%{"turn" => 1, "pages" => none, "invalid_pages" => %{}}, _} = take_push("turn")
      assert none == %{}

      %{"turn" => 2, "pages" => %{"form" => files}, "invalid_pages" => %{}} =
        say_for_turn(client, job, "m-2", "PAGE the form")

      assert Map.keys(files) == ["app.js", "index.html"]
      html_hash = :crypto.hash(:sha256, "<p>the form</p>\n") |> Base.encode16(case: :lower)
      assert %{"hash" => ^html_hash, "key" => key, "size" => 16} = files["index.html"]
      assert String.starts_with?(key, "job/c1/out/" <> html_hash <> "-")
      assert_receive {:uploaded, "/store/" <> ^key, ["Bearer out-token"], _q, "<p>the form</p>\n"}

      assert_receive {:uploaded, "/store/job/c1/out/" <> _, ["Bearer out-token"], _q,
                      "start();\n"}

      # Nothing changed: not reported, not uploaded again.
      assert %{"turn" => 3, "pages" => same} = say_for_turn(client, job, "m-3", "thanks")
      assert same == %{}
      refute_receive {:uploaded, "/store/job/c1/out/" <> _, _, _, _}

      # One file changed: the page is reported whole, the file that did not change without a key.
      assert %{"turn" => 4, "pages" => %{"form" => files}} =
               say_for_turn(client, job, "m-4", "PAGEEDIT")

      assert %{"hash" => ^html_hash} = files["index.html"]
      refute Map.has_key?(files["index.html"], "key")
      assert %{"key" => _} = files["app.js"]

      # A file removed is a change too, though nothing was uploaded.
      assert %{"turn" => 5, "pages" => %{"form" => files}} =
               say_for_turn(client, job, "m-5", "PAGEGONE")

      assert Map.keys(files) == ["index.html"]
      refute Map.has_key?(files["index.html"], "key")

      push(client, @topic, "close", %{"job_id" => job["job_id"], "reason" => "done"})
      take_push("hibernated")
    end

    test "a page that the platform already holds, by its spec, is not uploaded or reported",
         context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      html = "<p>the form</p>\n"
      js = "start();\n"
      hash = fn bytes -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) end

      job =
        origin
        |> page_chat()
        |> put_in(["spec", "pages"], [
          %{
            "name" => "form",
            "version" => 1,
            "files" => %{
              "index.html" => %{"hash" => hash.(html), "size" => byte_size(html)},
              "app.js" => %{"hash" => hash.(js), "size" => byte_size(js)}
            }
          }
        ])

      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      assert %{"turn" => 2, "pages" => pages} = say_for_turn(client, job, "m-2", "PAGE the form")
      assert pages == %{}
      refute_receive {:uploaded, "/store/job/c1/out/" <> _, _, _, _}

      push(client, @topic, "close", %{"job_id" => job["job_id"], "reason" => "done"})
      take_push("hibernated")
    end

    # The boundary, which `"../../escaped"` does not reach: that one leaves the job directory
    # by so much that even a weakened guard refuses it, so it proves only that *something* is
    # checked. A sibling that shares the folder's name as a prefix is what separates the two
    # readings — `history-evil` starts with `history` and is not inside it — and a guard
    # written as a prefix test on the string rather than on the path would take it. CLAUDE.md
    # § Rules is about this exact check.
    test "a history folder beside the folder, sharing its name, is refused too", context do
      %{client: client, origin: origin, root: root} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job =
        chat(origin)
        |> Map.put("history", [
          %{"dir" => "../history-evil", "metadata" => "a sibling, not a child"},
          %{"dir" => "/forge-link-test-elsewhere", "metadata" => "somewhere else entirely"}
        ])

      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      job_dir = Path.join([root, "jobs", job_id])
      refute File.exists?(Path.join(job_dir, "history-evil"))

      # An absolute name is not refused but neutralised: `Path.join/2` drops the leading slash,
      # so it lands inside the folder rather than at the root of the machine. Written down
      # because the guard reads as though it refused one, and what it does is this. The name is one
      # no machine has: it was `/etc/forge`, which a machine running a forge worker does have, so
      # the assertion below failed there, and on every gate run on one.
      refute File.exists?("/forge-link-test-elsewhere")
      assert File.exists?(Path.join([job_dir, "history", "forge-link-test-elsewhere", "job.md"]))
    end

    test "its work is on its own branch, one commit per turn", context do
      %{client: client, origin: origin} = context
      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = chat(origin, env: [{"FAKE_COMMIT", "yes"}])
      job_id = job["job_id"]
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      push(client, @topic, "message", %{"job_id" => job_id, "message_id" => "m", "text" => "more"})

      {%{"turn" => 2}, _} = take_push("turn")

      # Pushing moves the remote-tracking ref that `Checkout.squash/5` resets to, so turn two
      # is built on turn one rather than replacing it. Both turns' work is on the branch.
      branch = "refs/heads/chat/" <> job_id
      files = git!(nil, ["-C", origin, "ls-tree", "--name-only", branch])
      assert files =~ "turn-1.md"
      assert files =~ "turn-2.md"
    end
  end
end
