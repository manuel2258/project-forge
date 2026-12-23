defmodule ForgeWorker.Job.RunnerStreamingTest.NoStreaming do
  @moduledoc "A driver that cannot be written to, which is the thing a conversation must refuse."

  @behaviour ForgeWorker.Harness

  @impl true
  def capabilities, do: %{resume: true, streaming_input: false}

  @impl true
  def command(_spec, _job_dir, _opts), do: {"/bin/true", [], []}

  @impl true
  def parse_line(_line), do: []

  @impl true
  def encode_message(text), do: [text, "\n"]

  @impl true
  def encode_interrupt(id), do: [id, "\n"]

  @impl true
  def driver, do: "none"

  @impl true
  def probe(_opts), do: %{driver: "none", name: "None", version: nil, aliases: [], efforts: []}
end

defmodule ForgeWorker.Job.RunnerStreamingTest do
  @moduledoc """
  A harness that can still be spoken to after it starts.

  Everything here fails against the runner as it was, and mostly fails silently, which is why
  each test says what the old behaviour looked like. The invocation is the one
  `measure/lib/streaming.sh` measured against the real harness; the fake reproduces its three
  load-bearing behaviours (`FAKE_SCENARIO=chat`).

  The harness is `ForgeWorker.FakeClaude`, the Elixir twin of that script, run as the seam's
  in-memory process (`ForgeWorker.Job.Proc.Memory`): nothing here starts a process. A harness that
  exits with its prompt unread, and a process group, are in `ForgeWorker.Job.RunnerStreamingE2ETest`.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.Runner
  alias ForgeWorker.Job.RunnerStreamingTest.NoStreaming

  setup do
    ForgeWorker.Job.Proc.Memory.install()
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
            executable: stand_in_executable(:claude),
            credential: {:api_key, "secret-key"},
            mode: :streaming
          ] ++ Keyword.get(extra, :harness_opts, []),
        extra_env: [
          {"FAKE_SCENARIO", Keyword.get(extra, :scenario, "chat")}
          | Keyword.get(extra, :extra_env, [])
        ]
      ] ++ Keyword.drop(extra, [:spec, :extra_env, :harness_opts, :scenario])

    {:ok, pid} = Runner.start_link(opts)
    {pid, spec}
  end

  # Until the fake has taken `text` as a message (it writes each to `fake-messages.txt` as it reads
  # it): the stand-in answers a ping once it has handled everything sent before it and waits again.
  defp await_taken(pid, text) do
    ForgeWorker.Job.Proc.Memory.signals(:sys.get_state(pid).port)
    path = Path.join(:sys.get_state(pid).job_dir, "fake-messages.txt")
    assert File.read!(path) =~ text
  end

  # The runner has spawned its harness: a call to it is answered after the `continue` that did.
  defp wait_spawned(pid), do: assert(is_pid(:sys.get_state(pid).port))

  # **Forge stops a conversation past what was left of the day** (`docs/design/capacity.md` §
  # Stopping a job already running). The fake's reply streams 115 weighted tokens, so a ceiling of
  # 100 is passed by the first reply: the process is killed and the result says why.
  test "a conversation past its token ceiling is stopped, and says why", context do
    {pid, _spec} = chat(context, max_tokens: 100)

    assert Runner.send_message(pid, "hello") == :ok
    assert_receive {:ended, _job_id, result}, 5_000

    assert result.killed == :tokens
    assert result.reason == "token budget reached"
  end

  # The stream alone (a call of 100 input and a placeholder of 3 output, 115) is under 250; the
  # result's real output takes the turn to 300. Only counting the result ends it.
  test "a conversation is stopped by what its turn's result says it used", context do
    {pid, _spec} = chat(context, max_tokens: 250)

    assert Runner.send_message(pid, "hello") == :ok
    assert_receive {:ended, _job_id, result}, 5_000

    assert result.killed == :tokens
    assert result.reason == "token budget reached"
  end

  # Each turn's result settles that turn's calls only: the second turn's total is the first's and
  # its own, output included, and a result is never counted twice.
  test "a conversation's total across turns counts each turn's output once", context do
    {pid, _spec} = chat(context, max_tokens: 10_000)

    assert Runner.send_message(pid, "one") == :ok
    assert_receive {:turn, _job_id, 1, _event}, 5_000
    assert Runner.send_message(pid, "two") == :ok
    assert_receive {:turn, _job_id, 2, event}, 5_000

    assert event.payload.usage_total == 600
    assert event.payload.tokens_total == %{input: 200, cache_write: 0, cache_read: 0, output: 80}

    Runner.close(pid)
  end

  test "a conversation under its token ceiling is not stopped", context do
    {pid, _spec} = chat(context, max_tokens: 1_000)

    assert Runner.send_message(pid, "hello") == :ok
    assert_receive {:turn, _job_id, 1, event}, 5_000
    # The turn's result says what it used, 100 input and 40 output, and not the placeholder of 3
    # output on the line it streamed: 100 + 40 * 5.
    assert event.payload.usage_total == 300
    assert event.payload.tokens_total == %{input: 100, cache_write: 0, cache_read: 0, output: 40}

    assert event.payload.models_total == %{
             "fake-model" => %{input: 100, cache_write: 0, cache_read: 0, output: 40}
           }

    Runner.close(pid)
    assert_receive {:ended, _job_id, result}, 5_000
    assert result.killed == nil
  end

  # A reopened conversation with nothing waiting holds its prompt until someone writes; its
  # harness is silent because it has been given nothing, and that is not a harness failing to
  # start. The watch begins when the prompt goes down, not when the process does: while it is held
  # the runner is not timing it at all (`waiting_since` is still nil), which is what the test
  # reads, where it used to sleep for twice the limit and see nothing happen. Once the message is
  # down it is watched like any
  # other, so whether a notice follows then depends on how fast the harness answers, which under
  # a loaded test run is not fast enough to assert on.
  test "a held prompt is not a harness that never started", context do
    {pid, _spec} =
      chat(context, hold_prompt: true, start_notice_ms: 10_000, start_timeout_ms: 20_000)

    # The limits are long on purpose: once the message is down the harness is watched, and a
    # loaded machine that answers after 200 ms made this test close a runner that had already
    # given up. What it asserts is that nothing is timed while the prompt is held, which
    # `waiting_since` says whatever the limits are.
    #
    # Spawned, and holding its prompt: the runner is not timing it. That it is not is the state's
    # to say; a sleep of twice the limit showed it only if the machine kept time.
    wait_spawned(pid)
    assert :sys.get_state(pid).waiting_since == nil
    assert Process.alive?(pid)
    refute_received {:event, %{type: "job.harness.starting"}}

    assert Runner.send_message(pid, "now there is something") == :ok
    assert_receive {:turn, _job_id, 1, _event}, 5_000
    Runner.close(pid)
  end

  # Held, and then given its first message: from there its silence counts like anyone's.
  test "a held prompt is watched from the message that carries it", context do
    {pid, _spec} =
      chat(context,
        hold_prompt: true,
        extra_env: [{"FAKE_SCENARIO", "never_starts"}],
        start_notice_ms: 50,
        start_timeout_ms: 100,
        grace_ms: 100
      )

    assert Runner.send_message(pid, "anyone there?") == :ok
    assert_receive {:event, %{type: "job.harness.starting", payload: %{gave_up: true}}}, 5_000
    assert_receive {:ended, _job_id, %{reason: "the harness had not started after 0s"}}, 5_000
  end

  # The conversation that sat for 38 minutes: given its prompt, never said it started.
  test "one given its prompt that never starts is stopped, and says why", context do
    {_pid, _spec} =
      chat(context,
        extra_env: [{"FAKE_SCENARIO", "never_starts"}],
        start_notice_ms: 50,
        start_timeout_ms: 100,
        grace_ms: 100
      )

    assert_receive {:event, %{type: "job.harness.starting", payload: %{gave_up: true}}}, 5_000
    assert_receive {:ended, _job_id, result}, 5_000
    # The fake reads stdin to its end before it writes anything, and a conversation's stdin does
    # not end, so there is no stderr to quote here — the reason is the sentence alone.
    assert result.reason == "the harness had not started after 0s"
  end

  defp job_dir(context, spec), do: Path.join(context.root, spec.job_id)

  # A conversation reports a summary per turn, and its memory is part of it: as it stood when the
  # turn ended (`docs/design/claude-code-events.md` § Memory).
  test "each turn carries the job's memory as it ended", context do
    gib = 1024 ** 3
    reading = %{ceiling: gib, current: gib, peak: gib, max_events: 0, oom_kills: 1, pressure: 0.0}
    {:ok, agent} = Agent.start_link(fn -> [reading] end)

    {pid, _spec} =
      chat(context,
        slice: ForgeWorker.ScriptedSlice,
        slice_opts: %{memory_max: gib, readings: agent}
      )

    assert_receive {:turn, _job_id, 1, turn}, 5_000
    assert turn.payload.memory == %{"ceiling" => gib, "peak" => gib, "oom_kills" => 1}
    Runner.close(pid)
  end

  # The runner kept one `finished_event`, so every turn after the first overwrote the one
  # before it and the count of turns did not exist. Asserting on the runner's own turn index
  # rather than on how often the sink was called is deliberate: the sink is called before the
  # state is updated, so a test counting sink calls passes while the bug is present.
  test "each turn is reported with its own index", context do
    {pid, _spec} = chat(context)

    assert_receive {:turn, job_id, 1, first}, 5_000
    Runner.send_message(pid, "two")
    assert_receive {:turn, ^job_id, 2, second}, 5_000
    Runner.send_message(pid, "three")
    assert_receive {:turn, ^job_id, 3, third}, 5_000

    # Cumulative, as measured on the real harness. Recorded per turn by adding, a conversation
    # would report 0.01, 0.03, 0.06 — plausible, monotonic and wrong.
    assert first.payload.total_cost_usd == 0.01
    assert second.payload.total_cost_usd == 0.02
    assert third.payload.total_cost_usd == 0.03
  end

  test "a message is echoed back when the harness takes it, which is delivery", context do
    {pid, _spec} = chat(context)
    assert_receive {:turn, _job_id, 1, _}, 5_000

    Runner.send_message(pid, "a question")
    assert_receive {:turn, _job_id, 2, _}, 5_000

    delivered =
      events()
      |> Enum.filter(&(&1.type == "job.harness.delivered"))
      |> Enum.map(& &1.payload.text)

    assert "a question" in delivered
  end

  # A reopened conversation whose last word was the agent's has nothing to answer. Delivering
  # the prompt at start, as a first start does, is a billed turn spent answering the opening
  # message a second time as though it were new — which is what the old path did, because the
  # platform handed a reopen the first `chat.message` as its prompt.
  # A conversation's documents are collected every turn, so what its last process left in
  # `out/` is recorded; a reopen that resumes its session clears it as a cold one does, whether
  # or not the resume is a fork.
  test "a resumed conversation starts with nothing in out/", context do
    held = spec(%{kind: :chat, prompt: nil, branch: "chat/held"})
    stale = Path.join([job_dir(context, held), "out", "stale.md"])
    File.mkdir_p!(Path.dirname(stale))
    File.write!(stale, "recorded last time\n")

    {pid, _spec} =
      chat(context, spec: held, hold_prompt: true, harness_opts: [resume_session: "sess-42"])

    refute File.exists?(stale)

    # Stopped before the test's directory is removed: the harness, which finds no session to
    # resume, is still writing into it.
    ref = Process.monitor(pid)
    Runner.close(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  # Composed when the message arrives, into a directory the conversation's last process had for
  # its own: a `prompt.md` it left as a link is replaced, not written through.
  test "a held prompt is written new, not through a link the last process left", context do
    held = spec(%{kind: :chat, prompt: nil, replay: "# So far\n", branch: "chat/held"})
    job_dir = job_dir(context, held)
    File.mkdir_p!(job_dir)
    victim = Path.join(tmp_dir("outside"), "victim")
    File.write!(victim, "untouched")
    File.ln_s!(victim, Path.join(job_dir, "prompt.md"))

    {pid, _spec} = chat(context, spec: held, hold_prompt: true)
    assert Runner.send_message(pid, "hello") == :ok
    assert_receive {:turn, _job_id, 1, _event}, 5_000
    Runner.close(pid)

    assert File.read!(victim) == "untouched"
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(job_dir, "prompt.md"))
  end

  test "a held prompt waits for the first message and goes down with it", context do
    held =
      spec(%{
        kind: :chat,
        prompt: nil,
        replay: "# The conversation so far\n",
        branch: "chat/held"
      })

    {pid, spec} = chat(context, spec: held, hold_prompt: true)
    lines = Path.join(job_dir(context, spec), "fake-lines.jsonl")

    # Nothing was sent, so nothing was answered: no turn, and the harness has read no line.
    ForgeWorker.Job.Proc.Memory.signals(:sys.get_state(pid).port)
    refute_received {:turn, _job_id, _index, _event}
    refute File.exists?(lines)
    refute File.exists?(Path.join(job_dir(context, spec), "prompt.md"))

    assert Runner.send_message(pid, "and what about the tests?") == :ok
    assert_receive {:turn, _job_id, 1, _event}, 5_000

    # One message, carrying both: the context a first start would have been given, and what
    # the person said next as its end. Two messages would be two turns, the first of them the
    # one this exists to avoid.
    assert [line] = lines |> File.read!() |> String.split("\n", trim: true)
    %{"message" => %{"content" => [%{"text" => text}]}} = Jason.decode!(line)

    assert String.starts_with?(text, "# You are in a conversation")
    assert text =~ "## This conversation was reopened"
    assert String.ends_with?(String.trim_trailing(text), "and what about the tests?")

    # `prompt.md` is the prompt as the harness was given it, which is this one.
    assert File.read!(Path.join(job_dir(context, spec), "prompt.md")) == text

    # And the one after it is an ordinary message: the prompt went once.
    assert Runner.send_message(pid, "thanks") == :ok
    assert_receive {:turn, _job_id, 2, _event}, 5_000
    assert [_first, second] = lines |> File.read!() |> String.split("\n", trim: true)
    assert %{"message" => %{"content" => [%{"text" => "thanks"}]}} = Jason.decode!(second)
  end

  # An interrupted turn reports `error_during_execution` with a null result — exactly what a
  # genuine failure reports. Only the runner knows it asked, so only the runner can say; left
  # to the payload, an operator's own Stop renders in their conversation as an error.
  test "an interrupted turn is labelled as interrupted, not as the error it claims", context do
    {pid, _spec} = chat(context, extra_env: [{"FAKE_TURN_SECONDS", "3"}])
    assert_receive {:turn, _job_id, 1, _}, 5_000

    Runner.send_message(pid, "SLOW please")
    await_taken(pid, "SLOW please")
    assert Runner.interrupt(pid) == :ok

    assert_receive {:turn, _job_id, 2, cut}, 5_000
    assert cut.payload.subtype == "error_during_execution"
    assert cut.payload.is_error == true
    assert cut.payload[:interrupted] == true

    # And the next turn is ordinary: the process survived the interrupt.
    Runner.send_message(pid, "after")
    assert_receive {:turn, _job_id, 3, after_turn}, 5_000
    assert after_turn.payload.subtype == "success"
    refute after_turn.payload[:interrupted]
  end

  # `kill/2` declined to record a reason whenever a result had already been seen, which is right
  # for a job — a result means the work finished and the signal only hurried the exit. A
  # conversation produces one every turn, so from turn two onwards a cancel silently stopped
  # being recorded as a cancel and the conversation looked like it ended on its own.
  test "cancelling after a turn has completed is still recorded as a cancel", context do
    {pid, _spec} = chat(context)
    assert_receive {:turn, _job_id, 1, _}, 5_000

    Runner.cancel(pid)

    # The reason, not the death: the process ends either way, so a test that only watches it
    # exit passes while the cancel goes unrecorded and the conversation reads as having
    # stopped by itself.
    assert {:ok, result} = Runner.await(pid, 10_000)
    assert result.killed == :operator
  end

  test "closing ends the process without cutting the turn in flight", context do
    {pid, _spec} = chat(context)
    assert_receive {:turn, _job_id, 1, _}, 5_000

    ref = Process.monitor(pid)
    assert Runner.close(pid) == :ok

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
  end

  # Started and then never answering looks exactly like a conversation that has stopped
  # replying, so it is refused where it can still be reported.
  test "a harness that cannot take streaming input is refused, not started", context do
    Process.flag(:trap_exit, true)

    assert {:error, {:unsupported, :streaming_input}} =
             Runner.start_link(
               spec: spec(),
               root: context.root,
               worktree: context.worktree,
               harness: NoStreaming,
               harness_opts: [mode: :streaming]
             )
  end

  test "the conversation controls are refused on an ordinary job", context do
    {:ok, pid} =
      Runner.start_link(
        spec: spec(),
        root: context.root,
        worktree: context.worktree,
        harness_opts: [executable: stand_in_executable(:claude), credential: {:api_key, "k"}],
        extra_env: [{"FAKE_SCENARIO", "hang"}]
      )

    assert Runner.send_message(pid, "hello") == {:error, :unsupported}
    assert Runner.interrupt(pid) == {:error, :unsupported}
    assert Runner.close(pid) == {:error, :unsupported}

    # `hang` sleeps for a minute; left running it outlives the temporary directories the test
    # removes on exit, and complains about it on the way out.
    ref = Process.monitor(pid)
    Runner.cancel(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 20_000
  end

  defp events, do: receive_all([])

  defp receive_all(acc) do
    receive do
      {:event, event} -> receive_all([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # **A chat whose account is limited asks for another credential and goes on** (`docs/design/
  # credentials.md` § Swapping a credential in place): the stand-in's first process is stopped by
  # the limit (`chat_limited`), and the one started after it answers.
  describe "swapping a credential in place" do
    # Held, as a conversation is: its first message carries the composed context and what the person
    # said, so that the process is sent the one message and is limited by it. A chat that is not held
    # is sent its prompt at start and the person's words after, which race the limit it ends on.
    defp limited_chat(context, extra \\ []) do
      test_pid = self()

      chat(
        context,
        Keyword.merge(
          [
            scenario: "chat_limited",
            hold_prompt: true,
            ask_credential: fn request -> send(test_pid, {:asked, request}) end
          ],
          extra
        )
      )
    end

    defp answer(key, job_id) do
      %{
        "harness" => "claude_code",
        "kind" => "api_key",
        "sealed" => ForgeCore.Job.Credential.seal(key, worker_token_hash(), job_id)
      }
    end

    defp kept(pid, name) do
      dir = pid |> :sys.get_state() |> Map.fetch!(:job_dir)

      case File.read(Path.join(dir, name)) do
        {:ok, text} ->
          text

        {:error, _} ->
          {:messages, mail} = Process.info(self(), :messages)
          seen = for {:event, %{type: type}} <- mail, do: type

          flunk(
            "#{name} is not kept; the job directory holds #{inspect(File.ls!(dir))}; " <>
              "events seen after: #{inspect(seen)}; fake-messages: " <>
              inspect(File.read(Path.join(dir, "fake-messages.txt"))) <>
              "; run-1 messages: " <>
              inspect(File.read(Path.join(dir, "fake-run-1.messages"))) <>
              "; run-2 args: " <> inspect(File.read(Path.join(dir, "fake-run-2.args")))
          )
      end
    end

    for {name, extra} <- [
          {"a process that stays up", []},
          {"a process that has gone", [extra_env: [{"FAKE_LIMIT_EXITS", "1"}]]}
        ] do
      test "the turn it cut off is sent again on the credential it is given: #{name}", context do
        {pid, spec} = limited_chat(context, unquote(extra))

        assert Runner.send_message(pid, "hello") == :ok

        # The turn is reported as the turn it is, labelled as one a swap follows, before the ask.
        assert_receive {:turn, _job_id, 1, turn}, 5_000
        assert turn.payload.swapping == true
        assert_receive {:asked, request}, 5_000

        assert request["rate_limit"]["status"] == "rejected"
        assert request["harness"] == %{}

        # Nothing can be written to it while the answer is awaited.
        assert Runner.send_message(pid, "too soon") == {:error, :swapping}

        send(pid, {:credential, request["ref"], answer("key-two", spec.job_id)})
        job_id = spec.job_id
        assert_receive {:credential_swapped, ^job_id, %{"sealed" => _}}, 5_000
        assert_receive {:turn, _job_id, 2, second}, 5_000
        refute Map.get(second.payload, :swapping)

        # The process that was limited was sent the one message, and nothing after it: whatever
        # answered the turn again was the new one.
        sent_to_first = kept(pid, "fake-run-1.messages") |> String.split("\n", trim: true)
        assert length(sent_to_first) == 1, inspect(sent_to_first, limit: :infinity)
        assert kept(pid, "fake-run-2.args") =~ "--resume sess-42"
        assert kept(pid, "fake-run-2.env") =~ "ANTHROPIC_API_KEY=key-two"
        assert kept(pid, "fake-run-1.env") =~ "ANTHROPIC_API_KEY=secret-key"

        # The one line saying why, then what the person said: and not the composed preamble.
        sent = kept(pid, "fake-run-2.messages")
        assert sent =~ "Your previous answer was cut off by a usage limit"
        assert sent =~ "hello"
        refute sent =~ "too soon"

        Runner.close(pid)
      end
    end

    test "none to give leaves the chat on the credential it had and free to be written to",
         context do
      {pid, _spec} = limited_chat(context)
      assert Runner.send_message(pid, "hello") == :ok
      assert_receive {:asked, request}, 5_000

      send(pid, {:credential, request["ref"], nil})
      job_id = :sys.get_state(pid).spec.job_id
      assert_receive {:swap_over, ^job_id}, 5_000
      assert Runner.send_message(pid, "again") == :ok
      refute File.exists?(Path.join(:sys.get_state(pid).job_dir, "fake-run-2.args"))

      Runner.close(pid)
    end

    test "an answer that never comes ends the chat, naming the request it did not take",
         context do
      {pid, spec} = limited_chat(context, swap_wait_ms: 50)
      assert Runner.send_message(pid, "hello") == :ok
      assert_receive {:asked, request}, 5_000

      # A harness that survived its limit is ended with the wait, so that it cannot go on spending on
      # a credential the platform may already have left; the result names the request it did not take.
      assert_receive {:ended, _job_id, result}, 5_000
      assert result.harness["credential_request"] == request["ref"]
      refute File.exists?(Path.join(job_dir(context, spec), "fake-run-2.args"))
    end

    # The report blocks and the turn ended well all the same: nothing stopped it, and a swap would
    # send its message a second time.
    test "a turn that ended well under a blocking report is not swapped", context do
      {pid, _spec} = limited_chat(context, extra_env: [{"FAKE_LIMIT_OK", "1"}])
      assert Runner.send_message(pid, "hello") == :ok
      assert_receive {:turn, _job_id, 1, turn}, 5_000
      refute Map.get(turn.payload, :swapping)
      assert Runner.send_message(pid, "again") == :ok
      refute_received {:asked, _request}
      refute File.exists?(Path.join(:sys.get_state(pid).job_dir, "fake-run-2.args"))

      Runner.close(pid)
    end

    test "a chat that is not limited asks for nothing", context do
      {pid, _spec} = limited_chat(context, scenario: "chat")
      assert Runner.send_message(pid, "hello") == :ok
      assert_receive {:turn, _job_id, 1, turn}, 5_000
      refute Map.get(turn.payload, :swapping)
      refute_received {:asked, _request}

      Runner.close(pid)
    end
  end
end
