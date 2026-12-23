defmodule ForgeWorker.Harness.ClaudeCodeTest do
  @moduledoc """
  The Claude Code driver: what it reads from the harness stream.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures

  alias ForgeWorker.Harness.ClaudeCode

  describe "usage events" do
    # One per `assistant` line that carries a call's usage, keyed by the call's id: the same call
    # repeats across lines and `ForgeWorker.Job.Meter` counts it once.
    test "an assistant line reports its call's usage by kind, ahead of its content" do
      line =
        ~s({"type":"assistant","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":6},"content":[{"type":"text","text":"hi"}]}})

      assert [
               %{
                 type: "usage",
                 payload: %{
                   message_id: "msg_1",
                   model: "claude-opus-5-5",
                   parent_tool_use_id: nil,
                   tokens: %{input: 3, cache_write: 4, cache_read: 5, output: 6}
                 }
               },
               %{type: "text"}
             ] = ClaudeCode.parse_line(line)
    end

    test "a subagent's line says so, and a line without a call id or usage says nothing" do
      sub =
        ~s({"type":"assistant","parent_tool_use_id":"agent-1","message":{"id":"msg_2","usage":{"output_tokens":9},"content":[]}})

      # A line that names no model reports none, and the meter counts it with no model's weights.
      assert [
               %{
                 type: "usage",
                 payload: %{parent_tool_use_id: "agent-1", model: nil, tokens: tokens}
               }
             ] = ClaudeCode.parse_line(sub)

      assert tokens == %{input: 0, cache_write: 0, cache_read: 0, output: 9}

      no_id = ~s({"type":"assistant","message":{"usage":{"output_tokens":9},"content":[]}})
      no_usage = ~s({"type":"assistant","message":{"id":"msg_3","content":[]}})
      assert ClaudeCode.parse_line(no_id) == []
      assert ClaudeCode.parse_line(no_usage) == []
    end
  end

  # The output on a streamed line is the placeholder Claude Code writes before the call's last
  # figures arrive; what a process really used is in each `result`'s
  # `model_usage_since_last_result`, which is what the driver settles to, ahead of `finished`.
  describe "settled usage" do
    defp result(extra) do
      ~s({"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_ms":5,"total_cost_usd":0.1#{extra},"result":"ok","session_id":"s"})
    end

    test "a result settles what it used since the last one, by model, ahead of finished" do
      since =
        ~s(,"model_usage_since_last_result":{"opus":{"inputTokens":3,"cacheCreationInputTokens":4,"cacheReadInputTokens":5,"outputTokens":600},"haiku":{"inputTokens":1,"outputTokens":40}})

      assert [%{type: "usage", payload: payload}, %{type: "finished"}] =
               ClaudeCode.parse_line(result(since))

      assert payload == %{
               settled: %{
                 "opus" => %{input: 3, cache_write: 4, cache_read: 5, output: 600},
                 "haiku" => %{input: 1, cache_write: 0, cache_read: 0, output: 40}
               }
             }
    end

    test "the session's carried modelUsage beside it is not read" do
      line =
        result(
          ~s(,"model_usage_since_last_result":{"opus":{"outputTokens":7}},"modelUsage":{"opus":{"inputTokens":9,"outputTokens":99999}})
        )

      assert [%{payload: %{settled: settled}}, _] = ClaudeCode.parse_line(line)
      assert settled == %{"opus" => %{input: 0, cache_write: 0, cache_read: 0, output: 7}}
    end

    test "a result queued behind another settles nothing, and one that does not say settles no figure" do
      assert [%{payload: %{settled: settled}}, _] =
               ClaudeCode.parse_line(result(~s(,"model_usage_since_last_result":{})))

      assert settled == %{}

      assert [%{type: "finished"}] = ClaudeCode.parse_line(result(""))
    end
  end

  describe "command/3" do
    test "builds the documented headless invocation with budgets from the spec" do
      {exe, args, env} =
        ClaudeCode.command(spec(), "/jobs/j",
          executable: "/bin/claude",
          credential: {:api_key, "k"}
        )

      assert exe == "/bin/claude"

      assert args ==
               ~w(-p --output-format stream-json --verbose --max-turns 40 --permission-mode bypassPermissions)

      assert Enum.take(env, 5) == [
               {"FORGE_JOB", "/jobs/j"},
               {"DISABLE_AUTOUPDATER", "1"},
               {"CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG", "1"},
               {"ANTHROPIC_API_KEY", {:secret, "k"}},
               {"CLAUDE_CODE_OAUTH_TOKEN", false}
             ]
    end

    # On Windows the job inherits the logged-in user's environment, so what routes Claude Code to a
    # service other than the one the platform named is unset, as the other credential already is.
    test "every route to another service is explicitly absent, whatever the credential" do
      for credential <- [{:api_key, "k"}, {:oauth, "t"}, nil] do
        {_exe, _args, env} = ClaudeCode.command(spec(), "/jobs/j", credential: credential)

        for name <- ~w(ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_USE_BEDROCK
                       CLAUDE_CODE_USE_VERTEX AWS_BEARER_TOKEN_BEDROCK) do
          assert {name, false} in env, "#{name} with #{inspect(credential)}"
        end
      end
    end

    # **The auto-updater is off for every harness process, and it is off here rather than on the
    # unit.** Claude Code is installed to a writable path and moved once per boot by a unit of its
    # own (`docs/design/worker-tier.md` § Updating a worker); with a live updater and a `HOME` of
    # its own a job can fetch its own build and run a version nothing reported. An earlier attempt
    # set this on `forge-worker.service` and asserted a job inherited it — it does not, because
    # `ForgeWorker.Job.Exec` composes a job's environment from an allowlist and `env -i`.
    test "turns the auto-updater off, whatever else the options say" do
      for opts <- [
            [],
            [credential: {:oauth, "t"}],
            [model: "opus", resume_session: "s", mode: :streaming]
          ] do
        {_exe, _args, env} = ClaudeCode.command(spec(), "/jobs/j", opts)
        assert {"DISABLE_AUTOUPDATER", "1"} in env, inspect(opts)
      end
    end

    # The same rule `ForgeWorker.Job.ExecTest` holds over the inherited allowlist, over the names
    # the driver sets instead: a project secret of any of these names is loaded after the driver's
    # environment and would win. Written as a loop over what `command/3` actually returns, so a
    # name added there later is covered without anyone remembering to come back.
    test "no project secret can take a name the driver sets" do
      {_exe, _args, env} = ClaudeCode.command(spec(), "/jobs/j", credential: {:api_key, "k"})

      for {name, _value} <- env do
        assert ForgeCore.Secret.validate_name(name) != :ok, name
      end
    end

    test "adds model and resume flags when asked, and sets exactly one credential" do
      {_exe, args, env} =
        ClaudeCode.command(spec(), "/jobs/j",
          model: "opus",
          resume_session: "sess-1",
          credential: {:oauth, "t"}
        )

      assert Enum.take(args, -4) == ["--model", "opus", "--resume", "sess-1"]
      assert {"CLAUDE_CODE_OAUTH_TOKEN", {:secret, "t"}} in env
      assert {"ANTHROPIC_API_KEY", false} in env

      {_exe, _args, env} = ClaudeCode.command(spec(), "/jobs/j", [])
      assert {"ANTHROPIC_API_KEY", false} in env
      assert {"CLAUDE_CODE_OAUTH_TOKEN", false} in env
    end

    # `docs/design/claude-code-events.md` § Resume: a fork starts from the session under an id of
    # its own. Only with a session to fork: the flag means nothing without `--resume`.
    test "forks a resumed session when asked, and only then" do
      {_exe, args, _env} =
        ClaudeCode.command(spec(), "/jobs/j", resume_session: "sess-1", fork_session: true)

      assert Enum.take(args, -3) == ["--resume", "sess-1", "--fork-session"]

      {_exe, args, _env} =
        ClaudeCode.command(spec(), "/jobs/j", resume_session: "sess-1", fork_session: false)

      refute "--fork-session" in args

      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", fork_session: true)
      refute "--fork-session" in args
      refute "--resume" in args
    end

    # The second dial beside `--model`, on both invocation shapes: a conversation wants it as
    # much as a workflow state does, and the driver adds it in one place for both
    # (`docs/design/claude-code-events.md`). Passed through unexamined — the levels are the CLI's.
    test "adds the resolved effort as a flag, on either shape, and only when one was resolved" do
      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", effort: "xhigh")
      assert Enum.take(args, -2) == ["--effort", "xhigh"]

      {_exe, args, _env} =
        ClaudeCode.command(spec(), "/jobs/j", mode: :streaming, effort: "low", model: "haiku")

      assert Enum.take(args, -4) == ["--model", "haiku", "--effort", "low"]

      # No effort resolved means no flag, which leaves the harness its own default rather than
      # pinning one the platform invented.
      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", model: "haiku")
      refute "--effort" in args

      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", mode: :streaming)
      refute "--effort" in args
    end

    # **An empty value is an unset one.** `is_binary("")` is true, so the earlier guard let
    # `--effort ''` and `--model ''` through, and a node whose `FORGE_CLAUDE_EFFORT=` is present
    # but empty minted that into every machine it made — failing every run there, while
    # `docs/design/claude-code-events.md` promised "else no flag". This driver is the last place
    # that can refuse it before it is a command line.
    test "an empty model or effort is no flag at all, on either shape" do
      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", model: "", effort: "")
      refute "--model" in args
      refute "--effort" in args

      {_exe, args, _env} =
        ClaudeCode.command(spec(), "/jobs/j", mode: :streaming, model: "", effort: "")

      refute "--model" in args
      refute "--effort" in args

      # And a real value either side of an empty one still arrives.
      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", model: "", effort: "high")
      assert Enum.take(args, -2) == ["--effort", "high"]
      refute "--model" in args
    end

    # A conversation has no turn ceiling — it ends when a person stops talking — and no state to
    # take a ceiling from. Nor is any invocation given a money ceiling: forge counts tokens.
    test "streaming mode takes messages on stdin and drops the turn ceiling" do
      {_exe, args, _env} =
        ClaudeCode.command(spec(), "/jobs/j", mode: :streaming, max_tokens: 1_500_000)

      assert args ==
               ~w(-p --output-format stream-json --verbose --input-format stream-json
                  --replay-user-messages --permission-mode bypassPermissions)

      refute "--max-turns" in args
    end

    test "a streaming invocation with nothing left of the day still has to say so" do
      {_exe, args, _env} = ClaudeCode.command(spec(), "/jobs/j", mode: :streaming)

      # No ceiling passed means no flag, not an unbounded one asserted as bounded. The caller
      # deciding there is nothing left is what refuses the turn; see § Spend.
      refute "--max-budget-usd" in args
    end
  end

  describe "writing to a running harness" do
    test "a message is one JSON line in the shape the harness reads" do
      assert %{"type" => "user", "message" => %{"role" => "user", "content" => content}} =
               ClaudeCode.encode_message("hello") |> IO.iodata_to_binary() |> Jason.decode!()

      assert content == [%{"type" => "text", "text" => "hello"}]

      assert ClaudeCode.encode_message("hello")
             |> IO.iodata_to_binary()
             |> String.ends_with?("\n")
    end

    test "an interrupt carries the id its acknowledgement comes back with" do
      assert %{"type" => "control_request", "request_id" => "forge-2", "request" => request} =
               ClaudeCode.encode_interrupt("forge-2") |> IO.iodata_to_binary() |> Jason.decode!()

      assert request == %{"subtype" => "interrupt"}
    end

    # Under --replay-user-messages the harness echoes a message when it takes it, which for one
    # sent mid-turn is after the current turn's result. That echo is the only evidence of
    # delivery there is, and it used to parse to nothing at all.
    test "the echo of a user message is delivery, not a tool result" do
      assert [%{type: "delivered", payload: %{text: "a question"}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"user","message":{"role":"user","content":[{"type":"text","text":"a question"}]}})
               )
    end

    test "an interrupt is acknowledged with the id that asked" do
      assert [%{type: "control", payload: payload}] =
               ClaudeCode.parse_line(
                 ~s({"type":"control_response","response":{"subtype":"success","request_id":"forge-2","response":{"still_queued":[]}}})
               )

      assert payload.request_id == "forge-2"
      assert payload.subtype == "success"
    end
  end

  describe "parse_line/1" do
    test "maps every documented message type" do
      assert [%{type: "started", payload: %{session_id: "s", model: "m", tools: ["Read"]}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"init","session_id":"s","model":"m","tools":["Read"]})
               )

      # The version that will write the session file, recorded beside it for a later resume.
      assert [%{type: "started", payload: %{version: "2.1.284"}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"init","session_id":"s","claude_code_version":"2.1.284"})
               )

      assert [%{type: "retry", payload: %{attempt: 2, error: "rate_limit"}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"api_retry","attempt":2,"max_retries":5,"error":"rate_limit"})
               )

      assert [%{type: "notice", payload: %{subtype: "plugin_install"}}] =
               ClaudeCode.parse_line(~s({"type":"system","subtype":"plugin_install"}))

      # A running counter ticked every few tokens, shown nowhere: not an event at all.
      assert [] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"thinking_tokens","tokens":120})
               )

      # The sample `docs/design/capacity.md` § What the provider reports records from the dev
      # node. It used to fall through to `unknown`, and the platform's pick needs it by name.
      line =
        ~s({"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1789210800,"rateLimitType":"five_hour","utilization":0.96,"isUsingOverage":false,"surpassedThreshold":0.9},"session_id":"s"})

      assert [%{type: "rate_limit", payload: payload}] = ClaudeCode.parse_line(line)

      assert %{
               status: "allowed_warning",
               resets_at: 1_789_210_800,
               rate_limit_type: "five_hour",
               utilization: 0.96,
               is_using_overage: false
             } = payload

      assert payload.raw["session_id"] == "s"
      assert payload.windows == nil

      # `unifiedWindows`, in the shape a third-party report shows newer releases sending: every
      # window's figure on every event. A window that is not an object is no window.
      line =
        ~s({"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1790184000,"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":0.53,"resetsAt":1790184000},"seven_day":{"utilization":0.15,"resetsAt":1790222400},"odd":7}}})

      assert [%{type: "rate_limit", payload: %{windows: windows}}] = ClaudeCode.parse_line(line)

      assert windows == %{
               "five_hour" => %{utilization: 0.53, resets_at: 1_790_184_000},
               "seven_day" => %{utilization: 0.15, resets_at: 1_790_222_400}
             }

      assert [
               %{type: "text", payload: %{text: "hi"}},
               %{type: "tool_use", payload: %{id: "t1", name: "Read", input: %{"path" => "x"}}}
             ] =
               ClaudeCode.parse_line(
                 ~s({"type":"assistant","message":{"content":[{"type":"text","text":"hi"},{"type":"thinking","thinking":"..."},{"type":"tool_use","id":"t1","name":"Read","input":{"path":"x"}}]}})
               )

      assert [
               %{
                 type: "tool_result",
                 payload: %{tool_use_id: "t1", is_error: false, bytes: 5, excerpt: "hello"}
               }
             ] =
               ClaudeCode.parse_line(
                 ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"hello"}]}]}})
               )

      assert [] = ClaudeCode.parse_line(~s({"type":"stream_event","event":{}}))

      assert [
               %{
                 type: "finished",
                 payload: %{
                   subtype: "success",
                   is_error: false,
                   num_turns: 3,
                   total_cost_usd: 0.04,
                   session_id: "s"
                 }
               }
             ] =
               ClaudeCode.parse_line(
                 ~s({"type":"result","subtype":"success","is_error":false,"num_turns":3,"total_cost_usd":0.04,"session_id":"s"})
               )
    end

    test "excerpts are cut on character boundaries" do
      long = String.duplicate("é", 3000)

      line =
        Jason.encode!(%{
          type: "user",
          message: %{content: [%{type: "tool_result", tool_use_id: "t", content: long}]}
        })

      assert [%{payload: %{excerpt: excerpt, bytes: 6000}}] = ClaudeCode.parse_line(line)
      assert String.valid?(excerpt)
      assert byte_size(excerpt) in 4094..4096
    end

    test "never drops or raises on unexpected input" do
      assert [%{type: "unknown", payload: %{type: "novel", raw: %{"type" => "novel"}}}] =
               ClaudeCode.parse_line(~s({"type":"novel"}))

      assert [%{type: "malformed", payload: %{reason: "not JSON", raw: "nope"}}] =
               ClaudeCode.parse_line("nope")

      assert [%{type: "malformed", payload: %{reason: "no type field"}}] =
               ClaudeCode.parse_line(~s({"a":1}))

      assert [] = ClaudeCode.parse_line(~s({"type":"assistant","message":{}}))
    end

    test "keeps subagent attribution" do
      assert [%{payload: %{parent_tool_use_id: "agent-1"}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"assistant","parent_tool_use_id":"agent-1","message":{"content":[{"type":"text","text":"sub"}]}})
               )
    end
  end

  describe "probe/1" do
    # **A harness, not an account.** The probe used to ask the API which models the machine's
    # token could use and whether it logged in; a machine holds no token now, and both questions
    # are the platform's, asked once per credential when it is saved (`docs/design/credentials.md`
    # § Checked on save). What is left makes no request and so cannot fail on the network.
    # Why end to end: runs the stand-in `claude --version` as the real probe does.
    @tag tier: :e2e
    test "reports the harness, its version, its aliases and its effort levels, and nothing about an account" do
      offer = ClaudeCode.probe(executable: fake_executable(), credential: {:oauth, "tok"})

      assert offer == %{
               driver: "claude_code",
               name: "Claude Code",
               version: "9.9.9",
               aliases: ~w(opus sonnet haiku fable),
               efforts: ~w(low medium high xhigh max)
             }
    end

    # A worker that cannot describe itself is still a worker that can run work, so this answers
    # rather than raising.
    # Why end to end: the probe starts the executable it is given, which is a subprocess even when
    # there is nothing at the path (`System.cmd` opens its port first).
    @tag tier: :e2e
    test "a missing binary still answers" do
      offer = ClaudeCode.probe(executable: "/nonexistent/claude")

      assert offer.version == nil
      assert offer.driver == "claude_code"
      assert offer.aliases == ~w(opus sonnet haiku fable)
      assert offer.efforts == ~w(low medium high xhigh max)
    end

    test "names its driver on its own, for when the probe cannot" do
      assert ClaudeCode.driver() == "claude_code"
    end
  end

  test "declares its capabilities" do
    assert ClaudeCode.capabilities() == %{
             resume: true,
             permission_prompting: false,
             budget_turns: true,
             budget_usd: true,
             # Measured, not assumed: `measure/lib/streaming.sh` drives the real harness and
             # asserts it. A runner asked for a conversation refuses a driver without this
             # rather than starting one that can never be spoken to.
             streaming_input: true,
             # Measured on 2.1.330 and 2.1.332 against a local Messages API, in both directions
             # (`docs/measurements.md` § Session resume): the version that wrote a session file is
             # not what decides whether the next one reads it.
             resume_across_versions: true,
             # Measured on 2.1.348 (`docs/measurements.md` § Compaction and account switch): prompt
             # mode honours `/compact`, which the runner starts as a process of its own.
             compact: :process
           }
  end

  # `docs/design/claude-code-events.md` § Compaction: what `claude -p --resume <id> --fork-session
  # "/compact"` says, as 2.1.348 said it against a local Messages API.
  describe "a compaction's lines" do
    test "the boundary is an event with both sizes, and a missing or odd size is nil" do
      line =
        ~s({"type":"system","subtype":"compact_boundary","session_id":"s","compact_metadata":{"trigger":"manual","pre_tokens":900005,"post_tokens":2947,"cumulative_dropped_tokens":1}})

      assert [%{type: "compacted", payload: payload}] = ClaudeCode.parse_line(line)
      assert %{trigger: "manual", pre_tokens: 900_005, post_tokens: 2947} = payload
      assert payload.raw["session_id"] == "s"

      assert [%{type: "compacted", payload: %{pre_tokens: nil, post_tokens: nil}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"compact_boundary","compact_metadata":{"pre_tokens":-1,"post_tokens":"x"}})
               )

      assert [%{type: "compacted", payload: %{pre_tokens: nil}}] =
               ClaudeCode.parse_line(~s({"type":"system","subtype":"compact_boundary"}))
    end

    test "the status lines stay notices, and what the compaction wrote into the session is no event" do
      assert [%{type: "notice", payload: %{subtype: "status"}}] =
               ClaudeCode.parse_line(
                 ~s({"type":"system","subtype":"status","status":"compacting"})
               )

      summary =
        ~s({"type":"user","message":{"role":"user","content":"This session is being continued"},"isSynthetic":true})

      echo =
        ~s({"type":"user","message":{"role":"user","content":"<local-command-stdout>Compacted </local-command-stdout>"},"isReplay":true,"local_command_run":{"command":"compact","args":""}})

      assert ClaudeCode.parse_line(summary) == []
      assert ClaudeCode.parse_line(echo) == []

      # Any other user line is what it was: a message a conversation sent.
      assert [%{type: "delivered"}] =
               ClaudeCode.parse_line(
                 ~s({"type":"user","message":{"role":"user","content":"hello"},"isSynthetic":false})
               )
    end

    test "the result of a compaction settles what the summarising call used, then the result" do
      line =
        ~s({"type":"result","subtype":"success","is_error":false,"num_turns":0,"total_cost_usd":1.8,"usage":{"input_tokens":0,"output_tokens":0},"result":"","local_command":"compact","session_id":"s2","model_usage_since_last_result":{"claude-haiku-4-5":{"inputTokens":900000,"outputTokens":5,"cacheReadInputTokens":7,"cacheCreationInputTokens":3},"other":{"inputTokens":1,"outputTokens":0}}})

      assert [
               %{
                 type: "usage",
                 payload: %{
                   settled: %{
                     "claude-haiku-4-5" => %{
                       input: 900_000,
                       cache_write: 3,
                       cache_read: 7,
                       output: 5
                     },
                     "other" => %{input: 1, cache_write: 0, cache_read: 0, output: 0}
                   }
                 }
               },
               %{type: "finished", payload: %{subtype: "success", session_id: "s2"}}
             ] = ClaudeCode.parse_line(line)
    end

    test "an ordinary result, and a compaction's with no usage report, add no usage event" do
      assert [%{type: "finished"}] =
               ClaudeCode.parse_line(~s({"type":"result","subtype":"success","session_id":"s"}))

      assert [%{type: "finished"}] =
               ClaudeCode.parse_line(
                 ~s({"type":"result","subtype":"success","local_command":"compact","session_id":"s"})
               )
    end
  end

  # **Claude Code 2.1.341 stops a session another account wrote** with a dialog headless mode cannot
  # answer, and a return, a compaction, Extend and a swap all land on whichever credential the pool
  # picks. The setting is on every process; a CLI that does not know it ignores it.
  test "lifts the account-switch stop on every process, whatever else the options say" do
    for opts <- [
          [],
          [credential: {:oauth, "t"}],
          [resume_session: "s", fork_session: true],
          [model: "opus", resume_session: "s", mode: :streaming]
        ] do
      {_exe, args, env} = ClaudeCode.command(spec(), "/jobs/j", opts)
      assert {"CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG", "1"} in env, inspect(opts)
      refute Enum.any?(args, &(&1 =~ "account-switch")), "a flag an older CLI refuses"
    end
  end
end
