defmodule ForgeWorker.Job.Session do
  @moduledoc """
  The harness session a resume needs, carried between machines
  (`docs/design/claude-code-events.md` § Resume).

  `--resume` finds a session by a file in the harness's `HOME`, which is the job's and lives on the
  machine that ran it. So after a run the worker uploads that file under the job's own key, and
  before a resume it puts the one the assignment names back — checked first, because a file that
  is not the session's own is not refused by the harness, it starts a session with no memory
  (`docs/measurements.md` § Session resume). A check that fails drops the resume: the run is a
  cold start with the full prompt, which is what the runner composes when it is not asked to
  resume, so the prompt and the flag still come from one value.

  Used by a workflow job's run (`ForgeWorker.Link`), which uploads when the run ends, and by a
  conversation, which uploads after every turn and not when it stops: it may stop because its
  machine did, with nothing left to upload anything.
  """

  alias ForgeWorker.{Config, Log, Store}
  alias ForgeWorker.Job.Dir

  @doc """
  What a run should do with the session the assignment names, as `{harness_opts, session}`:
  the options with the resume left in or dropped, and what `ForgeWorker.Job.Dir.prepare/3` is to
  put back — `%{id, source, cwd}` — or nil.

  - No session named: the options as they are, and nothing to restore. A resume then finds
    whatever the machine holds, which is the case before sessions were carried.
  - Named, and it will not download: the same for a job, and a line saying so. A conversation
    starts cold instead, since nothing re-queues it.
  - Downloaded, and not the session's own: the resume is dropped — a cold start — and a line says
    why. So is one written by another version of the CLI, **for a harness that does not say it reads
    those** (`:resume_across_versions`): Claude Code does, whichever version wrote the file or none
    recorded, and Codex does not.
  - Otherwise: restored, and resumed, with the run's baseline read from the restored file
    (`ForgeWorker.Job.Dir.session_cost/3`).

  **An assignment with `"session_required": true` never starts cold**: an attempt told to carry a
  session on, or to compact it, whose session cannot be put back answers `{:refused, reason}` where
  each of the three cases above would have dropped the resume — a file that will not download, one
  that is not the session's own or that another version wrote, a harness that cannot resume, and an
  assignment that names no session at all (`docs/design/workflow-grammar-v1.md` § How a return starts).
  """
  @spec restore(map(), String.t(), String.t(), keyword(), module()) ::
          {keyword(), map() | nil} | {:refused, String.t()}
  def restore(assignment, job_dir, worktree, harness_opts, harness) do
    if Map.get(harness.capabilities(), :resume, true) do
      restore_session(assignment, job_dir, worktree, harness_opts, harness)
    else
      # A harness that cannot resume starts cold whatever the assignment says, and the prompt is
      # composed from `resume_session` being absent, so the two stay one value.
      required(assignment, "this harness cannot resume a session") ||
        {Keyword.drop(harness_opts, [:resume_session, :fork_session]), nil}
    end
  end

  # The refusal an assignment that requires its session turns a cold start into, or nil.
  defp required(%{"session_required" => true}, why), do: {:refused, why}
  defp required(_assignment, _why), do: nil

  defp restore_session(assignment, job_dir, worktree, harness_opts, harness) do
    case assignment["session"] do
      %{"key" => key, "token" => token, "id" => id} = session ->
        # In the worker's own directory, which the job's user cannot reach.
        Dir.worker_dir!(job_dir)
        File.rm_rf!(Dir.session_dir(job_dir))
        File.mkdir_p!(Dir.session_dir(job_dir))
        path = Path.join(Dir.session_dir(job_dir), "restore.jsonl")

        case Store.fetch(Config.platform_url(), key, token, path) do
          :ok -> check(path, id, session, worktree, harness_opts, harness, assignment)
          {:error, reason} -> unfetched(reason, harness_opts, assignment)
        end

      _none ->
        required(assignment, "the assignment names no session file") || {harness_opts, nil}
    end
  end

  defp check(path, id, session, worktree, harness_opts, harness, assignment) do
    case version_rule(session["version"], harness, harness_opts) do
      {:refused, why} ->
        cold(harness_opts, assignment, why)

      :ok ->
        check_file(path, id, worktree, harness_opts, harness, assignment)
    end
  end

  defp check_file(path, id, worktree, harness_opts, harness, assignment) do
    if Dir.session_file?(path, id, layout(harness)) do
      # What the restored session had already spent, which the harness will carry into its own
      # total: read from the file it will read, because that is where the harness reads it from
      # and not from a figure a worker reported when the file was uploaded, which a file copied
      # while its process ran does not match (`docs/measurements.md` § Session resume). Only
      # here, beside the file it describes: a resume that is dropped, or that finds whatever the
      # machine holds, has no figure to subtract, and `cold/3` drops it with the resume.
      {put_baseline(harness_opts, Dir.session_cost(path, id, layout(harness))),
       %{id: id, source: path, cwd: worktree, layout: layout(harness)}}
    else
      cold(harness_opts, assignment, "the file is not session #{id}'s own")
    end
  end

  # **The version rule is the harness's own.** Claude Code reads a session another release wrote,
  # which was measured with 2.1.330 and 2.1.332 in both directions (`docs/measurements.md` §
  # Session resume), so it says so with `:resume_across_versions` and is never refused for its
  # version, nor for having none recorded. A harness that says nothing is held to the exact match
  # it was held to before: nothing measured says another release reads its file, and a cold start
  # costs one run its warmth where a wrong guess costs it a session that remembers nothing.
  # Codex is that case (`docs/design/codex.md` § The version check).
  defp version_rule(version, harness, harness_opts) do
    if Map.get(harness.capabilities(), :resume_across_versions, false) do
      :ok
    else
      local = harness.probe(harness_opts).version

      if is_nil(version) or version != local do
        {:refused, "it was written by #{version || "?"} and this machine runs #{local || "?"}"}
      else
        :ok
      end
    end
  end

  # `cost > 0` is an equivalent mutant (`>= 0`, or any number): a baseline of 0 takes nothing off,
  # which is what no baseline does, so no test can tell them apart.
  defp put_baseline(harness_opts, cost) when is_number(cost) and cost > 0,
    do: Keyword.put(harness_opts, :session_cost_usd, cost)

  # A file with no `cost-state` carries nothing, so there is nothing to subtract.
  defp put_baseline(harness_opts, _cost), do: harness_opts

  @doc """
  What a run's harness options say its restored session had already spent: the figure
  `restore/5` read from the restored file and put there, and 0 for any run that is not resuming — read from the same
  `:resume_session` key the runner decides `--resume` by, so a figure is never subtracted from a
  run that started cold.
  """
  @spec baseline(keyword()) :: number()
  def baseline(harness_opts) do
    if Keyword.get(harness_opts, :resume_session) != nil,
      do: Keyword.get(harness_opts, :session_cost_usd) || 0,
      else: 0
  end

  @doc """
  What a run spent itself, from the `total_cost_usd` its harness reported. Claude Code starts a
  resumed run's total from the last `cost-state` its restored file holds for the session, so that
  baseline comes off (`ForgeWorker.Job.Dir.session_cost/3` reads it); a file with none carries
  nothing, and the baseline is 0. Nil stays nil.

  A total below the baseline means the harness carried less than the file said; it is recorded as
  0 rather than as a negative, which nothing downstream expects: it would take money off the
  job's, the ticket's, the day's and the credential's totals, or fail the job's own
  `cost_usd >= 0` check on a first run. The line says both numbers.
  """
  @spec own_cost(number() | nil, number(), String.t() | nil) :: number() | nil
  def own_cost(nil, _baseline, _job_id), do: nil
  def own_cost(total, baseline, _job_id) when baseline == 0, do: total

  def own_cost(total, baseline, job_id) do
    own = total - baseline

    if own < 0 do
      Log.line(
        "session.cost.below",
        :warning,
        "the harness reported a total of #{total}, below the #{baseline} its restored file carries: recording 0",
        job_id: job_id
      )

      0
    else
      Float.round(own * 1.0, 6)
    end
  end

  # Dropping `:fork_session` with the resume is an equivalent mutant: the driver and the runner
  # read it only beside `:resume_session`, and without one there is nothing to fork. Dropped so
  # the options say what the run is. So is dropping `:session_cost_usd`, for the same reason:
  # `baseline/1` reads it only beside `:resume_session` (and `check_file/6` sets it only on the
  # path that keeps the resume), so it is dropped for the options' sake and no test can tell.
  defp cold(harness_opts, assignment, why) do
    case required(assignment, why) do
      {:refused, _why} = refused ->
        Log.line("session.refused", :warning, "not starting: #{why}",
          job_id: assignment["job_id"]
        )

        refused

      nil ->
        Log.line("session.unrestored", :warning, "starting cold rather than resuming: #{why}",
          job_id: assignment["job_id"]
        )

        {Keyword.drop(harness_opts, [:resume_session, :fork_session, :session_cost_usd]), nil}
    end
  end

  # A job's resume that finds nothing is re-queued cold by the platform, so it is left to find
  # what the machine holds. A conversation's is not re-queued — it has a person in it — so it
  # starts cold here, with the replay its spec carries for exactly this.
  defp unfetched(reason, harness_opts, %{"kind" => "chat"} = assignment),
    do: cold(harness_opts, assignment, "could not fetch the session: #{inspect(reason)}")

  defp unfetched(reason, harness_opts, %{"session_required" => true} = assignment),
    do: cold(harness_opts, assignment, "could not fetch the session: #{inspect(reason)}")

  defp unfetched(reason, harness_opts, assignment) do
    Log.line(
      "session.unrestored",
      :warning,
      "could not fetch the session, so the resume finds what this machine holds: #{inspect(reason)}",
      job_id: assignment["job_id"]
    )

    {harness_opts, nil}
  end

  # Where a harness keeps its session: `:projects` is Claude Code's, `:rollout` Codex's.
  defp layout(harness), do: Map.get(harness.capabilities(), :session_layout, :projects)

  @doc """
  Uploads session `session_id` from the job's `HOME` as the `n`th upload of this assignment, and
  returns its key, or nil when there is none to upload or nowhere to put it. Never fails the run:
  a session that did not leave the machine costs a later resume its warmth and nothing else.
  `harness` is the driver module, which says where its session is kept. `secrets` is what the
  staged copy is masked with: the credentials the run holds *now*, the ones it was swapped to
  included (`docs/design/credentials.md` § Swapping a credential in place), and nil for the ones
  the assignment sealed.
  """
  @spec upload(
          String.t(),
          String.t() | nil,
          map(),
          pos_integer(),
          module(),
          ForgeWorker.Job.Secrets.t() | nil
        ) :: String.t() | nil
  def upload(
        job_dir,
        session_id,
        assignment,
        n,
        harness \\ ForgeWorker.Harness.ClaudeCode,
        secrets \\ nil
      )

  def upload(_job_dir, nil, _assignment, _n, _harness, _secrets), do: nil

  def upload(job_dir, session_id, assignment, n, harness, secrets) do
    store = assignment["store"] || %{}
    Dir.worker_dir!(job_dir)
    staged = Path.join(Dir.session_dir(job_dir), "upload-#{n}.jsonl")

    with prefix when is_binary(prefix) <- store["session_prefix"],
         url when is_binary(url) <- Config.platform_url(),
         :ok <- Dir.stage_session(job_dir, session_id, staged, layout: layout(harness)),
         # The staged copy, and not the session the harness resumes from on this machine: what
         # leaves is masked (`docs/design/secrets.md` § Masking), what stays is the agent's own.
         :ok <-
           ForgeWorker.Job.Secrets.mask_file(
             secrets || ForgeWorker.Job.Secrets.from_assignment(assignment, job_dir),
             staged
           ),
         key = prefix <> "#{n}.jsonl",
         {:ok, _info} <- Store.put(url, key, store["session_token"], staged) do
      File.rm(staged)
      key
    else
      nil ->
        nil

      {:error, reason} ->
        Log.line(
          "upload.failed",
          :warning,
          "the session did not leave the machine: #{inspect(reason)}",
          job_id: assignment["job_id"]
        )

        File.rm(staged)
        nil
    end
  end
end
