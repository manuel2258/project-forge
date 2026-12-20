defmodule ForgeWorker.HarnessStandInParityTest do
  @moduledoc """
  **Two models of one harness must not drift.** `test/support/fake_claude.sh` and `fake_codex.sh`
  are the stand-ins the end-to-end tier runs, as processes; `ForgeWorker.FakeClaude` and
  `ForgeWorker.FakeCodex` are their Elixir twins, which the unit tier runs on the in-memory process
  (`docs/design/testing.md` § Seams). Every scenario both implement (`parity/0` of each) is run
  through the runner twice, the script on `Proc.Port` and the twin on `Proc.Memory`, and what the
  runner made of each — the result, the events it sent, the documents, and the files the stand-in
  keeps of what it was given — must be the same, with the job directory's name taken out.

  **Every scenario either has is accounted for, by name.** The script's are read from its own
  `case` arms and the twin's from its own clauses (`scenarios/0`, read from its source), and the two
  sets must be the same: a scenario renamed or added on one side only fails here and not in a test of
  the runner that happens to read it. Each of them is then either in `parity/0` and compared as
  above, or in a list below with the reason it cannot be run to its end by itself (it waits to be
  stopped, it needs a conversation, it runs `git`), and the two lists together are all of them.

  **Why end to end.** The script is a real process run by a real port: it is one of the two things
  compared.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Harness.Codex
  alias ForgeWorker.Job.Proc
  alias ForgeWorker.Job.Runner

  @volatile ~w(transcript_path stderr_path transcript duration_ms times steps log warm)a

  # What the script and the twin both implement and this test does not run through the runner, each
  # with why. None of them can be run to its end by itself, on both sides and in a moment: each waits
  # to be stopped, lingers, needs a conversation or takes twenty seconds. What the runner makes of
  # it is then decided by when and how it is stopped and not only by what the stand-in says; the
  # tests that use each are the runner's.
  @claude_not_compared %{
    "runaway" => "makes three calls, then waits to be stopped",
    "hang" => "waits to be stopped",
    "long_stderr" => "writes 400 lines to stderr, then waits to be stopped",
    "never_starts" => "writes a line to stderr, then waits to be stopped",
    "dirties_then_hangs" => "dirties the tree, then waits to be stopped",
    "result_then_linger" =>
      "says its result and then lingers: the script for two seconds, the twin until it is stopped, which is the window a cancel arrives in",
    "hangs_when_resumed" =>
      "writes a document that does not parse, and the runner's one correction resumes the session, which then waits to be stopped",
    "chat" =>
      "reads a conversation's messages from a pipe, which this test's one prompt never is",
    "chat_limited" =>
      "is `chat` whose first process the account's limit stops: it reads messages from a pipe too"
  }

  @codex_not_compared %{
    "runaway" =>
      "makes 400 calls and ends: 20 s on the script (50 ms apart) and 2 s on the twin (5 ms apart, so that a stop reaches it between two calls)"
  }

  test "the script and the twin of Claude name the same scenarios" do
    script =
      names(
        File.read!(fake_executable()),
        ~r/^  ([a-z_|]+)\)/m,
        ~r/FAKE_SCENARIO[^"]*"\s*=\s*"(\w+)"/
      )

    assert ForgeWorker.FakeClaude.scenarios() == script
  end

  test "every scenario of Claude's twin is compared, named below, or refused at start" do
    twin = ForgeWorker.FakeClaude

    accounted =
      twin.parity() ++ Map.keys(@claude_not_compared) ++ twin.git_scenarios()

    assert Enum.sort(accounted) == twin.scenarios()

    for scenario <- twin.git_scenarios() do
      assert twin.unsupported(%{"FAKE_SCENARIO" => scenario}, []) != nil,
             "#{scenario} runs git or reads /proc and the twin does not refuse it"
    end
  end

  test "the script and the twin of Codex name the same scenarios" do
    script =
      names(
        File.read!(fake_codex_executable()),
        ~r/^        ([a-z_|]+)\)/m,
        ~r/FAKE_CODEX_SCENARIO[^"]*"\s*=\s*"(\w+)"/
      )

    # `success` is the default, and a name in the script's `case` only as the default arm's
    # companion; it is the twin's list that adds it.
    assert ForgeWorker.FakeCodex.scenarios() == Enum.uniq(["success" | script]) |> Enum.sort()
  end

  test "every scenario of Codex's twin is compared or named below" do
    twin = ForgeWorker.FakeCodex
    accounted = twin.parity() ++ Map.keys(@codex_not_compared)

    assert Enum.sort(accounted) == twin.scenarios()
  end

  # The scenario names a script says: the arms of its `case`s, and the ones it tests for by name.
  defp names(text, arms, tests) do
    arm_names =
      for [_, arm] <- Regex.scan(arms, text),
          name <- String.split(arm, "|"),
          name != "",
          do: name

    test_names = for [_, name] <- Regex.scan(tests, text), do: name
    (arm_names ++ test_names) |> Enum.uniq() |> Enum.sort()
  end

  for scenario <- ForgeWorker.FakeClaude.parity() do
    test "claude: #{scenario}" do
      compare(:claude, unquote(scenario))
    end
  end

  for scenario <- ForgeWorker.FakeCodex.parity() do
    test "codex: #{scenario}" do
      worker_token_hash()
      compare(:codex, unquote(scenario))
    end
  end

  defp compare(harness, scenario) do
    job = spec(budget_for(scenario))
    script = run(harness, scenario, job, Proc.Port, script_opts(harness))
    twin = run(harness, scenario, job, Proc.Memory, twin_opts(harness))

    same!(scenario, "result", twin.result, script.result)
    same!(scenario, "events", twin.events, script.events)
    same!(scenario, "files", twin.files, script.files)
    same!(scenario, "worktree", twin.worktree, script.worktree)
  end

  # A compaction that ends badly after its boundary spends 415000 tokens, over the spec's 400000: the
  # runner then signals the process as it exits of itself, and the exit status read is 0 or 143 by
  # whichever came first. These two are given room, so that what they compare is the failure and not
  # the race (the budget's own end is `compacts`).
  defp budget_for(scenario) when scenario in ~w(compact_error_subtype compact_is_error),
    do: %{budget: %{turns: 40, tokens: 2_000_000}}

  defp budget_for(_scenario), do: %{}

  # What differs, line by line (`-` the script, `+` the twin), and nothing of what does not.
  defp same!(scenario, what, twin, script) do
    twin = within_a_second(twin, script)

    if twin != script do
      diff =
        List.myers_difference(String.split(script, "\n"), String.split(twin, "\n"))
        |> Enum.flat_map(fn
          {:eq, _lines} -> []
          {:del, lines} -> Enum.map(lines, &("- " <> &1))
          {:ins, lines} -> Enum.map(lines, &("+ " <> &1))
        end)

      flunk(
        "the twin made another #{what} of #{scenario} than the script did:\n" <>
          Enum.join(diff, "\n")
      )
    end
  end

  # A reset time is "now plus a window" and each model reads the clock when it says it, so the two
  # runs, a moment apart, differ by a second now and then (it failed in a gate run, 1796218882
  # against 1796218883, and again as `resets_at: 1796230296` against `...297`: the comparison
  # only knew the string-keyed form). A twin's time within two seconds of the script's is the
  # script's; any other difference stays one, and so does any difference in the rest of the text.
  @reset ~r/(resets_at"? ?(?:=>|:) )(\d+)/

  defp within_a_second(twin, script) do
    times = fn text ->
      for [_whole, _prefix, n] <- Regex.scan(@reset, text), do: String.to_integer(n)
    end

    without = fn text -> Regex.replace(@reset, text, "\\1<time>") end
    {mine, theirs} = {times.(twin), times.(script)}

    close? =
      length(mine) == length(theirs) and
        Enum.all?(Enum.zip(mine, theirs), fn {a, b} -> abs(a - b) <= 2 end)

    if close? and without.(twin) == without.(script), do: script, else: twin
  end

  test "a reset time two seconds apart is the same, three apart is not, in either form" do
    for {first, second} <- [
          {~s("resets_at" => 100), ~s("resets_at" => 102)},
          {"resets_at: 100,", "resets_at: 102,"}
        ] do
      assert within_a_second(second, first) == first
      assert within_a_second(String.replace(second, "102", "103"), first) != first
    end

    # What else differs is still a difference, and a time that is not there is not matched.
    assert within_a_second("resets_at: 101 x", "resets_at: 100 y") == "resets_at: 101 x"
    assert within_a_second("resets_at: 101", "no time") == "resets_at: 101"
  end

  # A run told to compact carries a session on and is asked to compact it, as `Link` hands it over.
  defp scenario_opts(scenario)
       when scenario in ~w(compacts compact_fails compact_limited compact_no_boundary compact_error_subtype
                      compact_is_error),
       do: [resume_session: "sess-prior", fork_session: true, compact: true]

  defp scenario_opts(_scenario), do: []

  defp script_opts(:claude), do: [executable: fake_executable()]
  defp script_opts(:codex), do: [codex_executable: fake_codex_executable()]

  defp twin_opts(:claude), do: [executable: stand_in_executable(:claude)]

  defp twin_opts(:codex),
    do: [codex_executable: stand_in_executable(:codex), codex_version: "9.9.9"]

  defp run(harness, scenario, job, impl, executable_opts) do
    ForgeTest.Config.put(:forge_worker, :proc, impl)
    root = tmp_dir("parity-root")
    worktree = tmp_dir("parity-worktree")
    test_pid = self()

    credential =
      case harness do
        :claude -> {:api_key, "secret-key"}
        :codex -> {:chatgpt_login, ~s({"tokens":{"refresh_token":"rt-secret"}})}
      end

    extra_env =
      case harness do
        # `leaks_secret` prints a variable the script reads with `set -u`, which a run without it
        # ends on; it is given here as a plain one, and every scenario is run with it.
        :claude -> [{"FAKE_SCENARIO", scenario}, {"STRIPE_TEST_KEY", "sk_test_parity"}]
        :codex -> [{"FAKE_CODEX_SCENARIO", scenario}]
      end

    opts =
      [
        spec: job,
        root: root,
        worktree: worktree,
        sink: fn event -> send(test_pid, {:event, event}) end,
        harness_opts: executable_opts ++ [credential: credential] ++ scenario_opts(scenario),
        extra_env: extra_env
      ] ++ if(harness == :codex, do: [harness: Codex], else: [])

    {:ok, pid} = Runner.start_link(opts)
    {:ok, result} = Runner.await(pid, 30_000)
    job_dir = Path.join(root, job.job_id)

    %{
      result: result |> Map.from_struct() |> Map.drop(@volatile) |> shown(root),
      events: events([]) |> Enum.map(&{&1.type, &1.payload}) |> shown(root),
      files: files(job_dir) |> shown(root),
      # What the run left in the worktree: the dirty tree of `leaves_dirty` is what it is about.
      worktree: files(worktree) |> shown(root) |> String.replace(worktree, "<worktree>")
    }
  end

  defp events(acc) do
    receive do
      {:event, event} -> events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # What the stand-in kept of what it was given and what the run produced: every file of a folder
  # (the job's own, or the worktree) but the ones the machine makes (its home, the transcript), by
  # relative name.
  defp files(job_dir) do
    job_dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    # `elsewhere-`: where the twin's `linkdir` puts the directory it swaps in, which the script
    # makes with `mktemp -d` outside the job (what the run made of it is in the result).
    |> Enum.reject(
      &String.contains?(Path.relative_to(&1, job_dir), ["home/", "fake-env-all", "elsewhere-"])
    )
    |> Map.new(&{Path.relative_to(&1, job_dir), File.read!(&1)})
  end

  # A value as text with the run's own directory taken out, so that two runs of one job in two
  # directories compare equal when they said the same thing.
  defp shown(value, root) do
    value
    |> inspect(limit: :infinity, printable_limit: :infinity, pretty: true, width: 100)
    |> String.replace(root, "<root>")
    # A login sealed for a job is sealed with a nonce of its own each time.
    |> String.replace(~r/"credential_return" => "[^"]*"/, ~s("credential_return" => "<sealed>"))
  end
end
