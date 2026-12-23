defmodule ForgeWorker.Harness.ClaudeCode do
  @moduledoc """
  Driver for Claude Code run headless. Implements `docs/design/claude-code-events.md`:
  the invocation, and the mapping of documented stream-json message types to events.
  Unknown and malformed lines become events too; nothing is dropped and nothing raises.
  """

  @behaviour ForgeWorker.Harness

  alias ForgeCore.Job.Spec
  alias ForgeWorker.Job.Mcp

  @excerpt_bytes 4096

  @impl true
  def capabilities,
    do: %{
      resume: true,
      permission_prompting: false,
      budget_turns: true,
      budget_usd: true,
      streaming_input: true,
      # A session another release wrote is read as the same one: `ForgeWorker.Job.Session` does
      # not hold a resume to the version that wrote the file (`docs/measurements.md` § Session
      # resume, measured on 2.1.330 and 2.1.332).
      resume_across_versions: true,
      # Compacts a session in a process of its own, before the run's: `claude -p --resume <id>`
      # given `/compact`, which prompt mode honours (`docs/measurements.md` § Compaction and
      # account switch). A Codex thread is compacted inside the driver (`:thread`).
      compact: :process
    }

  @impl true
  def command(%Spec{} = spec, job_dir, opts) do
    executable = Keyword.get(opts, :executable, "claude")

    args =
      ["-p", "--output-format", "stream-json", "--verbose"] ++
        mode_args(spec, opts) ++
        ["--permission-mode", "bypassPermissions"] ++
        mcp_args(job_dir, opts) ++
        model_args(opts) ++ effort_args(opts) ++ resume_args(opts)

    credential = resolve(Keyword.get(opts, :credential))

    {executable, args,
     [
       {"FORGE_JOB", job_dir},
       {"DISABLE_AUTOUPDATER", "1"},
       {"CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG", "1"}
       | credential_env(credential)
     ]}
  end

  # Forge's MCP server, from the file `prepare/3` wrote (`ForgeWorker.Job.Mcp`). **Only the path is
  # an argument**: the file holds the job's token, and a command line is readable by every user on
  # the machine. `--strict-mcp-config` makes it the only server the run has, so that no `.mcp.json`
  # in the project's checkout adds another; it also ends the variadic `--mcp-config` list.
  defp mcp_args(job_dir, opts) do
    case Keyword.get(opts, :mcp) do
      nil -> []
      _mcp -> ["--mcp-config", Mcp.claude_config_path(job_dir), "--strict-mcp-config"]
    end
  end

  # Written once, with the rest of the job directory, and not again on a respawn or a swap: the home
  # is the same one and the file is the job user's by then.
  @impl true
  def prepare(%Spec{}, job_dir, opts) do
    Mcp.write_claude_config(job_dir, Keyword.get(opts, :mcp))
    :ok
  end

  # **`DISABLE_AUTOUPDATER` belongs to the driver, not to the machine's environment.** Claude Code
  # is installed to a writable path the worker owns and updated once per boot by a unit of its own
  # (`docs/design/worker-tier.md` § Updating a worker); nixpkgs' wrapper used to force this
  # variable on, and dropping the wrapper dropped it. Without it every job's Claude Code has a
  # live auto-updater and a `HOME` of its own, so a job can fetch its own build into that `HOME`
  # and run a version other than the one the worker probed and the operator sees on the row.
  #
  # Setting it on `forge-worker.service` does **not** reach a job and an earlier attempt's claim
  # that it did was wrong: `ForgeWorker.Job.Exec` composes a job's environment from an allowlist
  # and `env -i`, so nothing of the worker's own environment arrives unless it is named there. It
  # is set here because this is the module that knows the name means anything, and because every
  # route to a harness process — a workflow job and a conversation alike — comes through
  # `command/3`. `ForgeCore.Secret` reserves the name, so a project secret cannot set it back.

  # **`CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG` is set on every process that may resume a session**, which
  # is every process: Claude Code 2.1.341 stops a session another account wrote with a dialog that
  # headless mode cannot answer, and a return, a compaction, Extend, a swap in place and a
  # conversation's reopen all land on whichever credential the project's pool picks. The variable is
  # the CLI's own for exactly that stop; a CLI too old to know it ignores it, where
  # `--allow-account-switch` would fail one as an unknown option. The stop did not reproduce with two
  # dummy API keys on 2.1.348, so the variable is set on the changelog's word
  # (`docs/design/claude-code-events.md` § Compaction and the size a run reports, and § Environment
  # and credentials). `ForgeCore.Secret` reserves the name (the `CLAUDE_` prefix), so a project secret cannot unset it.

  # A conversation has no turn ceiling — it ends when a person stops talking. **Neither mode is
  # given a money ceiling**: forge counts weighted tokens as the stream arrives and stops the
  # process itself (`ForgeWorker.Job.Meter`; `docs/design/claude-code-events.md` § Usage, counted
  # during the run). `--replay-user-messages` makes the harness echo each message, which `ForgeWorker.Job.Conversation`
  # now drops: the echo comes with a turn's first complete block, and for a message sent while a tool
  # runs before that turn's result, so it says nothing reliable about when a message was taken, and
  # the worker says delivery itself, when it writes (`docs/design/conversations.md` § Turns).
  defp mode_args(%Spec{} = spec, opts) do
    case Keyword.get(opts, :mode, :prompt) do
      :streaming ->
        ["--input-format", "stream-json", "--replay-user-messages"]

      :prompt ->
        ["--max-turns", Integer.to_string(spec.budget.turns)]
    end
  end

  defp model_args(opts), do: flag_args(opts, :model, "--model")

  # Passed through unexamined: which levels are current is the CLI's business rather than this
  # driver's (`docs/design/workflow-grammar-v1.md` § Effort). `@efforts` is what the platform
  # offers a person, an offer and not a check, so a level it does not list still reaches the CLI,
  # which fails the run with its own message if it does not know it. Nothing resolved is no flag
  # at all, leaving the harness its own default.
  defp effort_args(opts), do: flag_args(opts, :effort, "--effort")

  # Nil and the empty string are both "nobody resolved one", and the empty string is the one that
  # has to be said: a node's `FORGE_CLAUDE_EFFORT` can be present and empty, and this is the last
  # place that can refuse it before it becomes `--effort ''` on a command line and fails the run.
  # Unexamined otherwise — the value is one argv slot and never a shell word, so a level the
  # harness rejects fails in the harness's own words.
  #
  # The guard also drops a value that is not a string at all, where the older `case` would have
  # put it in argv. **That half is an equivalent mutant and must not have a test written for it**:
  # `put_model/2` and `put_effort/2` admit only binaries, and `runtime.exs` yields a string or
  # nil, so no caller can reach this clause with anything else.
  defp flag_args(opts, key, flag) do
    case Keyword.get(opts, key) do
      value when is_binary(value) and value != "" -> [flag, value]
      _unset_or_empty -> []
    end
  end

  # A fork begins with the session's conversation under a new id, leaving the old one as it was:
  # a new attempt resuming its predecessor's, or a reopened conversation, whose turns are
  # numbered from one again (`docs/design/claude-code-events.md` § Resume).
  defp resume_args(opts) do
    case {Keyword.get(opts, :resume_session), Keyword.get(opts, :fork_session, false)} do
      {nil, _fork} -> []
      {session_id, true} -> ["--resume", session_id, "--fork-session"]
      {session_id, false} -> ["--resume", session_id]
    end
  end

  # The variables that choose which service Claude Code talks to and as whom, other than the two
  # credentials below, and that a job's own must never be given by the machine. On Linux a job starts
  # from an empty environment, so none of them is there; on Windows it inherits the logged-in user's,
  # and a user-level `ANTHROPIC_BASE_URL` or `CLAUDE_CODE_USE_BEDROCK` would send the job's work, with
  # its credential, somewhere the platform never named. `false` is *absent*: the runner drops it on
  # Linux and `Proc.Windows` unsets it (`docs/design/worker-windows.md` § The profile, and what a job
  # is given).
  @not_inherited ~w(ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS
                    ANTHROPIC_BEDROCK_BASE_URL ANTHROPIC_VERTEX_BASE_URL AWS_BEARER_TOKEN_BEDROCK
                    CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY)

  # Exactly one credential reaches the process, as a secret the runner forwards through the
  # environment only; the other variable, and every other route to a service, is explicitly absent.
  defp credential_env({:api_key, value}),
    do: [{"ANTHROPIC_API_KEY", {:secret, value}}, {"CLAUDE_CODE_OAUTH_TOKEN", false}] ++ absent()

  defp credential_env({:oauth, value}),
    do: [{"CLAUDE_CODE_OAUTH_TOKEN", {:secret, value}}, {"ANTHROPIC_API_KEY", false}] ++ absent()

  defp credential_env(nil),
    do: [{"ANTHROPIC_API_KEY", false}, {"CLAUDE_CODE_OAUTH_TOKEN", false}] ++ absent()

  defp absent, do: Enum.map(@not_inherited, &{&1, false})

  defp resolve(fun) when is_function(fun, 0), do: fun.()
  defp resolve(credential), do: credential

  # -- the probe ------------------------------------------------------------------------------

  @probe_timeout_ms 10_000

  # Documented in `claude --help` as the aliases `--model` takes, and nowhere machine-readable.
  # Declared rather than discovered: the driver knowing its own CLI's four shorthands is a
  # different kind of claim from a model list, which is an account's and is asked of the provider
  # by the platform when a credential is saved (`docs/design/credentials.md` § Checked on save).
  @aliases ~w(opus sonnet haiku fable)

  # Documented in `claude --help` under `--effort`, weakest first, and likewise declared rather
  # than discovered. The order is the one a dropdown shows.
  @efforts ~w(low medium high xhigh max)

  @impl true
  def driver, do: "claude_code"

  # **No request, and so nothing that fails on a network blip.** The probe used to ask
  # `GET /v1/models` with the machine's own token to learn the models and whether the login
  # worked; a machine holds no token now, and both questions moved to where the tokens are. Its
  # version is also what a carried session is checked against before it is put back
  # (`ForgeWorker.Job.Session`).
  @impl true
  def probe(opts) do
    %{
      driver: driver(),
      name: "Claude Code",
      # `:claude_version` says what `claude --version` would, so that a test of the offer starts
      # nothing to ask; a machine's own options never carry it.
      version:
        Keyword.get_lazy(opts, :claude_version, fn ->
          version(Keyword.get(opts, :executable, "claude"))
        end),
      aliases: @aliases,
      efforts: @efforts
    }
  end

  # `claude --version` prints "2.1.220 (Claude Code)". Only the version is kept; the name is
  # this module's to say. A binary that is missing or will not run is `nil`, not a crash — the
  # probe's contract is that it always answers.
  defp version(executable) do
    # The rescue is inside the task and not around it: `Task.async` links, so a binary that is
    # not there raises in the task and takes the caller with it however well the caller guards.
    task =
      Task.async(fn ->
        try do
          System.cmd(executable, ["--version"], stderr_to_stdout: true)
        rescue
          _error -> :failed
        catch
          _kind, _reason -> :failed
        end
      end)

    case Task.yield(task, @probe_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} -> output |> String.split(" ", parts: 2) |> hd() |> String.trim()
      _other -> nil
    end
  end

  @impl true
  def encode_message(text) when is_binary(text) do
    [
      Jason.encode!(%{
        "type" => "user",
        "message" => %{"role" => "user", "content" => [%{"type" => "text", "text" => text}]}
      }),
      "\n"
    ]
  end

  @impl true
  def encode_interrupt(request_id) when is_binary(request_id) do
    [
      Jason.encode!(%{
        "type" => "control_request",
        "request_id" => request_id,
        "request" => %{"subtype" => "interrupt"}
      }),
      "\n"
    ]
  end

  @impl true
  def parse_line(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, %{"type" => _} = message} -> normalise(message)
      {:ok, _other} -> [event("malformed", %{raw: line, reason: "no type field"})]
      {:error, _} -> [event("malformed", %{raw: line, reason: "not JSON"})]
    end
  end

  defp normalise(%{"type" => "system", "subtype" => "init"} = m) do
    [
      event("started", %{
        session_id: m["session_id"],
        model: m["model"],
        # What wrote the session file this run leaves, recorded beside it so a later resume is
        # restored only onto the same CLI (`docs/design/claude-code-events.md` § Resume).
        version: m["claude_code_version"],
        tools: m["tools"] || [],
        raw: m
      })
    ]
  end

  defp normalise(%{"type" => "system", "subtype" => "api_retry"} = m) do
    [
      event("retry", %{
        attempt: m["attempt"],
        max_retries: m["max_retries"],
        error: m["error"],
        raw: m
      })
    ]
  end

  # A running counter the harness ticks, one message per tick: 38% of every event the platform
  # kept, drawn only behind the notices count, and the transcript file still holds every one. Not
  # an event (`docs/design/storage.md` § Retention and archiving); the platform refuses one from a worker that
  # still sends it.
  defp normalise(%{"type" => "system", "subtype" => "thinking_tokens"}), do: []

  # What a compaction did, in the harness's own figures: the context before and after
  # (`compact_metadata`, measured on 2.1.348, `docs/measurements.md` § Compaction and account
  # switch). A boundary without them still says that it happened, with nil sizes.
  defp normalise(%{"type" => "system", "subtype" => "compact_boundary"} = m) do
    meta = m["compact_metadata"] || %{}

    [
      event("compacted", %{
        trigger: meta["trigger"],
        pre_tokens: count(meta["pre_tokens"]),
        post_tokens: count(meta["post_tokens"]),
        raw: m
      })
    ]
  end

  defp normalise(%{"type" => "system"} = m),
    do: [event("notice", %{subtype: m["subtype"], raw: m})]

  # Undocumented, emitted in practice, and the provider's own report of the account's window
  # (`docs/design/capacity.md` § What the provider reports). `claude-code-events.md` listed this
  # mapping while the message was still falling through to `unknown` below; the platform's pick
  # reads it now to pass over a limited credential (`docs/design/credentials.md` § Rate limits are
  # per credential). `utilization` arrives only once the warning threshold is crossed, and is `nil`
  # rather than zero until then.
  #
  # `windows` is `unifiedWindows`, which newer releases add: each window's utilization and reset.
  # It does not always name every window (a report naming `five_hour` and `seven_day` was followed
  # on one credential by a newer one whose `unifiedWindows` held only `five_hour`), so it is
  # mapped when present and `nil` otherwise, and nothing decides on it — it carries no status.
  # The platform reads a window from the newest report that names it, not from the newest report.
  defp normalise(%{"type" => "rate_limit_event", "rate_limit_info" => %{} = info} = m) do
    [
      event("rate_limit", %{
        status: info["status"],
        resets_at: info["resetsAt"],
        rate_limit_type: info["rateLimitType"],
        utilization: info["utilization"],
        is_using_overage: info["isUsingOverage"],
        windows: windows(info["unifiedWindows"]),
        raw: m
      })
    ]
  end

  defp normalise(%{"type" => "assistant"} = m) do
    parent = m["parent_tool_use_id"]

    blocks =
      m
      |> content_blocks()
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} ->
          [event("text", %{text: text, parent_tool_use_id: parent})]

        %{"type" => "tool_use"} = block ->
          [
            event("tool_use", %{
              id: block["id"],
              name: block["name"],
              input: block["input"],
              parent_tool_use_id: parent
            })
          ]

        _other ->
          []
      end)

    usage_events(m, parent) ++ blocks
  end

  # What a compaction writes into the session — the summary it carries on with, and the
  # `/compact` command's own echo — is the harness's and not a thing anyone said: a `delivered` event
  # would keep the whole summary in the event log for good. The transcript file still holds both.
  defp normalise(%{"type" => "user", "isSynthetic" => true}), do: []
  defp normalise(%{"type" => "user", "local_command_run" => %{}}), do: []

  defp normalise(%{"type" => "user"} = m) do
    parent = m["parent_tool_use_id"]

    m
    |> content_blocks()
    |> Enum.flat_map(fn
      # Under `--replay-user-messages` the harness echoes a message, late: with the turn's first
      # complete block, and for one sent while a tool runs before that turn's result (measured on
      # 2.1.330, § The harness supports this directly). The conversation drops it and says delivery
      # itself when it writes — § Turns — so this event is no longer what *delivered* is read from.
      # In prompt mode no
      # such line is ever written, so this clause is only reached by a conversation.
      %{"type" => "text", "text" => text} ->
        [event("delivered", %{text: text, parent_tool_use_id: parent})]

      %{"type" => "tool_result"} = block ->
        content = tool_result_content(block["content"])

        [
          event("tool_result", %{
            tool_use_id: block["tool_use_id"],
            is_error: block["is_error"] == true,
            bytes: byte_size(content),
            excerpt: excerpt(content),
            parent_tool_use_id: parent
          })
        ]

      _other ->
        []
    end)
  end

  defp normalise(%{"type" => "stream_event"}), do: []

  # The acknowledgement of an interrupt. `request_id` correlates it with the request that asked,
  # which is the only way to tell an interrupt that landed from one that arrived after the turn
  # had already ended.
  defp normalise(%{"type" => "control_response"} = m) do
    response = m["response"] || %{}

    [
      event("control", %{
        request_id: response["request_id"],
        subtype: response["subtype"],
        raw: m
      })
    ]
  end

  # A result settles the process's usage: what it used since its previous result, from the
  # result's own `model_usage_since_last_result` (every model, subagents and internal calls
  # included, counted from zero in a resumed process, unlike `modelUsage`, which carries the session's),
  # **settled per model**: a map of the model's name to its tokens (`ForgeCore.Usage.by_model/1`).
  # Emitted ahead of `finished`, which a conversation reads the meter at. **A compaction's result is
  # one of them**: its `usage` is all zeros, because no assistant message was written, and what the
  # summarising call used is in that field, so it is settled like any other and counted as the
  # attempt's own (`docs/design/capacity.md`). A settlement carries no call, so it is never the
  # session's context (`ForgeWorker.Job.Meter`).
  defp normalise(%{"type" => "result"} = m) do
    settled =
      case ForgeCore.Usage.by_model(m["model_usage_since_last_result"]) do
        nil -> []
        by_model -> [event("usage", %{settled: by_model})]
      end

    settled ++
      [
        event("finished", %{
          subtype: m["subtype"],
          is_error: m["is_error"] == true,
          num_turns: m["num_turns"],
          duration_ms: m["duration_ms"],
          total_cost_usd: m["total_cost_usd"],
          claude_usage: m["usage"],
          result: m["result"],
          session_id: m["session_id"],
          raw: m
        })
      ]
  end

  defp normalise(m), do: [event("unknown", %{type: m["type"], raw: m})]

  # One `usage` event per `assistant` line that carries a call's usage, ahead of the line's
  # content. The line says which call it belongs to (`message.id`); the same call repeats across
  # lines, and `ForgeWorker.Job.Meter` counts it once. **Its `output_tokens` is the placeholder of
  # the call's start, on every line**: the real figure is in the result (above). `ForgeCore.Usage`
  # kinds: `input_tokens` is fresh input, the two cache fields are the cache's write and read.
  defp usage_events(m, parent) do
    case m["message"] do
      %{"id" => id, "usage" => %{} = usage} when is_binary(id) ->
        [
          event("usage", %{
            message_id: id,
            # The model of the call, as the line names it: the meter weighs each model by its class.
            model: if(is_binary(m["message"]["model"]), do: m["message"]["model"]),
            parent_tool_use_id: parent,
            tokens: %{
              input: whole(usage["input_tokens"]),
              cache_write: whole(usage["cache_creation_input_tokens"]),
              cache_read: whole(usage["cache_read_input_tokens"]),
              output: whole(usage["output_tokens"])
            }
          })
        ]

      _ ->
        []
    end
  end

  defp whole(n) when is_integer(n) and n >= 0, do: n
  defp whole(_), do: 0

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: nil

  # Truncates on a character boundary so the excerpt stays valid UTF-8 for JSON.
  defp excerpt(content) when byte_size(content) <= @excerpt_bytes, do: content

  defp excerpt(content) do
    content
    |> String.graphemes()
    |> Enum.reduce_while({0, []}, fn g, {size, acc} ->
      if size + byte_size(g) > @excerpt_bytes,
        do: {:halt, {size, acc}},
        else: {:cont, {size + byte_size(g), [g | acc]}}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.join()
  end

  defp content_blocks(%{"message" => %{"content" => blocks}}) when is_list(blocks), do: blocks

  defp content_blocks(%{"message" => %{"content" => text}}) when is_binary(text),
    do: [%{"type" => "text", "text" => text}]

  defp content_blocks(_), do: []

  defp tool_result_content(content) when is_binary(content), do: content

  defp tool_result_content(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} -> text
      other -> Jason.encode!(other)
    end)
  end

  defp tool_result_content(nil), do: ""
  defp tool_result_content(other), do: Jason.encode!(other)

  defp windows(%{} = windows) do
    for {type, %{} = window} <- windows, into: %{} do
      {type, %{utilization: window["utilization"], resets_at: window["resetsAt"]}}
    end
  end

  defp windows(_absent), do: nil

  defp event(type, payload), do: %{type: type, payload: payload}
end
