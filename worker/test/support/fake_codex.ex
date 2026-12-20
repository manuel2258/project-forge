defmodule ForgeWorker.FakeCodex do
  @moduledoc """
  The Elixir twin of `test/support/fake_codex.sh`, the stand-in for `codex app-server`
  (`ForgeWorker.StandIn`): JSON-RPC over stdio, written to OpenAI's description and not captured from an
  installed `codex` (`docs/design/codex.md` § Not verified here). Answers `initialize`,
  `thread/start`, `thread/resume`, `turn/start` and `turn/interrupt`, one turn per `turn/start`, and
  ends when stdin does. **The two say the same thing**: `ForgeWorker.HarnessStandInParityTest` runs
  each scenario both have that ends by itself (`parity/0`) through the runner and compares what it made
  of each, and names the rest with why.

  `runaway`'s sleeps between calls are a few milliseconds here, so that a stop reaches it between
  two calls and the run is as long as it takes to be stopped.
  """

  @behaviour ForgeWorker.StandIn

  import ForgeWorker.StandIn

  @parity ~w(success rotates rotates_then_fixes limit nohost huge linked linkdir limited_until_swapped compact_limited)

  # Every scenario this module has a clause for, read from its own source (see `FakeClaude`): the
  # named clauses and the arms of the one that handles the rest, and `success`, which is what a
  # scenario with no clause does.
  @external_resource __ENV__.file
  @scenarios Regex.scan(~r/^\s*(?:defp scenario\(|)"(\w+)"(?:,| ->)/m, File.read!(__ENV__.file))
             |> Enum.map(&List.last/1)
             |> Kernel.++(["success"])
             |> Enum.uniq()
             |> Enum.sort()

  @doc "Every scenario this twin implements, by name."
  @spec scenarios() :: [String.t()]
  def scenarios, do: @scenarios

  @doc "The scenarios `ForgeWorker.HarnessStandInParityTest` holds to the script."
  @spec parity() :: [String.t()]
  def parity, do: @parity

  @impl ForgeWorker.StandIn
  def unsupported(_env, _args), do: nil

  @impl ForgeWorker.StandIn
  def run do
    if List.first(args()) == "--version" do
      emit("codex-cli 9.9.9")
      exit_with(0)
    end

    job = env("FORGE_JOB")
    File.write!(Path.join(job, "fake-args.txt"), "args: #{Enum.join(args(), " ")}\n")
    auth = Path.join(env("CODEX_HOME", ""), "auth.json")

    if File.regular?(auth) do
      File.cp!(auth, Path.join(job, "fake-auth.json"))
      mode = Bitwise.band(File.stat!(auth).mode, 0o777)
      File.write!(Path.join(job, "fake-auth-mode.txt"), Integer.to_string(mode, 8) <> "\n")
    end

    File.write!(Path.join(job, "fake-auth-env.txt"), env("FORGE_CODEX_AUTH", "unset"))
    File.write!(Path.join(job, "fake-token-env.txt"), env("CODEX_ACCESS_TOKEN", "unset"))

    if env("FAKE_CODEX_SCENARIO") == "limited_until_swapped", do: record_run(job, auth)

    loop(job, 0)
  end

  # Each process a swap of credentials starts, in order: its argv, its login and its token.
  defp record_run(job, auth) do
    n = length(Path.wildcard(Path.join(job, "fake-run-*.args"))) + 1
    Process.put(:fake_run_n, n)
    File.write!(Path.join(job, "fake-run-#{n}.args"), Enum.join(args(), " ") <> "\n")
    if File.regular?(auth), do: File.cp!(auth, Path.join(job, "fake-run-#{n}.auth.json"))
    File.write!(Path.join(job, "fake-run-#{n}.token"), env("CODEX_ACCESS_TOKEN", "unset"))
  end

  # This process's own number, as the script's `$run_n` is: what the directory holds now counts the
  # processes begun since, which would make an older one that outlives its replacement a new one.
  defp run_n(_job), do: Process.get(:fake_run_n)

  defp loop(job, turn) do
    case read_line() do
      :eof -> exit_with(0)
      {:ok, line} -> loop(job, handle(job, turn, line))
    end
  end

  defp handle(job, turn, line) do
    cond do
      line =~ ~s("method":"initialize") ->
        emit(~s({"id":0,"result":{"userAgent":"fake"}}))
        turn

      line =~ ~s("method":"thread/start") or line =~ ~s("method":"thread/resume") ->
        File.write!(Path.join(job, "fake-thread.json"), line <> "\n", [:append])
        emit(~s({"id":#{id_of(line)},"result":{"thread":{"id":"th-fake"}}}))
        turn

      line =~ ~s("method":"thread/compact/start") ->
        emit(~s({"id":#{id_of(line)},"result":{}}))
        emit(~s({"method":"turn/started","params":{"turn":{"id":"t-c"}}}))

        if env("FAKE_CODEX_SCENARIO") == "compact_limited",
          do: scenario("compact_limited", job, 0)

        turn

      line =~ ~s("method":"turn/start") ->
        File.write!(Path.join(job, "fake-thread.json"), line <> "\n", [:append])
        turn = turn + 1
        emit(~s({"id":#{id_of(line)},"result":{"turn":{"id":"t#{turn}"}}}))
        emit(~s({"method":"turn/started","params":{"turn":{"id":"t#{turn}"}}}))
        scenario(env("FAKE_CODEX_SCENARIO", "success"), job, turn)
        turn

      line =~ ~s("method":"turn/interrupt") ->
        emit(~s({"id":#{id_of(line)},"result":{}}))

        emit(
          ~s({"method":"turn/completed","params":{"turn":{"id":"t#{turn}","status":"interrupted"}}})
        )

        turn

      true ->
        turn
    end
  end

  defp completed(turn),
    do:
      emit(
        ~s({"method":"turn/completed","params":{"turn":{"id":"t#{turn}","status":"completed"}}})
      )

  defp scenario("rotates_then_fixes", job, turn) do
    # Round one: an invalid document and a refreshed login; round two (the correction's process) is
    # told what login it was started with, then writes a valid document.
    round = length(Path.wildcard(Path.join(job, "fake-round-*"))) + 1
    File.write!(Path.join(job, "fake-round-#{round}"), "")
    home = env("CODEX_HOME")
    File.cp!(Path.join(home, "auth.json"), Path.join(job, "fake-auth-round-#{round}.json"))
    File.mkdir_p!(Path.join(job, "out"))
    doc = Path.join([job, "out", "plan.md"])

    if round == 1 do
      File.write!(doc, "---\noutcome: done\n")

      File.write!(
        Path.join(home, "auth.json"),
        ~s({"rotated":true,"tokens":{"refresh_token":"rotated"}})
      )
    else
      File.write!(doc, "---\noutcome: done\n---\n# Plan\n\nFixed.\n")
    end

    emit(
      ~s({"method":"item/completed","params":{"item":{"type":"agentMessage","id":"i2","text":"ok"}}})
    )

    completed(turn)
  end

  defp scenario("runaway", _job, turn) do
    for i <- 1..400 do
      usage(i * 50_000, 0, 0, 10_000)
      sleep(5)
    end

    completed(turn)
  end

  defp scenario("nohost", job, turn) do
    emit(
      ~s({"method":"warning","params":{"threadId":"th-fake","message":"Code Mode is unavailable because failed to spawn code-mode host /x/codex-code-mode-host: host executable was not found. Code mode will fail closed."}})
    )

    File.mkdir_p!(Path.join(job, "out"))

    File.write!(
      Path.join([job, "out", env("FAKE_DOC", "plan.md")]),
      "---\noutcome: done\n---\n# Plan\n\nNothing ran.\n"
    )

    emit(
      ~s({"method":"item/completed","params":{"item":{"type":"agentMessage","id":"i2","text":"I could not run anything."}}})
    )

    completed(turn)
  end

  # The first `FAKE_LIMITED_RUNS` processes hit the account's limit, the five-hour window full, and
  # — with `FAKE_CODEX_ROTATES` — leave a refreshed login behind them; one started after them goes
  # on and finishes.
  defp scenario("limited_until_swapped", job, turn) do
    if run_n(job) <= String.to_integer(env("FAKE_LIMITED_RUNS", "1")) do
      emit(
        ~s({"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":100,"resetsAt":4102444800},"secondary":{"usedPercent":3,"resetsAt":4102444800}}}})
      )

      if env("FAKE_CODEX_ROTATES") not in [nil, ""] do
        File.write!(
          Path.join(env("CODEX_HOME", ""), "auth.json"),
          ~s({"rotated":true,"tokens":{"refresh_token":"rotated-#{run_n(job)}"}})
        )
      end

      emit(
        ~s({"method":"turn/completed","params":{"turn":{"id":"t#{turn}","status":"failed","error":{"message":"You have hit your usage limit"}}}})
      )
    else
      File.mkdir_p!(Path.join(job, "out"))

      File.write!(
        Path.join([job, "out", env("FAKE_DOC", "plan.md")]),
        "---\noutcome: done\n---\n# Plan\n\nDone on the next login.\n"
      )

      usage(1200, 1000, 400, 200)

      emit(
        ~s({"method":"item/completed","params":{"item":{"type":"agentMessage","id":"i2","text":"All done."}}})
      )

      completed(turn)
    end
  end

  # The account's limit stops the compaction of a thread (the script's `thread/compact/start` arm,
  # in `compact_limited`): its turn fails with the five-hour window full, and nothing follows.
  defp scenario("compact_limited", _job, _turn) do
    # Only the five-hour window is reported, full: with a second window after it the run's last
    # report would be that one's, `allowed`, and the limit would not block.
    emit(
      ~s({"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":100,"resetsAt":4102444800}}}})
    )

    emit(
      ~s({"method":"turn/completed","params":{"turn":{"id":"t-c","status":"failed","error":{"message":"You have hit your usage limit"}}}})
    )
  end

  defp scenario("limit", _job, _turn) do
    emit(
      ~s({"method":"turn/completed","params":{"turn":{"id":"t1","status":"failed","error":{"message":"You have hit your usage limit"}}}})
    )
  end

  defp scenario(other, job, turn) do
    File.mkdir_p!(Path.join(job, "out"))

    File.write!(
      Path.join([job, "out", env("FAKE_DOC", "plan.md")]),
      "---\noutcome: done\n---\n# Plan\n\nDone by the fake codex.\n"
    )

    home = env("CODEX_HOME", "")
    auth = Path.join(home, "auth.json")

    case other do
      "rotates" ->
        File.write!(auth, ~s({"rotated":true,"tokens":{"refresh_token":"rotated"}}))

      # The login's directory swapped for a link to somewhere else, holding a changed login.
      "linkdir" ->
        real = Path.join(job, "elsewhere-#{System.unique_integer([:positive])}")
        File.mkdir_p!(real)
        File.write!(Path.join(real, "auth.json"), ~s({"elsewhere":true}))
        File.rm_rf!(home)
        File.ln_s!(real, home)

      # Far past what a login can be: not read at all.
      "huge" ->
        File.write!(auth, String.duplicate("x", 70_000))

      # A job's user owns this path: a link in its place must not be followed by the worker.
      "linked" ->
        File.rm(auth)
        File.ln_s!("/etc/hostname", auth)

      _ ->
        :ok
    end

    emit(
      ~s({"method":"item/started","params":{"item":{"type":"commandExecution","id":"i1","command":"ls"}}})
    )

    emit(
      ~s({"method":"item/completed","params":{"item":{"type":"commandExecution","id":"i1","aggregatedOutput":"x","exitCode":0,"status":"completed"}}})
    )

    # Two model calls: 1000 in (400 cached) + 200 out, then 1500 in (1000 cached) + 100 out.
    usage(1200, 1000, 400, 200)
    usage(2800, 1500, 1000, 100)
    # The same notification again: the same call.
    usage(2800, 1500, 1000, 100)

    emit(
      ~s({"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":12,"resetsAt":1800000000},"secondary":{"usedPercent":3,"resetsAt":1800500000}}}})
    )

    emit(
      ~s({"method":"item/completed","params":{"item":{"type":"agentMessage","id":"i2","text":"All done."}}})
    )

    completed(turn)
  end

  defp usage(total, input, cached, output),
    do:
      emit(
        ~s({"method":"thread/tokenUsage/updated","params":{"threadId":"th-fake","tokenUsage":{"total":{"totalTokens":#{total}},"last":{"inputTokens":#{input},"cachedInputTokens":#{cached},"outputTokens":#{output}}}}})
      )

  # `sed 's/.*"id":\([0-9"a-z-]*\),.*/\1/'`: the last `"id":` followed by what an id is made of.
  defp id_of(line) do
    case Regex.run(~r/.*"id":([0-9"a-z-]*),/, line) do
      [_, id] -> id
      _ -> line
    end
  end
end
