defmodule ForgeWorker.LinkTest.CrashingHarness do
  @moduledoc """
  A driver that raises while the runner builds the command — the moment before the credential is
  opened, and the one crash whose report would print whatever form the credential was carried in.
  """

  @behaviour ForgeWorker.Harness

  @impl true
  def capabilities, do: %{resume: true, streaming_input: true}

  @impl true
  def command(_spec, _job_dir, _opts) do
    send(ForgeTest.Config.get_env(:forge_worker, :crashing_harness_test), {:crashing, self()})
    raise("this driver cannot build a command")
  end

  @impl true
  def parse_line(_line), do: []

  @impl true
  def encode_message(text), do: [text, "\n"]

  @impl true
  def encode_interrupt(id), do: [id, "\n"]

  @impl true
  def driver, do: "claude_code"

  @impl true
  def probe(_opts),
    do: %{driver: "claude_code", name: "Crashing", version: nil, aliases: [], efforts: []}
end

defmodule ForgeWorker.LinkTest.RaisingHarness do
  @moduledoc """
  A driver whose probe blows up instead of answering. `ClaudeCode.probe/1` swallows its own
  failures — a missing binary, an unreachable API — so it is the one thing that cannot reach
  the rescue in `Link.harness_offer/0`, which is what the rescue is for.
  """

  @behaviour ForgeWorker.Harness

  @impl true
  def capabilities, do: %{resume: true, streaming_input: true}

  @impl true
  def command(_spec, _job_dir, _opts), do: {"/bin/true", [], []}

  @impl true
  def parse_line(_line), do: []

  @impl true
  def encode_message(text), do: [text, "\n"]

  @impl true
  def encode_interrupt(id), do: [id, "\n"]

  @impl true
  def driver, do: "raising"

  @impl true
  def probe(_opts), do: raise("this driver cannot describe itself")
end

defmodule ForgeWorker.LinkTest.RecordingSlice do
  @moduledoc """
  `Slice.Direct`, plus a note to the test of what it was asked to confine.

  The interesting part of that note is how the environment was split. A plain value becomes
  `--setenv=NAME=VALUE` on the `systemd-run` command line and an assignment in the wrapper
  shell's own argv; a secret is in neither, nor anywhere else the slice is told, only in the file
  the process loads itself. That split is the difference between a push credential no other user
  can see and one any of them can read out of `/proc/*/cmdline` or the unit's properties —
  `docs/design/secrets.md` § Delivery.
  """

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def prepare(opts) do
    if test = ForgeTest.Config.get_env(:forge_worker, :slice_reporter),
      do: send(test, {:slice, opts})

    ForgeWorker.Slice.Direct.prepare(opts)
  end

  @impl ForgeWorker.Slice
  defdelegate wrap(executable, args, context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate cleanup(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate enter(job_id), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate own(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate run_as(owner, executable, args), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate leave(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.LinkTest.UserSlice do
  @moduledoc """
  `Slice.Direct`, telling the test what happened to the job's user and in what order: made,
  handed the tree, a git command run as it, and gone — with, at that last, whether the ticket's
  template had already been kept, which is what must not happen while the user still owns it.
  """

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  defdelegate prepare(opts), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate wrap(executable, args, context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate cleanup(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  def enter(job_id) do
    tell({:enter, job_id})
    {:ok, %{job_id: job_id}}
  end

  @impl ForgeWorker.Slice
  def own(_owner, paths) do
    tell({:own, paths})
    :ok
  end

  @impl ForgeWorker.Slice
  def run_as(_owner, executable, args) do
    tell({:as, git_command(args)})
    {executable, args}
  end

  # Whether the ticket's template — which the test names, since only it knows where — was already
  # there when the user went.
  @impl ForgeWorker.Slice
  def leave(_owner, paths) do
    kept =
      case ForgeTest.Config.get_env(:forge_worker, :template_probe) do
        nil -> nil
        template -> File.exists?(template)
      end

    tell({:leave, paths, kept})
    :ok
  end

  defp tell(message) do
    if test = ForgeTest.Config.get_env(:forge_worker, :slice_reporter),
      do: send(test, {:user, message})
  end

  defp git_command(["-c", _setting | rest]), do: git_command(rest)
  defp git_command([command | _rest]), do: command
  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.LinkTest do
  @moduledoc """
  The worker's end of the protocol, against a simulated platform: what it says on joining,
  what it does with an assignment, and what it keeps saying until it is acked.

  **Why end to end.** The worker's whole link to a platform: a real channel, real git and real
  harness scripts, and the job's user and slice.
  """

  use ForgeTest.Case, tier: :e2e, async: true

  import Slipstream.SocketTest

  import ForgeWorker.Fixtures

  alias ForgeWorker.Link
  alias ForgeWorker.LinkTest.{CrashingHarness, RaisingHarness, RecordingSlice, UserSlice}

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

    # A name of its own: the link is registered under `ForgeWorker.Link` in a release, and two tests
    # that ran at once could not both hold it. The lines the machine writes find it through the
    # overlay (`ForgeWorker.Log`).
    link = :"link-#{System.unique_integer([:positive])}"
    ForgeTest.Config.put(:forge_worker, :link, link)

    client =
      start_supervised!(
        {Link,
         [
           name: link,
           uri: "ws://localhost/worker/websocket",
           test_mode?: true,
           worker_id: "w-1",
           root: root
         ]}
      )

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
      # to be converted: a poll of the link's state, which the test does not drive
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
      {%{"job_id" => ^job_id, "result" => result}, _before} = take_push("result")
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
      ready(context)
      {_first, _log} = run_command(client, origin |> command_assignment(@leaves) |> warm())
      marker = Path.join([root, "volumes", "command", @warm_ticket <> ".json"])
      before = File.read!(marker)

      ForgeTest.Config.put(:forge_worker, :volume, ForgeWorker.RefusingVolume)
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
      :ok = Supervisor.terminate_child(ForgeWorker.Supervisor, ForgeWorker.Update)
      Process.register(self(), ForgeWorker.Update)

      on_exit(fn -> Supervisor.restart_child(ForgeWorker.Supervisor, ForgeWorker.Update) end)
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

    test "carries what the update has to say of itself in its join", context do
      %{client: client} = context
      ForgeWorker.Config.remember({ForgeWorker.Update, :snapshot}, %{"unable" => "layout"})
      on_exit(fn -> ForgeWorker.Config.forget({ForgeWorker.Update, :snapshot}) end)

      disconnect(client, :closed)
      connect_and_assert_join(client, @topic, %{"update" => %{"unable" => "layout"}}, :ok)
    end
  end

  describe "an unhealthy machine" do
    setup do
      name = :"link-health-#{System.unique_integer([:positive])}"
      ForgeTest.Config.put(:forge_worker, :health, name)
      on_exit(fn -> ForgeTest.Config.delete(:forge_worker, :health) end)
      %{health: name}
    end

    defp health(%{health: name, client: client}, managed, link \\ nil) do
      test = self()
      link = link || client

      start_supervised!(
        {ForgeWorker.Health,
         name: name,
         link: link,
         probe_ms: nil,
         managed: fn -> managed end,
         reboot: fn ->
           send(test, :rebooted)
           :ok
         end}
      )

      name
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

    # Codex's rollout is carried the same way, and its version rule is the old one: the exact
    # release that wrote it (`docs/design/codex.md` § The version check).
    for {version, resumes?} <- [{"9.9.9", true}, {"1.0.0", false}, {nil, false}] do
      test "a Codex rollout written by #{inspect(version)} #{if resumes?, do: "is", else: "is not"} resumed",
           context do
        %{client: client, origin: origin, root: root} = context
        version = unquote(version)

        ForgeTest.Config.put(:forge_worker, :harness_opts,
          codex_executable: fake_codex_executable()
        )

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

  # A workflow job takes a different path to the harness than a conversation does — its own
  # `start_runner/4` — so it needs its own test. Writing only the conversation's left this
  # unproved: removing the workflow path's model handling failed nothing at all.
  test "a job runs on the model its spec names, over the machine's", context do
    %{client: client, origin: origin, root: root} = context
    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    ForgeTest.Config.put(:forge_worker, :harness_opts,
      executable: fake_executable(),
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
      executable: fake_executable(),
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
      executable: fake_executable(),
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

  # The agent gets the worker's own push credential, because it works in a real clone and may
  # fetch and push on its own. It is marked `{:secret, _}` at two independent places — here and
  # in `Conversation.git_env/1` — and this is the first of them.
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

  # The archive is promised in the job's prompt, so the platform's door and the job's own token
  # have to reach the runner by the route the job really takes (`docs/design/archive.md`): a
  # `nil` in `Link.start_runner/4` leaves a job with no folder and nothing else failing.
  test "a workflow job is given its archive, and one with no token is not", context do
    %{client: client, origin: origin} = context
    ForgeWorker.RecordingMount.watch(context.root)

    connect_and_assert_join(client, @topic, %{}, :ok)
    assert_push(@topic, "ready", %{})

    job = put_in(assignment(origin), ["git", "token"], "job-token")
    push(client, @topic, "assign", job)
    {%{"result" => _result}, _events} = take_push("result")

    folder = Path.join([context.root, "jobs", job["spec"]["job_id"], "archive"])
    assert_received {:mounted, _socket, ^folder}

    without = assignment(origin)
    push(client, @topic, "assign", without)
    {%{"result" => _result}, _events} = take_push("result")

    folder = Path.join([context.root, "jobs", without["spec"]["job_id"], "archive"])
    refute_received {:mounted, _socket, ^folder}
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

      # Not a turn and not an event: the harness has been given nothing to answer.
      refute_push(@topic, _event, _payload, 500)
      assert File.read!(Path.join([root, "jobs", job_id, "conversation.md"])) =~ "hello"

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

    # The archive's grant is the third thing a chat takes by its own route to the runner.
    test "a chat is given its archive", context do
      %{client: client, origin: origin} = context
      ForgeWorker.RecordingMount.watch(context.root)

      connect_and_assert_join(client, @topic, %{}, :ok)
      assert_push(@topic, "ready", %{})

      job = put_in(chat(origin), ["git", "token"], "chat-token")
      push(client, @topic, "assign", job)
      {%{"turn" => 1}, _} = take_push("turn")

      folder = Path.join([context.root, "jobs", job["job_id"], "archive"])
      assert_received {:mounted, _socket, ^folder}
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
        executable: fake_executable(),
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
        executable: fake_executable(),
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
        executable: fake_executable(),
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
        executable: fake_executable(),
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
