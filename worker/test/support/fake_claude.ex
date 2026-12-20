defmodule ForgeWorker.FakeClaude do
  @moduledoc """
  The Elixir twin of `test/support/fake_claude.sh`, the stand-in for `claude -p --output-format
  stream-json` (`ForgeWorker.StandIn`): the scenarios a test of the runner needs without starting a
  process. **The two say the same thing**, and `ForgeWorker.HarnessStandInParityTest` holds them to
  it: every scenario named in `@parity` is run through the runner on the script and on this, and
  what the runner made of each is compared.

  Not ported, and refused at start (`unsupported/2`) so that such a test stays end to end: whatever
  runs `git` (`FAKE_COMMIT`, `moves_branch`, `conflicted_merge`, `pushes_then_invokes`, a chat
  message that says `MERGE`) and what reads `/proc` or a process group (`exits_unread`). A scenario
  that sleeps (`long_stderr`'s and `runaway`'s `sleep`) waits for a signal instead of for time.
  """

  @behaviour ForgeWorker.StandIn

  import ForgeWorker.StandIn

  # The scenarios the parity test runs on the script and on this, which end by themselves and need
  # nothing of the machine: what the runner makes of each must be the same.
  @parity ~w(success plan_invalid blocking max_turns max_budget unauthenticated rate_limited
             leaks_secret crash proposes undeclared invalid_document noeol invokes invokes_badly
             no_start leaves_dirty fixes_when_resumed invokes_over_budget invokes_with_shots
             invokes_is_error invokes_error_subtype reads_logs shots session dirties_then_fails limited_until_swapped
             compacts compact_fails compact_limited compact_no_boundary compact_error_subtype
             compact_is_error)

  @doc "The scenarios `ForgeWorker.HarnessStandInParityTest` holds to the script."
  @spec parity() :: [String.t()]
  def parity, do: @parity

  # The scenarios a swap of credentials starts more than one process of, in one job directory: each
  # process's argv, stdin and credentials are kept as `fake-run-<n>.*`, in the order they began.
  @numbered ~w(limited_until_swapped chat_limited compacts compact_fails compact_limited
                 compact_no_boundary compact_error_subtype compact_is_error)

  @git_scenarios ~w(moves_branch conflicted_merge pushes_then_invokes exits_unread)

  # Every scenario this module has a clause for, read from its own source so that the list cannot
  # say what the code does not (a scenario renamed here leaves this list, and the parity test finds
  # it missing from the script's), plus the ones it refuses at start.
  @external_resource __ENV__.file
  @scenarios Regex.scan(~r/defp (?:scenario|before)\("(\w+)"/, File.read!(__ENV__.file))
             |> Enum.map(&List.last/1)
             |> Kernel.++(@git_scenarios)
             |> Enum.uniq()
             |> Enum.sort()

  @doc "Every scenario this twin implements or refuses, by name."
  @spec scenarios() :: [String.t()]
  def scenarios, do: @scenarios

  @doc "The scenarios `unsupported/2` refuses, because they run `git` or read `/proc`."
  @spec git_scenarios() :: [String.t()]
  def git_scenarios, do: @git_scenarios

  @impl ForgeWorker.StandIn
  def unsupported(env, _args) do
    cond do
      env["FAKE_COMMIT"] not in [nil, ""] ->
        "an agent that commits with `git`"

      env["FAKE_SCENARIO"] in @git_scenarios ->
        "the scenario `#{env["FAKE_SCENARIO"]}`, which runs `git`"

      true ->
        nil
    end
  end

  @impl ForgeWorker.StandIn
  def run do
    if List.first(args()) == "--version" do
      emit("9.9.9 (Fake Claude)")
      exit_with(0)
    end

    job = env("FORGE_JOB")
    scenario = env("FAKE_SCENARIO", "success")

    prompt =
      if scenario in ["chat", "chat_limited"] do
        nil
      else
        # `$(cat)` in the script drops the newlines at the end, and the twin must say the same.
        prompt = String.trim_trailing(read_all(), "\n")
        File.write!(Path.join(job, "fake-prompt.txt"), prompt)
        prompt
      end

    if scenario in @numbered, do: record_run(job, prompt)

    File.write!(Path.join(job, "fake-args.txt"), "args: #{Enum.join(args(), " ")}\n")

    File.write!(
      Path.join(job, "fake-env.txt"),
      "ANTHROPIC_API_KEY=#{env("ANTHROPIC_API_KEY", "unset")}\n" <>
        "CLAUDE_CODE_OAUTH_TOKEN=#{env("CLAUDE_CODE_OAUTH_TOKEN", "unset")}\n"
    )

    File.write!(Path.join(job, "fake-env-all.txt"), env_all())
    err("some diagnostics on stderr\n")

    before(scenario, job)
    work(scenario, job, prompt)
  end

  defp record_run(job, prompt) do
    n = length(Path.wildcard(Path.join(job, "fake-run-*.args"))) + 1
    Process.put(:fake_run_n, n)
    File.write!(Path.join(job, "fake-run-#{n}.args"), Enum.join(args(), " ") <> "\n")
    if prompt != nil, do: File.write!(Path.join(job, "fake-run-#{n}.prompt"), prompt)

    File.write!(
      Path.join(job, "fake-run-#{n}.env"),
      "ANTHROPIC_API_KEY=#{env("ANTHROPIC_API_KEY", "unset")}\n" <>
        "CLAUDE_CODE_OAUTH_TOKEN=#{env("CLAUDE_CODE_OAUTH_TOKEN", "unset")}\n"
    )

    # With `FAKE_AUTH` the first process leaves that login in `$HOME/.codex/auth.json`, as Codex does
    # when it refreshes one, and the ones after it find none: a swap to a credential with no login.
    if env("FAKE_AUTH") not in [nil, ""] do
      path = Path.join([env("HOME"), ".codex", "auth.json"])

      if n == 1 do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, env("FAKE_AUTH"))
      else
        File.rm(path)
      end
    end
  end

  # This process's own number, as the script's `$run_n` is: what the directory holds now counts the
  # processes begun since, which would make an older one that outlives its replacement a new one.
  defp run_n(_job), do: Process.get(:fake_run_n)

  # Whether this process is one the account's limit stops: the first `FAKE_LIMITED_RUNS` are.
  # `FAKE_LIMITED_AFTER` processes go on before the limit begins.
  defp limited?(job) do
    after_n = String.to_integer(env("FAKE_LIMITED_AFTER", "0"))
    n = run_n(job)
    n > after_n and n <= after_n + String.to_integer(env("FAKE_LIMITED_RUNS", "1"))
  end

  # `env | sort`: what the program was given, a line each, in the order `sort` puts them.
  defp env_all do
    env_map()
    |> Enum.map(fn {name, value} -> "#{name}=#{value}\n" end)
    |> Enum.sort()
    |> Enum.join()
  end

  defp doc(job), do: Path.join([job, "out", env("FAKE_DOC", "plan.md")])

  # -- what some scenarios do before there is anything to say ------------------------------

  defp before("no_start", _job), do: exit_with(1)

  defp before("long_stderr", _job) do
    for i <- 1..400, do: err("early line #{i} of a long nix develop\n")
    err("the last thing it said\n")
    hold()
  end

  defp before("hangs_when_resumed", _job) do
    if arg?("--resume") do
      if env("FAKE_SILENT_RESUME") in [nil, ""] do
        emit(
          ~s({"type":"system","subtype":"init","session_id":"sess-43","model":"fake-model","tools":[]})
        )
      end

      hold()
    end
  end

  defp before("never_starts", _job) do
    err("copying path '/nix/store/abc-android-sdk' from 'https://cache.nixos.org'...\n")
    hold()
  end

  defp before("session", job) do
    session = open_session()
    word = env("FAKE_WORD", "PELICAN")

    remembered =
      cond do
        session.resume == "" ->
          File.write!(
            Path.join(session.here, "#{session.sid}.jsonl"),
            ~s({"type":"user","sessionId":"#{session.sid}","parentUuid":null,"uuid":"u1","message":{"content":"remember #{word}"}}\n)
          )

          "nothing"

        session.found == nil ->
          err("No conversation found with session ID: #{session.resume}\n")

          emit(
            ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"session_id":"#{session.resume}"})
          )

          exit_with(1)

        true ->
          remembered(session.found)
      end

    File.write!(Path.join(job, "fake-args.txt"), "args: #{Enum.join(args(), " ")}\n")

    emit(
      ~s({"type":"system","subtype":"init","session_id":"#{session.sid}","model":"fake-model","claude_code_version":"9.9.9","tools":[]})
    )

    File.write!(doc(job), "---\noutcome: done\n---\n# Plan\n\nRemembered #{remembered}.\n")
    carried = if session.found == nil, do: 0.0, else: number(carried_by(session))
    total = four(carried + 0.01)

    emit(
      ~s({"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_ms":5,"total_cost_usd":#{total},"result":"Done.","session_id":"#{session.sid}"})
    )

    write_cost_state(session, total)
    exit_with(0)
  end

  # A run told to compact (the script's `compacts|compact_fails` arm says the same): the first
  # process is given `/compact`, the second is the run's own and goes on as `success` does.
  defp before("compacts", job) do
    if File.read!(Path.join(job, "fake-prompt.txt")) == "/compact" do
      compaction()
      exit_with(0)
    end
  end

  defp before("compact_fails", job) do
    if File.read!(Path.join(job, "fake-prompt.txt")) == "/compact" do
      emit(
        ~s({"type":"system","subtype":"status","status":"compacting","session_id":"sess-compacted"})
      )

      emit(
        ~s({"type":"system","subtype":"init","session_id":"sess-compacted","model":"fake-model","claude_code_version":"9.9.9","tools":[]})
      )

      emit(
        ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"compaction refused","session_id":"sess-compacted"})
      )

      exit_with(1)
    end
  end

  # The account's limit stops the compaction itself (the script's `compact_limited` arm).
  defp before("compact_limited", job) do
    if File.read!(Path.join(job, "fake-prompt.txt")) == "/compact" do
      emit(
        ~s({"type":"system","subtype":"status","status":"compacting","session_id":"sess-compacted"})
      )

      emit(
        ~s({"type":"system","subtype":"init","session_id":"sess-compacted","model":"fake-model","claude_code_version":"9.9.9","tools":[]})
      )

      emit(
        ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-compacted"})
      )

      emit(
        ~s({"type":"result","subtype":"success","is_error":true,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"You have hit your session limit","session_id":"sess-compacted"})
      )

      exit_with(1)
    end
  end

  # A compaction that ends oddly (the script's `compact_no_boundary`, `compact_error_subtype` and
  # `compact_is_error` arms): no boundary at all, or one and a result that is not a success.
  defp before("compact_no_boundary", job) do
    if File.read!(Path.join(job, "fake-prompt.txt")) == "/compact" do
      emit(
        ~s({"type":"system","subtype":"status","status":"compacting","session_id":"sess-compacted"})
      )

      emit(
        ~s({"type":"system","subtype":"init","session_id":"sess-compacted","model":"fake-model","claude_code_version":"9.9.9","tools":[]})
      )

      emit(
        ~s({"type":"result","subtype":"success","is_error":false,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"","local_command":"compact","session_id":"sess-compacted"})
      )

      exit_with(0)
    end
  end

  defp before("compact_error_subtype", job),
    do: compaction_ending(job, "error_during_execution", false)

  defp before("compact_is_error", job), do: compaction_ending(job, "success", true)

  defp before("chat", job), do: chat(job)
  defp before("chat_limited", job), do: chat(job)
  defp before(_scenario, _job), do: :ok

  defp compaction_ending(job, subtype, is_error) do
    if File.read!(Path.join(job, "fake-prompt.txt")) == "/compact" do
      compaction(subtype, is_error)
      exit_with(0)
    end
  end

  defp compaction(subtype \\ "success", is_error \\ false) do
    emit(
      ~s({"type":"system","subtype":"status","status":"compacting","session_id":"sess-compacted"})
    )

    emit(
      ~s({"type":"system","subtype":"init","session_id":"sess-compacted","model":"fake-model","claude_code_version":"9.9.9","tools":[]})
    )

    emit(
      ~s({"type":"system","subtype":"compact_boundary","session_id":"sess-compacted","compact_metadata":{"trigger":"manual","pre_tokens":412000,"post_tokens":31000}})
    )

    emit(
      ~s({"type":"user","message":{"role":"user","content":"This session is being continued from a previous conversation."},"session_id":"sess-compacted","isSynthetic":true})
    )

    emit(
      ~s({"type":"user","message":{"role":"user","content":"<local-command-stdout>Compacted </local-command-stdout>"},"session_id":"sess-compacted","isReplay":true,"local_command_run":{"command":"compact","args":""}})
    )

    emit(
      ~s({"type":"result","subtype":"#{subtype}","is_error":#{is_error},"num_turns":0,"duration_ms":1,"total_cost_usd":0.5,"usage":{"input_tokens":0,"output_tokens":0},"result":"","local_command":"compact","session_id":"sess-compacted","model_usage_since_last_result":{"fake-model":{"inputTokens":400000,"outputTokens":3000,"cacheReadInputTokens":0,"cacheCreationInputTokens":0}}})
    )
  end

  # The session a run resumes, kept as Claude Code keeps one: under
  # `$HOME/.claude/projects/<cwd, each character not a letter or digit a dash>/<id>.jsonl`, found on
  # `--resume` under any project directory, and forked under a new id.
  defp open_session do
    args = args()
    resume = value_after(args, "--resume") || ""
    projects = Path.join([env("HOME"), ".claude", "projects"])
    here = Path.join(projects, String.replace(cwd(), ~r/[^A-Za-z0-9]/, "-"))
    File.mkdir_p!(here)

    found =
      if resume == "",
        do: nil,
        else:
          Enum.find(Path.wildcard(Path.join([projects, "*", "#{resume}.jsonl"])), &File.exists?/1)

    sid =
      cond do
        found == nil -> "sess-42"
        "--fork-session" in args -> resume <> "-fork"
        true -> resume
      end

    if found != nil and found != Path.join(here, "#{sid}.jsonl"),
      do: File.cp!(found, Path.join(here, "#{sid}.jsonl"))

    %{resume: resume, here: here, found: found, sid: sid}
  end

  # What a resume carries (`docs/measurements.md` § Session resume): the `totalCostUSD` of the last
  # `cost-state` in the restored file that names the resumed session, or "0".
  defp carried_by(session) do
    session.found
    |> File.read!()
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ ~s("type":"cost-state") and &1 =~ ~s("sessionId":"#{session.resume}")))
    |> List.last("")
    |> last_match(~r/.*"totalCostUSD":([0-9.]*)/)
    |> case do
      "" -> "0"
      total -> total
    end
  end

  # What a process writes at its end: its session's running total.
  defp write_cost_state(session, total) do
    File.write!(
      Path.join(session.here, "#{session.sid}.jsonl"),
      ~s({"type":"cost-state","sessionId":"#{session.sid}","totalCostUSD":#{total}}\n),
      [:append]
    )
  end

  defp value_after(args, flag) do
    case Enum.drop_while(args, &(&1 != flag)) do
      [_, value | _] -> value
      _ -> nil
    end
  end

  defp remembered(file) do
    case Regex.run(
           ~r/.*remember ([A-Z]*)/,
           File.read!(file) |> String.split("\n") |> List.first()
         ) do
      [_, word] -> word
      _ -> ""
    end
  end

  # -- a conversation -------------------------------------------------------------------------

  defp chat(job) do
    session = open_session()

    cost =
      if session.resume == "" do
        "0"
      else
        if session.found == nil do
          err("No conversation found with session ID: #{session.resume}\n")
          exit_with(1)
        end

        File.write!(Path.join(job, "fake-remembered.txt"), remembered(session.found) <> "\n")
        # The running total starts from what the restored file carries, as the real one's does.
        carried_by(session)
      end

    chat_loop(job, session, %{turns: 0, cost: cost, calls: 0})
  end

  defp chat_loop(job, session, st) do
    case read_line() do
      :eof ->
        # Stdin closed: the one moment the real process writes its total down.
        if File.exists?(Path.join(session.here, "#{session.sid}.jsonl")),
          do: write_cost_state(session, st.cost)

        exit_with(0)

      {:ok, line} ->
        chat_loop(job, session, message(job, session, st, line))
    end
  end

  defp message(job, session, st, line) do
    if line =~ ~s("control_request") do
      id = last_match(line, ~r/.*"request_id":"([^"]*)"/)

      emit(
        ~s({"type":"control_response","response":{"subtype":"success","request_id":"#{id}","response":{"still_queued":[]}}})
      )

      emit(error_result(st.cost, session.sid))
      %{st | turns: st.turns + 1}
    else
      turn(job, session, %{st | turns: st.turns + 1}, line)
    end
  end

  defp error_result(cost, sid),
    do:
      ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":1,"duration_ms":20,"total_cost_usd":#{cost},"result":null,"session_id":"#{sid}"})

  defp turn(job, session, st, line) do
    text = last_match(line, ~r/.*"text":"([^"]*)"/)
    sid = session.sid
    File.write!(Path.join(job, "fake-messages.txt"), text <> "\n", [:append])
    File.write!(Path.join(job, "fake-lines.jsonl"), line <> "\n", [:append])

    emit(
      ~s({"type":"system","subtype":"init","session_id":"#{sid}","model":"fake-model","claude_code_version":"9.9.9","tools":["Read"]})
    )

    File.write!(
      Path.join(session.here, "#{sid}.jsonl"),
      ~s({"type":"user","sessionId":"#{sid}","parentUuid":null,"uuid":"u#{st.turns}","message":{"content":"remember #{env("FAKE_WORD", "PELICAN")}"}}\n),
      [:append]
    )

    emit(
      ~s({"type":"user","message":{"role":"user","content":[{"type":"text","text":"#{json_escape(text)}"}]}})
    )

    if env("FAKE_SCENARIO") == "chat_limited" do
      File.write!(Path.join(job, "fake-run-#{run_n(job)}.messages"), text <> "\n", [:append])
    end

    if env("FAKE_SCENARIO") == "chat_limited" and limited?(job) do
      limit(session, st)
    else
      after_echo(job, session, st, text)
    end
  end

  # A process the account's limit stops: it says it was refused and ends the turn in error. What it
  # spent is written down first, as a process that ends does. With `FAKE_LIMIT_EXITS` it is gone, as
  # a harness that gives up is; otherwise it waits for the next message like one that stays up. With
  # `FAKE_LIMIT_OK` the turn still ends well while the report blocks, so nothing stopped it.
  defp limit(session, st) do
    cost = four(number(st.cost) + 0.01)
    sid = session.sid

    emit(
      ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"#{sid}"})
    )

    emit(
      ~s({"type":"result","subtype":"success","is_error":#{env("FAKE_LIMIT_OK") in [nil, ""]},"num_turns":1,"duration_ms":9,"total_cost_usd":#{cost},"result":"You have hit your session limit","session_id":"#{sid}"})
    )

    write_cost_state(session, cost)
    if env("FAKE_LIMIT_EXITS") not in [nil, ""], do: exit_with(1)
    %{st | cost: cost}
  end

  defp after_echo(job, session, st, text) do
    sid = session.sid

    if text =~ "PREMOVE",
      do:
        File.write!(
          Path.join(job, "transition.json"),
          ~s({"to": "implementing", "comment": "cut off mid-thought"}\n)
        )

    cond do
      text =~ "ERRMOVE" ->
        File.write!(Path.join(job, "transition.json"), ~s({"to": "implementing"}\n))

        emit(
          ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":1,"duration_ms":9,"total_cost_usd":#{st.cost},"result":null,"session_id":"#{sid}"})
        )

        st

      text =~ "BUDGETMOVE" ->
        File.write!(Path.join(job, "transition.json"), ~s({"to": "implementing"}\n))

        emit(
          ~s({"type":"result","subtype":"success","is_error":true,"num_turns":1,"duration_ms":9,"total_cost_usd":#{st.cost},"result":"stopped","session_id":"#{sid}"})
        )

        st

      text =~ "SLOW" and cut?() ->
        emit(error_result(st.cost, sid))
        st

      true ->
        finish_turn(job, st, text, sid)
    end
  end

  # A turn that takes time and can be cut while it does: it waits up to `FAKE_TURN_SECONDS` for a
  # control request, which cuts it, and ends the turn as the script does when stdin ends first.
  defp cut?, do: cut?(String.to_integer(env("FAKE_TURN_SECONDS", "5")))
  defp cut?(0), do: false

  defp cut?(seconds) do
    case read_line(1_000) do
      {:ok, ctl} ->
        if ctl =~ ~s("control_request") do
          id = last_match(ctl, ~r/.*"request_id":"([^"]*)"/)

          emit(
            ~s({"type":"control_response","response":{"subtype":"success","request_id":"#{id}","response":{"still_queued":[]}}})
          )

          true
        else
          cut?(seconds - 1)
        end

      :eof ->
        false

      :timeout ->
        cut?(seconds - 1)
    end
  end

  defp finish_turn(job, st, text, sid) do
    out = Path.join(job, "out")

    if text =~ "MERGE", do: unsupported!("a chat message that runs `git merge`")

    if text =~ "WRITE",
      do: File.write!(Path.join(out, "notes.md"), "# Notes\n\nWhat the conversation found.\n")

    page(text, out)
    propose(text, out)
    move(text, job)

    calls = st.calls + 1

    emit(
      ~s({"type":"assistant","message":{"id":"c#{calls}","usage":{"input_tokens":100,"output_tokens":3},"content":[{"type":"text","text":"reply to #{json_escape(text)}"}]}})
    )

    cost = four(number(st.cost) + 0.01)

    emit(
      ~s({"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_ms":12,"total_cost_usd":#{cost},"usage":{"input_tokens":1,"output_tokens":2},"model_usage_since_last_result":{"fake-model":{"inputTokens":100,"outputTokens":40}},"modelUsage":{"fake-model":{"inputTokens":9100,"outputTokens":99999}},"result":"reply to #{json_escape(text)}","session_id":"#{sid}"})
    )

    %{st | cost: cost, calls: calls}
  end

  defp page(text, out) do
    cond do
      text =~ "PAGEEDIT" ->
        File.write!(Path.join(out, "form/app.js"), "edited();\n")

      text =~ "PAGELIB" ->
        File.write!(Path.join(out, "form/forge-page.js"), "evil();\n")

      text =~ "PAGEGONE" ->
        File.rm(Path.join(out, "form/app.js"))

      text =~ "BADPAGE" ->
        File.mkdir_p!(Path.join(out, "draft"))
        File.write!(Path.join(out, "draft/notes.txt"), "no entry\n")

      text =~ "PAGE" ->
        File.mkdir_p!(Path.join(out, "form"))
        File.write!(Path.join(out, "form/index.html"), "<p>the form</p>\n")
        File.write!(Path.join(out, "form/app.js"), "start();\n")

      true ->
        :ok
    end
  end

  defp propose(text, out) do
    if text =~ "PROPOSE" do
      File.mkdir_p!(Path.join(out, "proposals"))

      File.write!(
        Path.join(out, "proposals/score-table.md"),
        "# Extract the score table\n\nThe person asked for this to be filed.\n"
      )
    end
  end

  defp move(text, job) do
    cond do
      text =~ "BADMOVE" ->
        File.write!(Path.join(job, "transition.json"), "not a request\n")

      text =~ "MOVE" ->
        File.write!(
          Path.join(job, "transition.json"),
          ~s({"to": "implementing", "comment": "the tests were the problem"}\n)
        )

      true ->
        :ok
    end
  end

  # -- the rest: one prompt, one answer ------------------------------------------------------

  defp work(scenario, job, prompt) do
    emit(
      ~s({"type":"system","subtype":"init","session_id":"sess-42","model":"fake-model","tools":["Read","Edit"]})
    )

    emit(
      ~s({"type":"assistant","message":{"id":"m1","usage":{"input_tokens":1000,"cache_creation_input_tokens":400,"cache_read_input_tokens":5000,"output_tokens":8},"content":[{"type":"text","text":"Reading the plan."}]}})
    )

    emit(
      ~s({"type":"assistant","message":{"id":"m1","usage":{"input_tokens":1000,"cache_creation_input_tokens":400,"cache_read_input_tokens":5000,"output_tokens":8},"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"path":"plan.md"}}]}})
    )

    emit(
      ~s({"type":"assistant","parent_tool_use_id":"t0","message":{"id":"s1","usage":{"input_tokens":100,"output_tokens":3},"content":[{"type":"text","text":"A subagent looks."}]}})
    )

    emit(
      ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"contents of plan.md"}]}})
    )

    emit(~s({"type":"stream_event","event":{"type":"message_start"}}))

    total = total(job)

    result_success =
      ~s({"type":"result","subtype":"success","is_error":false,"num_turns":3,"duration_ms":1234,"total_cost_usd":#{total},"usage":{"input_tokens":10,"output_tokens":20},"model_usage_since_last_result":{"fake-model":{"inputTokens":1100,"cacheCreationInputTokens":400,"cacheReadInputTokens":5000,"outputTokens":600}},"modelUsage":{"fake-model":{"inputTokens":9100,"cacheCreationInputTokens":9400,"cacheReadInputTokens":95000,"outputTokens":99999}},"result":"Done.","session_id":"sess-42"})

    scenario(scenario, job, doc(job), prompt, result_success)
  end

  # What the harness reports as its cost: the session's running total, which a resume starts from what
  # the session had already spent. `FAKE_CARRY` is what a restored session holds when this process
  # resumes it; a round of the same job that resumes carries the total the round before it wrote
  # down; a cold run starts at 0.
  defp total(job) do
    file = Path.join(job, "fake-total.txt")

    total =
      if arg?("--resume") do
        carried = if File.exists?(file), do: File.read!(file), else: env("FAKE_CARRY", "0")
        four(number(carried) + 0.0421)
      else
        "0.0421"
      end

    File.write!(file, total)
    total
  end

  defp scenario("success", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nDo the thing.\n")
    File.write!(Path.join(cwd(), "CHANGED.md"), "edited by the agent\n")
    emit(result)
  end

  defp scenario("compacts", job, doc, prompt, result),
    do: scenario("success", job, doc, prompt, result)

  defp scenario("plan_invalid", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: plan_invalid\n---\n# Plan\n\nThe plan cannot work.\n")
    emit(result)
  end

  defp scenario("blocking", _job, doc, _prompt, result) do
    File.write!(
      doc,
      "---\noutcome: done\n---\n# Plan\n\n```question\nkey: backend\ntext: Which backend?\noptions:\n  - {label: A, detail: The first., recommended: true}\n  - {label: B, detail: The second.}\nblocking: true\n```\n"
    )

    emit(result)
  end

  defp scenario("leaves_dirty", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Report\n\nReviewed.\n")
    File.write!(Path.join(cwd(), "README.md"), "mutated by the reviewer\n", [:append])
    File.write!(Path.join(cwd(), "SCRATCH.md"), "scratch\n")
    emit(result)
  end

  defp scenario("max_turns", _job, _doc, _prompt, _result) do
    emit(
      ~s({"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":40,"duration_ms":99,"total_cost_usd":1.5,"session_id":"sess-42"})
    )

    exit_with(1)
  end

  # Three calls of 50,000 weighted tokens, and then it waits to be stopped.
  defp scenario("runaway", _job, _doc, _prompt, _result) do
    for i <- 1..3 do
      emit(
        ~s({"type":"assistant","message":{"id":"r#{i}","usage":{"output_tokens":10000},"content":[{"type":"text","text":"call #{i}"}]}})
      )
    end

    hold()
  end

  defp scenario("max_budget", _job, _doc, _prompt, _result) do
    emit(
      ~s({"type":"result","subtype":"error_max_budget_usd","is_error":true,"num_turns":7,"duration_ms":99,"total_cost_usd":30.0,"session_id":"sess-42"})
    )

    exit_with(1)
  end

  defp scenario("unauthenticated", _job, _doc, _prompt, _result) do
    emit(
      ~s({"type":"result","subtype":"success","is_error":true,"num_turns":1,"duration_ms":103,"total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0},"result":"Not logged in · Please run /login","session_id":"sess-42"})
    )

    exit_with(1)
  end

  defp scenario("rate_limited", _job, _doc, _prompt, _result) do
    emit(
      ~s({"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":4102444800,"rateLimitType":"five_hour","utilization":0.97},"session_id":"sess-42"})
    )

    emit(
      ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-42"})
    )

    emit(
      ~s({"type":"result","subtype":"success","is_error":true,"num_turns":2,"duration_ms":99,"total_cost_usd":0.2,"result":"You have hit your session limit","session_id":"sess-42"})
    )

    exit_with(1)
  end

  # The first `FAKE_LIMITED_RUNS` processes are stopped by the account's limit, as `rate_limited` is;
  # one started after them — which is what a swap of credentials does, resuming the session — goes on
  # and finishes. What each process was given is in `fake-run-<n>.*`.
  defp scenario("limited_until_swapped", job, doc, _prompt, result) do
    if limited?(job) do
      total = File.read!(Path.join(job, "fake-total.txt"))

      # An agent that printed the login it was given (`FAKE_AUTH`) before the limit stopped it.
      if env("FAKE_AUTH") not in [nil, ""] do
        emit(
          ~s({"type":"assistant","message":{"id":"login","content":[{"type":"text","text":"the login is #{json_escape(env("FAKE_AUTH"))}"}]}})
        )
      end

      emit(
        ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-42"})
      )

      emit(
        ~s({"type":"result","subtype":"success","is_error":true,"num_turns":2,"duration_ms":99,"total_cost_usd":#{total},"model_usage_since_last_result":{"fake-model":{"inputTokens":1100,"cacheCreationInputTokens":400,"cacheReadInputTokens":5000,"outputTokens":600}},"result":"You have hit your session limit","session_id":"sess-42"})
      )

      # With `FAKE_LINGER` it waits to be stopped after its result: an operator's cancel arrives in
      # that window, before the process has ended.
      if env("FAKE_LINGER") not in [nil, ""], do: sleep(30_000)
      exit_with(1)
    end

    # With `FAKE_INVALID_DOC` the processes that go on write a document that does not parse.
    if env("FAKE_INVALID_DOC") in [nil, ""],
      do: File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nDone on the next credential.\n"),
      else: File.write!(doc, "---\noutcome: done\n")

    # It says what it was given, as an agent that prints its environment would.
    emit(
      ~s({"type":"assistant","message":{"id":"says","content":[{"type":"text","text":"the key is #{json_escape(env("ANTHROPIC_API_KEY", ""))}"}]}})
    )

    emit(result)
  end

  defp scenario("leaks_secret", _job, doc, _prompt, result) do
    key = env("STRIPE_TEST_KEY", "")
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nThe key is #{key}.\n")

    emit(
      ~s({"type":"assistant","message":{"content":[{"type":"text","text":"the key is #{json_escape(key)}"}]}})
    )

    emit(result)
  end

  defp scenario("crash", _job, _doc, _prompt, _result) do
    emit("this is not json")
    emit(~s({"type":"weird_thing","x":1}))
    exit_with(1)
  end

  defp scenario("proposes", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nDo the thing.\n")
    out = Path.join(job, "out")
    File.mkdir_p!(Path.join(out, "proposals"))

    File.write!(
      Path.join(out, "proposals/score-table.md"),
      "# Extract the score table\n\nThe plan assumes a module that is not there.\n"
    )

    File.write!(
      Path.join(out, "proposals/half.md"),
      "no heading, so this one cannot be read\n"
    )

    backlog = Path.join([job, "tickets", "index.md"])

    File.write!(
      Path.join(job, "fake-backlog.txt"),
      if(File.exists?(backlog), do: File.read!(backlog), else: "")
    )

    emit(result)
  end

  defp scenario("undeclared", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n")
    File.write!(Path.join([job, "out", "notes.md"]), "scratch")
    emit(result)
  end

  defp scenario("invalid_document", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n")
    emit(result)
  end

  defp scenario("fixes_when_resumed", job, doc, prompt, result) do
    n = length(Path.wildcard(Path.join(job, "fake-prompt-*.txt")))
    File.write!(Path.join(job, "fake-prompt-#{n + 1}.txt"), prompt)

    text =
      if arg?("--resume"),
        do: ~s("Split by region, e.g. Lesson 1: open strings?"),
        else: "Split by region, e.g. Lesson 1: open strings?"

    File.write!(
      doc,
      "---\noutcome: done\n---\n# Plan\n\n```question\nkey: split\ntext: #{text}\noptions:\n  - {label: By region, detail: One lesson per region.}\n  - {label: By string, detail: One lesson per string.}\nblocking: true\n```\n"
    )

    emit(result)
  end

  defp scenario("hangs_when_resumed", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n")
    emit(result)
  end

  # Its result says success, its document does not parse, and it takes a moment to exit: here it
  # waits to be stopped, which is the window an operator's cancel arrives in.
  defp scenario("result_then_linger", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n")
    emit(result)
    hold()
  end

  defp scenario("noeol", _job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n")
    out(result)
  end

  defp scenario("invokes", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nHalf done.\n")

    File.write!(
      Path.join(job, "invoke.json"),
      ~s([{"command": "build", "args": ["--release", "a b"]}, {"command": "test"}])
    )

    emit(result)
  end

  defp scenario("invokes_badly", job, _doc, _prompt, result) do
    File.write!(Path.join(job, "invoke.json"), ~s({"command": "build"}))
    emit(result)
  end

  defp scenario("invokes_over_budget", job, _doc, _prompt, _result) do
    File.write!(Path.join(job, "invoke.json"), ~s([{"command": "build"}]))

    emit(
      ~s({"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":40,"duration_ms":99,"total_cost_usd":1.5,"session_id":"sess-42"})
    )

    exit_with(1)
  end

  defp scenario("invokes_with_shots", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n")
    File.mkdir_p!(Path.join([job, "out", "shots"]))
    File.write!(Path.join([job, "out", "shots", "home.png"]), "first")
    File.write!(Path.join(job, "invoke.json"), ~s([{"command": "build"}]))
    emit(result)
  end

  defp scenario("invokes_is_error", job, _doc, _prompt, _result) do
    File.write!(Path.join(job, "invoke.json"), ~s([{"command": "build"}]))

    emit(
      ~s({"type":"result","subtype":"success","is_error":true,"num_turns":1,"duration_ms":9,"total_cost_usd":0.1,"result":"failed","session_id":"sess-42"})
    )
  end

  defp scenario("invokes_error_subtype", job, _doc, _prompt, _result) do
    File.write!(Path.join(job, "invoke.json"), ~s([{"command": "build"}]))

    emit(
      ~s({"type":"result","subtype":"error_during_execution","is_error":false,"num_turns":1,"duration_ms":9,"total_cost_usd":0.1,"session_id":"sess-42"})
    )
  end

  defp scenario("reads_logs", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n\n")

    for log <- Path.wildcard(Path.join([job, "commands", "*.log"])) |> Enum.sort(),
        do: File.write!(doc, File.read!(log), [:append])

    emit(result)
  end

  defp scenario("shots", job, doc, _prompt, result) do
    File.write!(doc, "---\noutcome: done\n---\n# Plan\n")
    shots = Path.join([job, "out", "shots"])
    File.mkdir_p!(shots)
    File.write!(Path.join(shots, "home.png"), <<0o211, "PNG", 13, 10, 0o032, 10, 0, 1>>)
    File.write!(Path.join(shots, "menu.png"), "second")
    File.write!(Path.join(shots, ".hidden"), "hidden")
    emit(result)
  end

  defp scenario("hang", _job, _doc, _prompt, _result), do: hold()

  defp scenario("dirties_then_hangs", job, _doc, _prompt, _result) do
    File.write!(Path.join(cwd(), "README.md"), "mutated by the reviewer\n", [:append])
    File.write!(Path.join(cwd(), "SCRATCH.md"), "scratch\n")
    File.write!(Path.join(job, "fake-dirtied.txt"), "yes\n")
    hold()
  end

  defp scenario("dirties_then_fails", _job, _doc, _prompt, _result) do
    File.write!(Path.join(cwd(), "README.md"), "mutated by the reviewer\n", [:append])
    File.write!(Path.join(cwd(), "SCRATCH.md"), "scratch\n")

    emit(
      ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":2,"duration_ms":9,"total_cost_usd":0.02,"session_id":"sess-42"})
    )

    exit_with(1)
  end

  # A scenario the script has no case for: it ends after the common lines, as the script does.
  defp scenario(_other, _job, _doc, _prompt, _result), do: :ok

  # -- small things ---------------------------------------------------------------------------

  # Enough of a JSON string encoder for the text these tests send.
  defp json_escape(text), do: text |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

  # `sed 's/.*"text":"\([^"]*\)".*/\1/'`: the last occurrence, and nothing when there is none.
  defp last_match(line, regex) do
    case Regex.run(regex, line) do
      [_, value] -> value
      _ -> ""
    end
  end

  defp number(text) do
    case Float.parse(to_string(text)) do
      {number, _rest} -> number
      :error -> 0.0
    end
  end

  # `printf "%.4f"`.
  defp four(number), do: :erlang.float_to_binary(number * 1.0, decimals: 4)
end
