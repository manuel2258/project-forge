defmodule ForgeWorker.Job.SessionTest do
  @moduledoc """
  A Codex session leaving the machine (`docs/design/codex.md` § Sessions): found by the driver's
  layout, masked — including a login Codex rewrote, which the sealed credential does not hold —
  and never carrying `auth.json`.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeCore.Job.Credential
  alias ForgeWorker.Harness.{ClaudeCode, Codex}
  alias ForgeWorker.Job.{Dir, Session}

  @thread "0199-aaaa-bbbb"

  setup do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    previous =
      for key <- [:token, :platform_url, :req_options],
          do: {key, ForgeTest.Config.get_env(:forge_worker, key)}

    ForgeTest.Config.put(:forge_worker, :token, token)
    ForgeTest.Config.put(:forge_worker, :platform_url, "http://platform.test")

    test = self()

    ForgeTest.Config.put(:forge_worker, :req_options,
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
        send(test, {:uploaded, conn.request_path, body})
        Req.Test.json(conn, %{"key" => conn.request_path, "size" => byte_size(body)})
      end
    )

    on_exit(fn ->
      for {key, value} <- previous do
        if value,
          do: ForgeTest.Config.put(:forge_worker, key, value),
          else: ForgeTest.Config.delete(:forge_worker, key)
      end
    end)

    job_dir = Path.join(ForgeTest.Case.tmp_dir(), "session-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(job_dir) end)
    codex = Path.join([Dir.home_dir(job_dir), ".codex"])
    day = Path.join([codex, "sessions", "2026", "11", "12"])
    File.mkdir_p!(day)

    rollout =
      ~s({"type":"session_meta","payload":{"id":"#{@thread}"}}\n) <>
        ~s({"type":"event_msg","text":"printed rt-REFRESHED and rt-DELIVERED"}\n)

    File.write!(Path.join(day, "rollout-2026-11-12T08-00-00-#{@thread}.jsonl"), rollout)

    # Codex refreshed the login: `auth.json` holds a token the sealed credential does not.
    File.write!(
      Path.join(codex, "auth.json"),
      Jason.encode!(%{"tokens" => %{"refresh_token" => "rt-REFRESHED"}})
    )

    {:ok, hash} = Credential.token_hash(token)

    delivered = Jason.encode!(%{"tokens" => %{"refresh_token" => "rt-DELIVERED"}})

    assignment = %{
      "job_id" => "job-1",
      "store" => %{"session_prefix" => "job/job-1/session/", "session_token" => "t"},
      "credential" => %{"sealed" => Credential.seal(delivered, hash, "job-1")}
    }

    %{job_dir: job_dir, assignment: assignment}
  end

  test "a Codex rollout is found by its layout, uploaded masked, and the login is not in it",
       %{job_dir: job_dir, assignment: assignment} do
    assert "job/job-1/session/1.jsonl" = Session.upload(job_dir, @thread, assignment, 1, Codex)

    assert_received {:uploaded, "/store/job/job-1/session/1.jsonl", body}
    assert body =~ "printed [secret credential] and [secret credential]"
    refute body =~ "rt-REFRESHED"
    refute body =~ "rt-DELIVERED"
    # Only the one upload: `auth.json` was never a candidate.
    refute_received {:uploaded, _path, _body}
  end

  # A run swapped to another credential printed it: the session leaves with the credentials the run
  # holds now, not only the one its assignment sealed.
  test "a credential the run was swapped to is masked in the session it uploads",
       %{job_dir: job_dir, assignment: assignment} do
    {:ok, hash} = Credential.token_hash(ForgeWorker.Config.token())
    swapped = %{"sealed" => Credential.seal("sk-SWAPPED-key", hash, "job-1")}

    [rollout] =
      Path.wildcard(Path.join([Dir.home_dir(job_dir), ".codex", "sessions", "**", "*.jsonl"]))

    File.write!(rollout, ~s({"type":"event_msg","text":"printed sk-SWAPPED-key"}\n), [:append])

    secrets =
      assignment
      |> ForgeWorker.Job.Secrets.from_assignment(job_dir)
      |> ForgeWorker.Job.Secrets.add_credential("job-1", swapped)

    assert "job/job-1/session/1.jsonl" =
             Session.upload(job_dir, @thread, assignment, 1, Codex, secrets)

    assert_received {:uploaded, "/store/job/job-1/session/1.jsonl", body}
    assert body =~ "printed [secret credential]"
    refute body =~ "sk-SWAPPED-key"
  end

  test "Claude Code's layout does not find a Codex rollout", %{
    job_dir: job_dir,
    assignment: assignment
  } do
    assert Session.upload(job_dir, @thread, assignment, 1) == nil
    refute_received {:uploaded, _path, _body}
  end

  # What a resume carries, which the baseline is: `docs/measurements.md` § Session resume, "What a
  # resume carries, and what lets a version read another's file".
  # Files are put where `Session.restore/5` fetches them from.
  describe "restoring a carried session" do
    @sid "sess-42"
    @record ~s({"type":"user","sessionId":"#{@sid}","parentUuid":null,"uuid":"u1","message":{"content":"remember PELICAN"}}\n)

    defp cost_state(session_id, total),
      do: ~s({"type":"cost-state","sessionId":"#{session_id}","totalCostUSD":#{total}}\n)

    # Restores `body` as the carried session of a job that resumes it, on `harness`, and returns
    # what `restore/5` returns.
    defp restore(body, harness, opts \\ []) do
      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn -> Plug.Conn.send_resp(conn, Keyword.get(opts, :status, 200), body) end
      )

      job_dir =
        Path.join(ForgeTest.Case.tmp_dir(), "restore-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(job_dir) end)

      assignment = %{
        "job_id" => "job-1",
        "session" => %{
          "key" => "job/job-1/session/1.jsonl",
          "token" => "t",
          "id" => Keyword.get(opts, :id, @sid),
          "version" => Keyword.get(opts, :version, "2.1.330"),
          "cost_usd" => Keyword.get(opts, :cost_usd)
        }
      }

      assignment =
        if Keyword.get(opts, :required, false),
          do: Map.put(assignment, "session_required", true),
          else: assignment

      harness_opts =
        [resume_session: Keyword.get(opts, :id, @sid)] ++ Keyword.get(opts, :opts, [])

      Session.restore(assignment, job_dir, "/work", harness_opts, harness)
    end

    defp baseline_of(body, opts \\ []) do
      {harness_opts, restored} = restore(body, ClaudeCode, opts)
      assert restored
      Session.baseline(harness_opts)
    end

    # A session written by a release that is not this machine's, or by none recorded, is read as
    # the same one: 2.1.330 and 2.1.332 each carried the other's file with every earlier message.
    test "Claude Code's session is restored whichever version wrote it" do
      for version <- ["2.1.330", "2.0.1", "3.0.0", nil] do
        {harness_opts, restored} = restore(@record, ClaudeCode, version: version)

        assert %{id: @sid, source: source} = restored
        assert File.read!(source) == @record
        assert harness_opts[:resume_session] == @sid
      end
    end

    # What was not measured keeps what it had: Codex's rollout is read only by the release that
    # wrote it (`docs/design/codex.md` § The version check), and one recorded with none is not.
    test "a Codex rollout written by another version is not restored" do
      rollout = ~s({"type":"session_meta","payload":{"id":"#{@thread}"}}\n)
      # The release this machine runs is given, as none: asking an executable starts a subprocess
      # and then looks beside it for the code-mode host, and an integration test may do neither
      # (`docs/design/testing.md` § The guard). `codex_test.exs` does the same for the same reason.
      opts = [id: @thread, opts: [codex_executable: "/nonexistent/codex", codex_version: nil]]

      for version <- ["0.46.0", nil] do
        assert {harness_opts, nil} = restore(rollout, Codex, [{:version, version} | opts])
        refute Keyword.has_key?(harness_opts, :resume_session)
      end
    end

    test "a file that is not the session's own is not restored, whatever version wrote it" do
      stdout = ~s({"type":"system","subtype":"init","session_id":"#{@sid}"}\n)
      assert {harness_opts, nil} = restore(stdout, ClaudeCode, version: "2.1.330")
      refute Keyword.has_key?(harness_opts, :resume_session)
    end

    # `docs/design/workflow-grammar-v1.md` § How a return starts: an attempt told to carry a session on
    # never starts cold. Each of the ways a restore used to drop the resume is a refusal.
    test "a required session: a restore that works is the same as one that is not required" do
      assert {harness_opts, %{id: @sid}} = restore(@record, ClaudeCode, required: true)
      assert harness_opts[:resume_session] == @sid
    end

    test "a required session: a file that is not the session's own is refused, with why" do
      stdout = ~s({"type":"system","subtype":"init","session_id":"#{@sid}"}\n)

      assert {:refused, why} = restore(stdout, ClaudeCode, required: true)
      assert why =~ "the file is not session #{@sid}'s own"
    end

    test "a required session: a file that will not download is refused, where a job that does not require it resumes what the machine holds" do
      assert {:refused, why} = restore("", ClaudeCode, required: true, status: 404)
      assert why =~ "could not fetch the session"

      assert {harness_opts, nil} = restore("", ClaudeCode, status: 404)
      assert harness_opts[:resume_session] == @sid
    end

    test "a required session: a Codex rollout another version wrote is refused" do
      rollout = ~s({"type":"session_meta","payload":{"id":"#{@thread}"}}\n)
      opts = [id: @thread, opts: [codex_executable: "/nonexistent/codex", codex_version: nil]]

      assert {:refused, why} =
               restore(rollout, Codex, [{:version, "0.46.0"}, {:required, true} | opts])

      assert why =~ "written by 0.46.0"
    end

    test "a required session: an assignment that names no session is refused, and one that does not require it is not" do
      harness_opts = [resume_session: @sid]
      job_dir = Path.join(ForgeTest.Case.tmp_dir(), "restore-none")
      on_exit(fn -> File.rm_rf!(job_dir) end)

      assert {:refused, "the assignment names no session file"} =
               Session.restore(
                 %{"job_id" => "job-1", "session_required" => true},
                 job_dir,
                 "/work",
                 harness_opts,
                 ClaudeCode
               )

      assert {^harness_opts, nil} =
               Session.restore(
                 %{"job_id" => "job-1"},
                 job_dir,
                 "/work",
                 harness_opts,
                 ClaudeCode
               )
    end

    test "the baseline is what the restored file's last cost-state says, not what was reported" do
      # Uploaded while its process ran: no record for that process, so nothing is carried, whatever
      # the worker had reported the session total to be.
      assert baseline_of(@record, cost_usd: 1.33) == 0

      # An extension after a token stop: the file carries a total no figure the worker kept names.
      assert baseline_of(@record <> cost_state(@sid, 5.0), cost_usd: nil) == 5.0

      # Uploaded after the process ended: the two agree.
      assert baseline_of(@record <> cost_state(@sid, 9.0), cost_usd: 9.0) == 9.0

      # The last record counts, not the largest.
      assert baseline_of(@record <> cost_state(@sid, 1.0) <> cost_state(@sid, 2.0)) == 2.0
      assert baseline_of(@record <> cost_state(@sid, 2.0) <> cost_state(@sid, 1.0)) == 1.0

      # A record naming another session carries nothing, and need not be the file's last line.
      assert baseline_of(@record <> cost_state("sess-43", 4.0)) == 0
      assert baseline_of(@record <> cost_state(@sid, 3.0) <> cost_state("sess-43", 4.0)) == 3.0
    end

    test "a figure that is not a number carries nothing" do
      bad = ~s({"type":"cost-state","sessionId":"#{@sid}","totalCostUSD":"4.0"}\n)
      assert baseline_of(@record <> cost_state(@sid, 4.0) <> bad) == 0
      # Read straight from the file: `put_baseline/2` also turns a negative into nothing, so
      # through `baseline_of/1` this line could not tell `figure_of/1`'s guard from it.
      assert Dir.session_cost(write_tmp(@record <> cost_state(@sid, -1.0)), @sid) == 0
    end

    test "Codex's rollout carries no baseline, whatever it holds" do
      rollout =
        ~s({"type":"session_meta","payload":{"id":"#{@thread}"}}\n) <> cost_state(@thread, 4.0)

      assert Dir.session_cost(write_tmp(rollout), @thread, :rollout) == 0
      # The same bytes, read as Claude Code's layout, would carry the figure.
      assert Dir.session_cost(write_tmp(rollout), @thread, :projects) == 4.0
    end

    # The two halves together: what a reopened conversation or an extension then records.
    test "a total below the file's cost-state is the run's own, a total above is not short" do
      # Reopened from a file uploaded mid-process, the session's reported total 1.33: the process
      # reports 0.92, and that is all it spent.
      baseline = baseline_of(@record, cost_usd: 1.33)
      assert Session.own_cost(0.92, baseline, "job-1") == 0.92
      assert Session.own_cost(2.0, baseline, "job-1") == 2.0

      # An extension: the killed run's 5.0 is carried, the extension spent 0.01 of the 5.01.
      baseline = baseline_of(@record <> cost_state(@sid, 5.0))
      assert Session.own_cost(5.01, baseline, "job-1") == 0.01
    end

    defp write_tmp(body) do
      path =
        Path.join(ForgeTest.Case.tmp_dir(), "tmp-#{System.unique_integer([:positive])}.jsonl")

      File.write!(path, body)
      on_exit(fn -> File.rm(path) end)
      path
    end
  end
end
