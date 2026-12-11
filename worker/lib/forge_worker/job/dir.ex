defmodule ForgeWorker.Job.Dir do
  @moduledoc """
  The job directory: the agent's whole interface to the platform, as files.
  See `docs/design/job-prompt.md`.

      <root>/<job_id>/spec.json
      <root>/<job_id>/prompt.md
      <root>/<job_id>/inputs/<name>
      <root>/<job_id>/tickets/index.md     the project's tickets and open proposals
      <root>/<job_id>/tickets/<number>.md  one ticket's body
      <root>/<job_id>/conversation.md      a reopened conversation's past, read-only
      <root>/<job_id>/out/<name>
      <root>/<job_id>/out/proposals/<file> ticket proposals, written by the agent
      <root>/<job_id>/out/<file>           a conversation's documents; see documents/1
      <root>/<job_id>/attachments/         the files people attached, read-only (attachments.md)
      <root>/<job_id>/invoke.json          commands an agent asks to run, then removed
      <root>/<job_id>/commands/<n>-<name>.log  a resumed run's command logs, read-only
      <root>/<job_id>/commands/entered-<n>-<name>.log  the logs of the batch it was entered after
      <root>/<job_id>/home                 HOME for the harness process

  And beside it, the worker's own (`worker_dir/1`), which the job cannot reach:

      <root>/<job_id>.worker/stderr.log    the harness's stderr
      <root>/<job_id>.worker/session/      a session being restored, or staged for upload
      <root>/<job_id>.worker/transcript-<run>.jsonl
      <root>/<job_id>.worker/command.log   a command job's combined output
      <root>/<job_id>.worker/blobs/<n>     a run's groups of files, staged for upload
      <root>/<job_id>.worker/fetched/<n>   command logs fetched for a resume, before `commands/`
  """

  alias ForgeCore.{Document, Proposal, Workflow}
  alias ForgeCore.Job.Spec
  alias ForgeWorker.{Log, Names}

  require Logger

  # A page's entry, and the one name a page's file may not take (`docs/design/pages.md`).
  @page_entry "index.html"
  @page_library "forge-page.js"

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @doc """
  Prepares the directory for `spec` under `root` and returns its path. On a first run it is
  created; with `resume: true` the spec and inputs are refreshed while `out/`, earlier
  transcripts and the harness home are kept, so nothing the job already produced is lost.

  A cold start clears `out/`. The directory is keyed by job id, and a job re-queued after
  its node died keeps that id, so without this the new run would inherit the dead run's
  outputs and `collect/2` would decide an outcome on documents this run never wrote.

  `:backlog` is the project's tickets as the platform composed them at assignment, written to
  `tickets/`. It is rewritten on every call, resume included, for the same reason the platform
  documents are: a run that starts today should read what is true today.

  `:changelog` is the text of the changelog for hosted projects, as the platform sent it with the
  assignment, written to `platform/changelog.md` with the compiled-in documents and rewritten on
  every call. Nil writes nothing, so a resume without it removes an earlier one.

  `:command_logs` is `[{file, path}]`: the logs of the commands a parked job invoked, already
  fetched from the store, copied into `commands/` read-only (`docs/design/job-prompt.md`
  § Commands). `commands/`, any `invoke.json` and any `transition.json` are removed on every call
  first — a request left from the run that parked has been acted on, and one read again would be
  run twice.
  """
  @spec prepare(String.t(), Spec.t(), keyword()) :: String.t()
  def prepare(root, %Spec{job_id: job_id} = spec, opts \\ []) do
    check_id!(job_id)
    job_dir = Path.join(root, job_id)
    inputs = Path.join(job_dir, "inputs")
    out = Path.join(job_dir, "out")
    File.rm_rf!(inputs)
    unless Keyword.get(opts, :resume, false), do: File.rm_rf!(out)
    File.mkdir_p!(inputs)
    File.mkdir_p!(out)
    File.mkdir_p!(home_dir(job_dir))
    # Where the harness's stderr is written, before anything is spawned to write it.
    worker_dir!(job_dir)
    write_new!(Path.join(job_dir, "spec.json"), Spec.to_json(spec))
    write_platform_docs(job_dir, Keyword.get(opts, :changelog))
    write_backlog(job_dir, Keyword.get(opts, :backlog), job_id)
    write_replay(job_dir, spec.replay)
    File.rm_rf!(invoke_path(job_dir))
    # A request left by a crashed attempt has not been acted on and must not be read as this
    # start's: a conversation is reopened, and a transition is not idempotent
    # (`docs/design/conversations.md` § Taking a transition).
    File.rm_rf!(transition_path(job_dir))
    write_command_logs(job_dir, Keyword.get(opts, :command_logs, []), job_id)
    place_session(job_dir, Keyword.get(opts, :session))

    Enum.each(spec.inputs, fn input ->
      path = Names.join!(inputs, input.name, :segment)
      File.write!(path, input.content)
      File.chmod!(path, 0o444)
    end)

    job_dir
  end

  # What the platform is and what a workflow may contain, for every job and every conversation.
  # On disk rather than in the prompt: the prompt names the folder, so an agent reads it when the
  # machinery is the question and pays nothing for it when it is not. Rewritten every time, so a
  # resumed run gets the current documents rather than the ones its first attempt was given.
  #
  # **The changelog is the one that is not compiled in.** It is the platform's, handed over in the
  # assignment so that it matches the platform that assigned the job rather than the worker that
  # was built (`docs/design/changelog.md` § Delivery); absent from an assignment that carries none,
  # which is every command's and an older platform's.
  defp write_platform_docs(job_dir, changelog) do
    dir = Path.join(job_dir, "platform")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    docs = ForgeCore.Workflow.platform_docs()
    docs = if is_binary(changelog), do: docs ++ [{"changelog.md", changelog}], else: docs

    Enum.each(docs, fn {name, content} ->
      path = Path.join(dir, name)
      File.write!(path, content)
      File.chmod!(path, 0o444)
    end)
  end

  # Named by the platform, so matched rather than trusted before they become paths: `<n>-<name>.log`,
  # or `entered-<n>-<name>.log` for the batch of the state that sent the ticket here, a name being
  # a command's, which the validator holds to one path segment. The directory is made
  # fresh here, so there is nothing an agent planted in it for a lexical check to miss.
  defp write_command_logs(job_dir, logs, job_id) do
    dir = Path.join(job_dir, "commands")
    File.rm_rf!(dir)

    unless logs == [] do
      File.mkdir_p!(dir)
      Enum.each(logs, &write_command_log(dir, &1, job_id))
    end
  end

  defp write_command_log(dir, {file, source}, job_id) do
    if Regex.match?(~r/\A(entered-)?[0-9]+-[A-Za-z0-9][A-Za-z0-9._-]*\.log\z/, file) do
      target = Path.join(dir, file)
      File.cp!(source, target)
      File.chmod!(target, 0o444)
    else
      Log.line("commands.unwritten", :warning, "refusing a command's log named #{inspect(file)}",
        job_id: job_id
      )
    end
  end

  @doc """
  Raises unless `job_id` is a UUID. It becomes a directory name under the worker's root, and one
  the platform got wrong — or `../x` — would be a directory somewhere else.
  """
  @spec check_id!(String.t()) :: :ok
  def check_id!(job_id) do
    if Regex.match?(@uuid, job_id),
      do: :ok,
      else: raise(ArgumentError, "job id must be a UUID, got #{inspect(job_id)}")
  end

  @doc "Where an agent writes the commands it asks to run (`docs/design/commands.md`)."
  @spec invoke_path(String.t()) :: String.t()
  def invoke_path(job_dir), do: Path.join(job_dir, "invoke.json")

  @doc """
  What the agent asked to run, read from `invoke.json` and then removed: `:none` when it asked for
  nothing, `{:ok, invocations}` as `%{"command" => name, "args" => [string]}`, or `{:error, reason}`
  for a file that is there but is not a list of them — which is reported rather than dropped, so
  the agent hears why nothing ran (`docs/design/commands.md` § How an agent invokes).

  Read as `out/` is read (`read_text/2`): one open, the handle's owner and type checked, a size cap.
  """
  @spec invocations(String.t()) :: :none | {:ok, [map()]} | {:error, String.t()}
  def invocations(job_dir), do: invocations(job_dir, owner(job_dir))

  @doc false
  def invocations(job_dir, owner) do
    path = invoke_path(job_dir)

    case File.lstat(path) do
      {:error, :enoent} ->
        :none

      {:ok, _stat} ->
        read = read_text(path, owner)
        File.rm_rf(path)

        with {:ok, raw} <- read,
             {:ok, decoded} <- decode_invocations(raw) do
          {:ok, decoded}
        else
          {:error, reason} -> {:error, "invoke.json " <> reason}
        end

      {:error, reason} ->
        {:error, "invoke.json is unreadable: #{inspect(reason)}"}
    end
  end

  defp decode_invocations(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) and list != [] ->
        list
        |> Enum.map(&invocation/1)
        |> Enum.reduce_while({:ok, []}, fn
          {:ok, entry}, {:ok, acc} -> {:cont, {:ok, acc ++ [entry]}}
          {:error, reason}, _acc -> {:halt, {:error, reason}}
        end)

      {:ok, _other} ->
        {:error, "must be a non-empty JSON array of {\"command\": …, \"args\": […]}"}

      {:error, _reason} ->
        {:error, "is not valid JSON"}
    end
  end

  defp invocation(%{"command" => command} = entry) when is_binary(command) and command != "" do
    case Map.get(entry, "args", []) do
      args when is_list(args) ->
        if Enum.all?(args, &is_binary/1),
          do: {:ok, %{"command" => command, "args" => args}},
          else: {:error, "has arguments that are not strings for #{inspect(command)}"}

      _other ->
        {:error, "has args that are not a list for #{inspect(command)}"}
    end
  end

  defp invocation(_entry), do: {:error, "has an entry with no command name"}

  @doc """
  Where a conversation asks the platform to move its ticket (`docs/design/conversations.md`
  § Taking a transition).
  """
  @spec transition_path(String.t()) :: String.t()
  def transition_path(job_dir), do: Path.join(job_dir, "transition.json")

  @doc """
  What the conversation asked of its ticket, read from `transition.json` and then removed:
  `:none` when it asked for nothing, `{:ok, request}` as `%{"to" => state}` or
  `%{"decision" => "approved" | "rejected"}`, each optionally with a `"comment"`, or
  `{:error, reason}` for a file that is there and is not one of those — reported rather than
  dropped, so the agent hears why nothing moved.

  Read and removed exactly as `invocations/1` is, and for the same reason: a request acted on
  once must not be read again by the next turn.
  """
  @spec transition_request(String.t()) :: :none | {:ok, map()} | {:error, String.t()}
  def transition_request(job_dir), do: transition_request(job_dir, owner(job_dir))

  @doc false
  def transition_request(job_dir, owner) do
    path = transition_path(job_dir)

    case File.lstat(path) do
      {:error, :enoent} ->
        :none

      {:ok, _stat} ->
        read = read_text(path, owner)
        File.rm_rf(path)

        with {:ok, raw} <- read,
             {:ok, decoded} <- decode_transition(raw) do
          {:ok, decoded}
        else
          {:error, reason} -> {:error, "transition.json " <> reason}
        end

      # Removed before it is reported, as the readable case is: a file left here would be
      # re-reported by every later turn for ever, since nothing else takes it away.
      #
      # **The removal is an equivalent mutant and no test can catch it.** Nothing reaches this
      # branch: the worker owns the directory, `:enoent` is answered above, and a symlink, a
      # directory and a FIFO are each refused *and* removed by the readable branch. Taking the
      # `File.rm_rf/1` away changes nothing observable, which is why there is no test for it —
      # it is here so that a trigger nobody has found yet cannot turn into a refusal every turn.
      {:error, reason} ->
        File.rm_rf(path)
        {:error, "transition.json is unreadable: #{inspect(reason)}"}
    end
  end

  defp decode_transition(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) -> transition(map)
      {:ok, _other} -> {:error, transition_shape()}
      {:error, _reason} -> {:error, "is not valid JSON"}
    end
  end

  # One or the other, never both: a file naming a target *and* a decision is two different
  # requests, and guessing which was meant is how a ticket moves somewhere nobody asked for.
  defp transition(%{"to" => _to, "decision" => _decision}),
    do: {:error, "names both `to` and `decision`; write one or the other"}

  defp transition(%{"to" => to} = map) when is_binary(to) and to != "",
    do: with(:ok <- commented(map), do: {:ok, kept(map, "to", to)})

  defp transition(%{"decision" => decision} = map) when decision in ["approved", "rejected"],
    do: with(:ok <- commented(map), do: {:ok, kept(map, "decision", decision)})

  defp transition(_map), do: {:error, transition_shape()}

  defp commented(%{"comment" => comment}) when not is_binary(comment),
    do: {:error, "has a comment that is not a string"}

  defp commented(_map), do: :ok

  # Only the keys the platform reads, so a file with more in it travels as what it asked for and
  # nothing else.
  defp kept(map, key, value) do
    case Map.get(map, "comment") do
      nil -> %{key => value}
      comment -> %{key => value, "comment" => comment}
    end
  end

  defp transition_shape,
    do:
      ~s(must be one JSON object: {"to": "<state>"} or ) <>
        ~s({"decision": "approved" | "rejected"}, each with an optional "comment")

  # What a reopened conversation had already said, for the new process to read. Removed when the
  # spec carries none: the directory is keyed by job id and outlives a process, so a file left
  # from an earlier start would be a conversation the agent believes it had. Removed before it is
  # written, too, because the last one was left read-only.
  defp write_replay(job_dir, replay) do
    path = Path.join(job_dir, Workflow.replay_file())
    File.rm_rf!(path)
    if is_binary(replay), do: write_readonly(path, replay)
  end

  # The project's tickets and open proposals, laid out as a folder rather than put in the prompt.
  # An unread file costs nothing, which is the whole argument for handing every job the backlog:
  # tokens are the scarce thing here, not disk. See `docs/design/ticket-proposals.md`
  # § Reading the backlog.
  #
  # Rewritten whole each time. A stale file from an earlier composition would be a ticket the
  # agent believes still exists, which is worse than not having the folder at all.
  defp write_backlog(job_dir, nil, _job_id), do: File.rm_rf!(backlog_dir(job_dir))

  defp write_backlog(job_dir, backlog, job_id) when is_map(backlog) do
    dir = backlog_dir(job_dir)
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    write_readonly(Path.join(dir, "index.md"), backlog["index"] || "")

    Enum.each(backlog["tickets"] || [], &write_backlog_entry(dir, &1, job_id))

    case backlog["proposals"] || [] do
      [] ->
        :ok

      proposals ->
        nested = Path.join(dir, Workflow.proposals_dir())
        File.mkdir_p!(nested)
        Enum.each(proposals, &write_backlog_entry(nested, &1, job_id))
    end
  rescue
    # The backlog is context, and context is never worth the job. `prepare/3` is called from
    # `Runner.init/1`, so anything that raises here is a job that never starts — and because the
    # backlog is recomposed identically on every assignment, it would be a job that never starts
    # again either. A name the platform should not have sent is a line in the log, not an outage.
    error ->
      Log.line(
        "backlog.unwritten",
        :warning,
        "could not write the backlog: #{Exception.message(error)}",
        job_id: job_id
      )
  end

  defp backlog_dir(job_dir), do: Path.join(job_dir, Workflow.tickets_dir())

  # The file name arrives over the channel and is joined to a path, so it is expanded and then
  # required to sit directly in the folder — a lexical check, which is *not* the model
  # `File.write!` follows.
  #
  # CLAUDE.md names that gap as the trap, so what closes it here has to be said rather than
  # assumed: `write_backlog/2` does `rm_rf!` then `mkdir_p!` on this directory on every call,
  # so there is no symlink for a lexical check to be wrong about — nothing the agent planted
  # survives into the window, and an entry cannot create a subdirectory to hide one in. The
  # guard is sound because of that, not because `Path.expand` is filesystem-aware. It is not.
  defp write_backlog_entry(dir, %{"file" => file, "content" => content}, job_id)
       when is_binary(file) do
    base = Path.expand(dir)
    path = Path.expand(Path.join(base, file))

    # On Windows the name is also held to Windows' rules, by the join that makes the path
    # (`ForgeWorker.Names`): a backlog file called `nul.md` is refused, not opened as the device.
    with {:ok, _joined} <- Names.join(base, file, :segment),
         true <- Path.dirname(path) == base do
      write_readonly(path, content || "")
    else
      {:error, reason} ->
        Log.line("backlog.unwritten", :warning, "refusing #{inspect(file)}: #{reason}",
          job_id: job_id
        )

      false ->
        Log.line(
          "backlog.unwritten",
          :warning,
          "refusing #{inspect(file)}, which leaves the folder",
          job_id: job_id
        )
    end
  end

  defp write_backlog_entry(_dir, entry, job_id) do
    Log.line(
      "backlog.unwritten",
      :warning,
      "refusing an entry with no file name: #{inspect(entry)}",
      job_id: job_id
    )
  end

  defp write_readonly(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o444)
  end

  @doc """
  Removes job directories under `root` that nothing has touched for `older_than_ms`, and says
  how many went — the worker's own beside each (`worker_dir/1`) counted as one of them.

  Retention rather than lifecycle, and that is the point. A job directory holds the agent's
  private `HOME`, which is where Claude Code keeps the session a resume needs, so it cannot go
  the moment a job ends — and a worker cannot always tell whether a job will be resumed. An age
  is something it can tell. `docs/design/worker-tier.md` § What a machine that never dies
  accumulates says why this exists at all: until a worker could be permanent, the machine's own
  destruction collected these.

  The directory currently in use is never old, because `prepare/3` has just written to it.
  """
  @spec sweep(Path.t(), non_neg_integer()) :: non_neg_integer()
  def sweep(root, older_than_ms) do
    cutoff = System.os_time(:second) - div(older_than_ms, 1000)

    case File.ls(root) do
      {:ok, entries} ->
        # How many bytes each went for, so the disk report can say what this freed
        # (`ForgeWorker.Disk`); a directory that stayed is `false`.
        freed = entries |> Enum.map(&remove_if_stale(Path.join(root, &1), cutoff))
        removed = Enum.reject(freed, &(&1 == false))
        ForgeWorker.Disk.cleaned("jobs", Enum.sum(removed))
        length(removed)

      {:error, _reason} ->
        0
    end
  end

  defp remove_if_stale(path, cutoff) do
    with true <- File.dir?(path),
         {:ok, %File.Stat{mtime: mtime}} <- File.stat(path, time: :posix),
         true <- mtime < cutoff do
      # Only this directory's, and only now that it is known to be stale: this runs when any job
      # ends, and another job's attached files' folder on the same machine is live. A mount left by
      # a worker that was killed would have `rm_rf` walk it and fail on every file; the worker's
      # start has already unmounted those, and this is the second line for one that appeared since.
      ForgeWorker.Attachments.release(path)
      size = ForgeWorker.Disk.size(path)

      # Not the bang form: this runs on the path that reports a job's result, and an unlinkable
      # leftover would take the link process down with it and re-queue the worker's jobs. A
      # directory that will not go away is worth a line in the log and nothing more.
      case File.rm_rf(path) do
        {:ok, _removed} ->
          size

        {:error, reason, file} ->
          Logger.warning("could not sweep #{file}: #{inspect(reason)}")
          false
      end
    else
      _other -> false
    end
  end

  @doc """
  Writes `content` at `path` as a new file, never through what is there.

  Everything in a job directory was the job's while it ran, and this process is more privileged
  than the job's user: a `spec.json` or a `prompt.md` the agent replaced with a link to a file
  outside would have the next run's preparation write over that file. So whatever is at the path
  — a file, a link, a directory — is removed rather than followed, and the file is created
  exclusively. Sound because nothing of the job runs while its directory is prepared: its user
  from the last run is gone, and the next run's has not started.
  """
  @spec write_new!(String.t(), iodata()) :: :ok
  def write_new!(path, content) do
    File.rm_rf!(path)
    # `:exclusive` is an equivalent mutant here: after the removal nothing is at the path, and
    # nothing of the job runs to put one there. Kept so that if something ever does, the write
    # fails rather than follows it.
    File.write!(path, content, [:exclusive])
  end

  @doc """
  Writes `content` at `path` for the job's user alone: removed first, as `write_new!/2` does, and
  created empty and closed to everyone else **before** the content is in it, so that the bytes are
  never in a file another user can open. The job's own user reads it once the slice has handed the
  directory over; nothing else on the machine can.
  """
  @spec write_private!(String.t(), iodata()) :: :ok
  def write_private!(path, content) do
    File.rm_rf!(path)
    File.write!(path, "", [:exclusive])
    File.chmod!(path, 0o600)
    File.write!(path, content)
  end

  # -- the harness session ----------------------------------------------------------------------

  @session_max_bytes 64 * 1024 * 1024

  @doc """
  Copies the harness's session `session_id` out of the job's `HOME` into `target`, for the
  worker to upload (`docs/design/claude-code-events.md` § Resume). Claude Code keeps it as
  `home/.claude/projects/<the working directory>/<session_id>.jsonl`.

  Read the way `out/` is read, because the job arranged every part of that path: each directory
  on the way must be a directory and not a link standing in for one, and the file is opened once
  and the *handle's* owner decides — the job's own user while it runs, root once it has gone and
  nothing is left to swap a path. A session id that is not one is refused before it is a path.
  `:owner` and `:max_bytes` are for a test, as `stage_groups/4`'s are.

  `layout: :rollout` is Codex's: `home/.codex/sessions/<year>/<month>/<day>/rollout-<time>-<thread>.jsonl`,
  found by walking `sessions/` and nowhere else — **`auth.json` and the rest of `.codex/` are
  never looked at, so they cannot leave in a session upload** (`docs/design/codex.md` § Sessions).
  """
  @spec stage_session(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def stage_session(job_dir, session_id, target, opts \\ [])

  def stage_session(job_dir, session_id, target, opts) do
    if Keyword.get(opts, :layout, :projects) == :rollout,
      do: stage_rollout(job_dir, session_id, target, opts),
      else: stage_project_session(job_dir, session_id, target, opts)
  end

  defp stage_rollout(job_dir, session_id, target, opts) do
    owner = Keyword.get_lazy(opts, :owner, fn -> owner(job_dir) end)
    max_bytes = Keyword.get(opts, :max_bytes, @session_max_bytes)

    with :ok <- check_session_id(session_id),
         {:ok, sessions} <- real_dirs(home_dir(job_dir), [".codex", "sessions"]) do
      case find_rollout(sessions, session_id, 4) do
        nil -> {:error, :not_found}
        path -> copy_owned(path, target, owner, max_bytes)
      end
    end
  end

  # Depth-limited, and a link is never followed out of `sessions/`. `list_dir/1` answers nothing for
  # a directory that is a link, so what `rollout_at/3`'s one `lstat` call does for a *directory* is an
  # equivalent mutant (`File.stat` there changes nothing observable); what it does for a *file* is
  # not, and is tested: a link named like a rollout is not one.
  defp find_rollout(dir, session_id, depth) do
    dir
    |> list_dir()
    |> Enum.sort()
    |> Enum.find_value(&rollout_at(Path.join(dir, &1), session_id, depth))
  end

  defp rollout_at(path, session_id, depth) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        if rollout_named?(path, session_id), do: path

      {:ok, %File.Stat{type: :directory}} when depth > 0 ->
        find_rollout(path, session_id, depth - 1)

      _other ->
        nil
    end
  end

  defp rollout_named?(path, session_id) do
    name = Path.basename(path)

    String.starts_with?(name, "rollout-") and
      String.ends_with?(name, "-" <> session_id <> ".jsonl")
  end

  defp stage_project_session(job_dir, session_id, target, opts) do
    owner = Keyword.get_lazy(opts, :owner, fn -> owner(job_dir) end)
    max_bytes = Keyword.get(opts, :max_bytes, @session_max_bytes)

    with :ok <- check_session_id(session_id),
         {:ok, projects} <- real_dirs(home_dir(job_dir), [".claude", "projects"]) do
      projects
      |> list_dir()
      |> Enum.find_value({:error, :not_found}, &session_in(Path.join(projects, &1), session_id))
      |> then(fn
        {:error, reason} -> {:error, reason}
        path -> copy_owned(path, target, owner, max_bytes)
      end)
    end
  end

  # The session's file in one project directory, if that is a directory and the file is there.
  # The file's `lstat` is an equivalent mutant for what can leave the machine: `stat` would pass a
  # link here, and `copy_owned/4` would refuse it by its own `lstat` before opening anything. What
  # it changes is only whether a link ends the search in an error or lets it look further.
  defp session_in(dir, session_id) do
    path = Path.join(dir, session_id <> ".jsonl")

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
      path
    else
      _none -> nil
    end
  end

  @doc """
  Whether the file at `path` is `session_id`'s own session, as far as a file can say: every line
  JSON, and among them a `user` or `assistant` record that names the session and carries
  `parentUuid`, the link Claude Code rebuilds a conversation by.

  A file that is not is not refused by the harness: it starts a session with no memory, handed
  a continuation it cannot continue (`docs/measurements.md` § Session resume). This is what
  stands in front of that.
  """
  @spec session_file?(String.t(), String.t(), atom()) :: boolean()
  def session_file?(path, session_id, layout \\ :projects) do
    with :ok <- check_session_id(session_id),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @session_max_bytes <-
           File.lstat(path) do
      path
      |> File.stream!(:line)
      |> Enum.reduce_while(false, &read_record(&1, &2, session_id, layout))
      |> Kernel.==(true)
    else
      _no -> false
    end
  end

  @doc """
  What the session at `path` had already spent, as the harness will read it: the `totalCostUSD` of
  the last `cost-state` record that names `session_id`, and 0 when there is none, when that
  record's figure is not a positive number, and for any layout but Claude Code's (`:projects`) — Codex's
  total is nil anyway.

  Claude Code appends that record when a process exits (in a conversation, when its stdin closes)
  and starts a resumed run's total from the last one it finds for the session it resumes: **the last,
  not the largest, and a record naming another session carries nothing**
  (`docs/measurements.md` § Session resume, "What a resume carries, and what lets a version read
  another's file"). A file copied
  while its process still runs holds none for that process, which is why this reads the file the
  harness will read and not a figure the worker reported earlier.

  Call it on a file `session_file?/3` has passed: that is where the size is held to its cap.
  """
  @spec session_cost(String.t(), String.t(), atom()) :: number()
  def session_cost(path, session_id, layout \\ :projects)

  def session_cost(_path, _session_id, layout) when layout != :projects, do: 0

  def session_cost(path, session_id, :projects) do
    path
    |> File.stream!(:line)
    |> Enum.reduce(0, fn line, total -> cost_state(line, session_id, total) end)
  end

  # Only a line that can be one is decoded: a session is mostly messages. A record that is not
  # this session's `cost-state` leaves the total as it was; one whose figure is not a positive
  # number sets it to 0, because the harness's own last record is the one that counts.
  defp cost_state(line, session_id, total) do
    with true <- String.contains?(line, "cost-state"),
         {:ok, %{"type" => "cost-state", "sessionId" => ^session_id} = record} <-
           Jason.decode(line) do
      figure_of(record["totalCostUSD"])
    else
      _other_record -> total
    end
  end

  defp figure_of(figure) when is_number(figure) and figure > 0, do: figure
  defp figure_of(_not_a_figure), do: 0

  # Every line a record, or the file is not a session; linked once any record is.
  defp read_record(line, linked, session_id, layout) do
    case Jason.decode(line) do
      {:ok, record} when is_map(record) -> {:cont, linked or linked?(record, session_id, layout)}
      _not_json -> {:halt, :broken}
    end
  end

  # Codex's rollout opens with a `session_meta` record whose payload names the thread.
  defp linked?(%{"type" => "session_meta", "payload" => %{"id" => id}}, session_id, :rollout),
    do: id == session_id

  defp linked?(_record, _session_id, :rollout), do: false

  defp linked?(%{"type" => type, "sessionId" => id} = record, session_id, :projects)
       when type in ["user", "assistant"],
       do: id == session_id and Map.has_key?(record, "parentUuid")

  defp linked?(_record, _session_id, :projects), do: false

  # Put back where the harness looks for it, under the working directory it will run in; this
  # version of Claude Code finds it under any, but the path is the one it would have written.
  # Made fresh here: each directory on the way that is not a directory — a link the job left,
  # which this process would follow — is removed and made again, and the file is written new.
  defp place_session(_job_dir, nil), do: :ok

  # Codex's goes under `.codex/sessions/<today>/`, the layout it writes and finds a thread by.
  defp place_session(job_dir, %{id: session_id, source: source, layout: :rollout}) do
    :ok = check_session_id(session_id)
    now = DateTime.utc_now()
    day = Calendar.strftime(now, "%Y/%m/%d") |> String.split("/")
    dir = fresh_dirs(home_dir(job_dir), [".codex", "sessions" | day])
    stamp = Calendar.strftime(now, "%Y-%m-%dT%H-%M-%S")
    write_new!(Path.join(dir, "rollout-#{stamp}-#{session_id}.jsonl"), File.read!(source))
  end

  defp place_session(job_dir, %{id: session_id, source: source, cwd: cwd}) do
    :ok = check_session_id(session_id)
    dir = fresh_dirs(home_dir(job_dir), [".claude", "projects", project_dir(cwd)])
    write_new!(Path.join(dir, session_id <> ".jsonl"), File.read!(source))
  end

  @doc "The directory name Claude Code keeps a working directory's sessions under."
  @spec project_dir(String.t()) :: String.t()
  def project_dir(cwd), do: String.replace(cwd, ~r/[^A-Za-z0-9]/, "-")

  defp check_session_id(id) when is_binary(id) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]{0,127}\z/, id), do: :ok, else: {:error, :bad_id}
  end

  defp check_session_id(_id), do: {:error, :bad_id}

  defp real_dirs(base, names) do
    Enum.reduce_while([base | names], {:ok, nil}, fn name, {:ok, at} ->
      path = if at, do: Path.join(at, name), else: name

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, path}}
        _other -> {:halt, {:error, {:not_a_directory, path}}}
      end
    end)
  end

  defp fresh_dirs(base, names) do
    Enum.reduce([base | names], nil, fn name, at ->
      path = if at, do: Path.join(at, name), else: name

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} ->
          path

        {:ok, _not_a_directory} ->
          File.rm_rf!(path)
          File.mkdir!(path)
          path

        {:error, :enoent} ->
          File.mkdir!(path)
          path
      end
    end)
  end

  @auth_limit 65_536

  @doc """
  The text of the job's Codex `auth.json`, or `:error` when there is none to trust.

  **A regular file in a real directory**: the job's own user owns this path, and a link in its
  place would have the worker read — as root — whatever it points at and send it on. `lstat` does
  not follow a link, which is the model `File.read/1` would not share, and it is asked of both
  `.codex` and `auth.json`. What this does not close is the gap between the check and the read (a
  swap in between), and a link higher up than `.codex`, which `home` being the worker's own
  directory prevents; the platform's checks (shape, same account, a live run) are what stands
  behind a login that comes back. A file too large to be a login is not one.
  """
  @spec read_auth(String.t()) :: {:ok, String.t()} | :error
  def read_auth(job_dir) do
    dir = Path.join(home_dir(job_dir), ".codex")
    path = Path.join(dir, "auth.json")

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         true <- size <= @auth_limit,
         {:ok, text} <- File.read(path) do
      {:ok, text}
    else
      _other -> :error
    end
  end

  @doc "The harness's private HOME, so its own state lives with the job and not the operator."
  @spec home_dir(String.t()) :: String.t()
  def home_dir(job_dir), do: Path.join(job_dir, "home")

  @doc """
  Reads and parses what the agent wrote under `out/`, against what the spec declared.

  `proposals/` is read too, and is the one thing in `out/` that is neither declared nor
  undeclared: it is reserved, permitted to every job, and required of none
  (`docs/design/ticket-proposals.md` § The files). Leaving it out of `undeclared` is not
  cosmetic — an undeclared output ends the job with `error`, so a job that proposed anything
  would fail for having done so.
  """
  @spec collect(String.t(), Spec.t()) :: %{
          documents: %{String.t() => Document.t()},
          invalid: %{String.t() => [ForgeCore.Error.t()]},
          missing: [String.t()],
          undeclared: [String.t()],
          proposals: %{String.t() => Proposal.t()},
          invalid_proposals: %{String.t() => String.t()}
        }
  def collect(job_dir, %Spec{} = spec), do: collect(job_dir, spec, owner(job_dir))

  # The owner is the job directory's, always; this arity exists so a test can name another and
  # see a file refused for its owner without needing a second Unix user to make one.
  @doc false
  def collect(job_dir, %Spec{} = spec, owner) do
    out = Path.join(job_dir, "out")
    declared = Spec.document_outputs(spec)
    reserved = Workflow.proposals_dir()
    groups = Spec.group_outputs(spec)
    pages = Spec.page_outputs(spec)
    written = out |> list_dir() |> Enum.sort()

    parsed =
      declared
      |> Enum.filter(&(&1 in written))
      |> Map.new(fn name -> {name, read_declared(out, name, owner)} end)

    proposals = collect_proposals(Path.join(out, reserved), owner)

    %{
      documents: for({name, {:ok, doc}} <- parsed, into: %{}, do: {name, doc}),
      invalid: for({name, {:error, errors}} <- parsed, into: %{}, do: {name, errors}),
      # A declared page is missing without its entry, `index.html` (`docs/design/pages.md`); the
      # job's `optional` is what excuses it, decided where a missing document's is.
      missing: (declared -- written) ++ Enum.reject(pages, &page_entry?(out, &1)),
      # A declared group's or page's directory is declared, and its files are `stage_groups/4`'s
      # to read.
      undeclared: (written -- declared) -- [reserved | groups ++ pages],
      proposals: for({name, {:ok, p}} <- proposals, into: %{}, do: {name, p}),
      invalid_proposals: for({name, {:error, why}} <- proposals, into: %{}, do: {name, why})
    }
  end

  # A declared document, read by a path the name is joined into by `Names`: on Windows a declared
  # `nul.md` is an invalid document with the reason, and the device is never opened.
  defp read_declared(out, name, owner) do
    case Names.join(out, name, :segment) do
      {:ok, path} -> read_document(path, owner)
      {:error, reason} -> {:error, [reason]}
    end
  end

  # A page has an entry when `out/<page>/` is a real directory — not a link to one — holding a
  # regular `index.html`. Whose file it is and how big is `stage_groups/4`'s to say, as for any
  # other file of a group; a page whose entry is refused there is refused whole (`Blobs.stage/4`).
  @doc false
  @spec page_entry?(String.t(), String.t()) :: boolean()
  def page_entry?(out, page) do
    with {:ok, folder} <- Names.join(out, page, :segment),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(folder) do
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(folder, @page_entry)))
    else
      _not_a_page -> false
    end
  end

  @doc """
  What a conversation's turn left in `out/` that is a page: every folder holding an `index.html`
  is one, and any other folder (a page without its entry, a name that is not a page name) is
  refused with why. Documents are the files, so folders are neither (`documents/1`).
  `out/proposals/` is the proposals' and is left alone.
  """
  @spec chat_pages(String.t()) :: %{pages: [String.t()], invalid: %{String.t() => String.t()}}
  def chat_pages(job_dir) do
    out = Path.join(job_dir, "out")

    out
    |> folders()
    |> Enum.reduce(%{pages: [], invalid: %{}}, fn name, acc ->
      cond do
        Workflow.document_name_error(name) != nil ->
          %{acc | invalid: Map.put(acc.invalid, name, Workflow.document_name_error(name))}

        not page_entry?(out, name) ->
          %{
            acc
            | invalid:
                Map.put(acc.invalid, name, "is a folder without an #{@page_entry}, so not a page")
          }

        true ->
          %{acc | pages: acc.pages ++ [name]}
      end
    end)
  end

  # The real folders of `out/`, sorted, `proposals/` excepted. A link to a folder is not one.
  defp folders(out) do
    out
    |> list_dir()
    |> Kernel.--([Workflow.proposals_dir()])
    |> Enum.filter(&real_folder?(out, &1))
    |> Enum.sort()
  end

  defp real_folder?(out, name) do
    with {:ok, folder} <- Names.join(out, name, :segment),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(folder) do
      true
    else
      _not_a_folder -> false
    end
  end

  @doc """
  Copies the files of each declared group out of `out/<group>/` into `staging`, a directory only
  the worker writes, and says which could not be kept and why (`docs/design/job-prompt.md`
  § Groups of files). Returns `%{staged: [{artifact_name, path}], invalid: %{name => reason}}`.

  Each file is read the way `out/` always is (`read_text/2`, less the text): opened once, and the
  *handle's* stat decides — a regular file the job owns, no larger than `:max_bytes` — and the
  copy is made through that handle, so what is uploaded is what was checked. A group's count is
  capped at `:max_files`; a name that is not an artifact name is refused, not rewritten.

  `:pages`, the names among `groups` that are pages, adds the one name a page's file may not have:
  `forge-page.js` is the platform's library and is served in its place (`docs/design/pages.md`).
  Staged the same way and under the same limits otherwise, so a page and a group of one run count
  from the one `staging` without a collision.
  """
  @spec stage_groups(String.t(), [String.t()], String.t(), keyword()) :: %{
          staged: [{String.t(), String.t()}],
          invalid: %{String.t() => String.t()}
        }
  def stage_groups(job_dir, groups, staging, opts \\ []) do
    owner = Keyword.get_lazy(opts, :owner, fn -> owner(job_dir) end)

    limits = %{
      max_bytes: Keyword.fetch!(opts, :max_bytes),
      max_files: Keyword.fetch!(opts, :max_files),
      pages: Keyword.get(opts, :pages, [])
    }

    groups
    |> Enum.reduce(%{staged: [], invalid: %{}, n: 0}, fn group, acc ->
      case Names.join(Path.join(job_dir, "out"), group, :segment) do
        {:ok, dir} -> stage_group(dir, group, staging, owner, limits, acc)
        {:error, reason} -> refuse(acc, Workflow.member(group, "*"), reason)
      end
    end)
    |> Map.delete(:n)
  end

  defp stage_group(dir, group, staging, owner, limits, acc) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        dir
        |> list_dir()
        |> Enum.sort()
        |> Enum.with_index()
        |> Enum.reduce(acc, &stage_entry(&1, &2, dir, group, staging, owner, limits))

      # Not there: a group with nothing in it this time, which is allowed.
      {:error, _reason} ->
        acc

      {:ok, %File.Stat{type: type}} ->
        refuse(acc, Workflow.member(group, "*"), "must be a directory, not a #{describe(type)}")
    end
  end

  defp stage_entry({file, index}, acc, dir, group, staging, owner, limits) do
    name = Workflow.member(group, file)

    joined = Names.join(dir, file, :segment)

    cond do
      match?({:error, _reason}, joined) ->
        refuse(acc, name, elem(joined, 1))

      not Workflow.valid_name?(file) ->
        refuse(
          acc,
          name,
          "is not a name: letters, digits, . _ -, starting with one of the first two"
        )

      file == @page_library and group in limits.pages ->
        refuse(
          acc,
          name,
          "is the platform's own library; it is served in place of a file of that name"
        )

      index >= limits.max_files ->
        refuse(acc, name, "is one more than the #{limits.max_files} files a group may keep")

      true ->
        stage_file(elem(joined, 1), name, staging, owner, limits, acc)
    end
  end

  defp refuse(acc, name, reason), do: %{acc | invalid: Map.put(acc.invalid, name, reason)}

  defp stage_file(path, name, staging, owner, limits, acc) do
    target = Path.join(staging, Integer.to_string(acc.n + 1))

    case copy_owned(path, target, owner, limits.max_bytes) do
      :ok -> %{acc | staged: acc.staged ++ [{name, target}], n: acc.n + 1}
      {:error, reason} -> refuse(acc, name, reason)
    end
  end

  # The same guard as `read_text/2`: `lstat` names a link as a link and keeps a FIFO from being
  # opened at all, and then the handle's own stat decides, because the job is alive to swap the
  # path between the two.
  #
  # The stat's `size <= max_bytes` and the copy's own cap (`copy_chunks/4`) are each an equivalent
  # mutant for a file that does not change: either refuses it with the same words. They differ for
  # a file still being appended to, which is past the stat by the time it is read — the copy's cap
  # is the one that holds then, and no test can arrange a file growing mid-copy.
  #
  # The handle's `type: :regular` is out of a test's reach for the reason `read_open/2` gives: only
  # something swapped in between the `lstat` and the open arrives as anything else.
  defp copy_owned(path, target, owner, max_bytes) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        with {:ok, info} <- :file.read_file_info(io),
             %File.Stat{type: :regular, uid: ^owner, size: size} when size <= max_bytes <-
               File.Stat.from_record(info) do
          File.mkdir_p!(Path.dirname(target))
          copy_handle(io, target, max_bytes)
        else
          %File.Stat{type: :regular, uid: ^owner} ->
            {:error, "is larger than #{max_bytes} bytes"}

          %File.Stat{type: :regular, uid: uid} ->
            {:error, "must be the job's own file, not one owned by uid #{uid}"}

          %File.Stat{type: type} ->
            {:error, "must be a regular file, got #{type}"}

          {:error, reason} ->
            {:error, "unreadable: #{inspect(reason)}"}
        end
      after
        :file.close(io)
      end
    else
      {:ok, %File.Stat{type: type}} -> {:error, "must be a regular file, got #{type}"}
      {:error, reason} -> {:error, "unreadable: #{inspect(reason)}"}
    end
  end

  # Capped as it is copied, not only by the stat: a file the job is still appending to is read no
  # further than the cap.
  defp copy_handle(io, target, max_bytes) do
    {:ok, out} = :file.open(target, [:write, :binary, :raw])

    try do
      copy_chunks(io, out, 0, max_bytes)
    after
      :file.close(out)
    end
  end

  defp copy_chunks(io, out, copied, max_bytes) do
    case :file.read(io, 1024 * 1024) do
      :eof ->
        :ok

      {:ok, chunk} when copied + byte_size(chunk) > max_bytes ->
        {:error, "is larger than #{max_bytes} bytes"}

      {:ok, chunk} ->
        :ok = :file.write(out, chunk)
        copy_chunks(io, out, copied + byte_size(chunk), max_bytes)

      {:error, reason} ->
        {:error, "unreadable: #{inspect(reason)}"}
    end
  end

  @doc """
  Just the proposals, for a caller with no spec to collect against.

  A conversation has no declared outputs and no outcome, so `collect/2` has nothing to do for
  it — but it may still propose, and its proposals have to be reported every turn rather than at
  the end: `out/` is not committed, and a conversation that loses its worker loses what is only
  there (`docs/design/conversations.md` § Lifetime).
  """
  @spec proposals(String.t()) :: %{
          proposals: %{String.t() => Proposal.t()},
          invalid_proposals: %{String.t() => String.t()}
        }
  def proposals(job_dir), do: proposals(job_dir, owner(job_dir))

  @doc false
  def proposals(job_dir, owner) do
    collected = collect_proposals(Path.join([job_dir, "out", Workflow.proposals_dir()]), owner)

    %{
      proposals: for({name, {:ok, p}} <- collected, into: %{}, do: {name, p}),
      invalid_proposals: for({name, {:error, why}} <- collected, into: %{}, do: {name, why})
    }
  end

  @doc """
  What a conversation wrote in `out/` besides its proposals: every file there, as text, and the
  ones that cannot be documents with the reason.

  A conversation declares nothing, so there is nothing to collect against — every file it leaves
  in `out/` is a document it means to keep, and it is reported every turn for the reason
  `proposals/1` is (`docs/design/conversations.md` § Commits). Held to a workflow job's rules
  where they apply: a name the platform does not keep for itself
  (`ForgeCore.Workflow.document_name_error/1`), a regular file, and text. Whether it parses is
  the platform's to decide, where it is recorded — it checks all of this again, since what
  crosses the channel is not a guard.
  """
  @spec documents(String.t()) :: %{
          documents: %{String.t() => String.t()},
          invalid_documents: %{String.t() => String.t()}
        }
  def documents(job_dir), do: documents(job_dir, owner(job_dir))

  @doc false
  def documents(job_dir, owner) do
    out = Path.join(job_dir, "out")

    read =
      out
      |> list_dir()
      |> Kernel.--([Workflow.proposals_dir()])
      # A real folder is a page's or an invalid page's (`chat_pages/1`), never a document.
      |> Kernel.--(folders(out))
      |> Map.new(&{&1, read_output(out, &1, owner)})

    %{
      documents: for({name, {:ok, raw}} <- read, into: %{}, do: {name, raw}),
      invalid_documents: for({name, {:error, why}} <- read, into: %{}, do: {name, why})
    }
  end

  # The name first, so a file that could never be recorded is not read at all.
  defp read_output(out, name, owner) do
    with nil <- Workflow.document_name_error(name),
         {:ok, path} <- Names.join(out, name, :segment) do
      read_text(path, owner)
    else
      reason when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # Everything in `out/proposals/`, readable or not. A proposal the platform cannot use is
  # reported with its reason rather than skipped: it is a person's to look at, and dropping it
  # silently is the failure this whole path exists to avoid.
  defp collect_proposals(dir, owner) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        dir
        |> list_dir()
        |> Enum.sort()
        |> Map.new(fn file -> {file, read_proposal(Path.join(dir, file), owner)} end)

      # Not there: a job that proposed nothing, the ordinary case.
      {:error, _reason} ->
        %{}

      # Anything else — a regular file called `proposals`, or a symlink standing in for the
      # directory — is reported rather than mistaken for one, and never listed.
      {:ok, %File.Stat{type: type}} ->
        reason = unusable("proposals must be a directory, not a #{describe(type)}", nil)
        %{Workflow.proposals_dir() => {:error, reason}}
    end
  end

  defp describe(:regular), do: "file"
  defp describe(type), do: to_string(type)

  # A proposal the platform cannot use comes back with **the text as well as the reason**, so
  # the platform can keep what the agent wrote rather than only what was wrong with it. Dropping
  # the text is the drop `docs/design/ticket-proposals.md` § Malformed degrades, never drops
  # exists to forbid, and reporting a filename and an error message is not keeping it.
  #
  # `raw` is nil where there is no text to keep — a symlink, a directory, an unreadable file,
  # bytes that are not text.
  defp read_proposal(path, owner) do
    case read_text(path, owner) do
      {:ok, raw} ->
        case Proposal.parse(raw) do
          {:ok, proposal} -> {:ok, proposal}
          {:error, errors} -> {:error, unusable(ForgeCore.Error.format(errors), raw)}
        end

      {:error, reason} ->
        {:error, unusable("a proposal " <> reason, nil)}
    end
  end

  defp unusable(reason, raw), do: %{"reason" => reason, "raw" => raw}

  defp read_document(path, owner) do
    case read_text(path, owner) do
      {:ok, raw} -> Document.parse(raw)
      {:error, reason} -> {:error, [ForgeCore.Error.new("", "output " <> reason)]}
    end
  end

  # Every reader of `out/` reads through this, so what an agent may leave there is one rule.
  #
  # **What is read is decided by the file actually opened, not by a path.** The agent owns the
  # job directory, so every name under it is the agent's to rearrange — `out` itself can be a
  # symlink to `/etc`, and `lstat` of `out/<name>` checks only the last component, following
  # every one before it. And this process is the worker manager, a more privileged Unix user than
  # the transient one the agent runs as: whatever it reads through a path the agent arranged is
  # a file the agent could not read itself, published as an artifact. A check on the path and a
  # read of the path are also two steps, and a conversation's agent is alive between them.
  #
  # So the file is opened once, and the *handle's* own stat decides: a regular file, owned by the
  # owner of the job directory — the job's own Unix user, fresh per job, which owns nothing
  # outside it — and no larger than a document is. A symlink to someone else's file, a
  # directory swapped in for `out`, a file swapped in between the check and the read: each opens
  # something the job's user does not own, and is refused. The same model as the read, because
  # it is the read. (A hard link to another user's file is the one shape this could not tell
  # apart, and `fs.protected_hardlinks` — on by default — refuses to make one.)
  #
  # The `lstat` in front is not the guard. It keeps a FIFO from being opened at all, which would
  # block this process until something wrote to it, and it names a symlink as a symlink.
  #
  # And only text (`ForgeCore.Document.text?/1`). Bytes that are not UTF-8 cannot be encoded
  # into the JSON the result or the turn travels in, so one file of them failed the whole message
  # — every other document, the outcome, the cost — and a NUL fails the transaction that stores
  # it the same way on the platform.
  defp read_text(path, owner) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        read_open(io, owner)
      after
        :file.close(io)
      end
    else
      {:ok, %File.Stat{type: type}} -> {:error, "must be a regular file, got #{type}"}
      {:error, reason} -> {:error, "unreadable: #{inspect(reason)}"}
    end
  end

  # `type: :regular` on the handle is out of a test's reach: only something swapped in between
  # the lstat above and the open gets here as anything else, and of those a directory is already
  # refused by the open (`:eisdir`) and a FIFO blocks inside it. What it still stops is a device
  # node the job's user owns, made in that gap.
  defp read_open(io, owner) do
    with {:ok, info} <- :file.read_file_info(io),
         %File.Stat{type: :regular, uid: ^owner} <- File.Stat.from_record(info),
         {:ok, raw} <- read_capped(io) do
      case Document.text_error(raw) do
        nil -> {:ok, raw}
        reason -> {:error, reason}
      end
    else
      %File.Stat{type: :regular, uid: uid} ->
        {:error, "must be the job's own file, not one owned by uid #{uid}"}

      %File.Stat{type: type} ->
        {:error, "must be a regular file, got #{type}"}

      {:error, reason} ->
        {:error, "unreadable: #{inspect(reason)}"}
    end
  end

  # One byte past the cap and no further: enough for `Document.text_error/1` to see that the file
  # is too large without reading all of a file that may still be growing.
  defp read_capped(io) do
    case :file.read(io, Document.max_bytes() + 1) do
      :eof -> {:ok, ""}
      result -> result
    end
  end

  # Who the job is: the owner of its directory. The directory's parent is the worker's, so the
  # agent can replace what is inside the job directory but not the directory itself. The `nil`
  # for a missing directory is an equivalent mutant: nothing under it can be listed either, so no
  # file is ever compared with it.
  defp owner(job_dir) do
    case File.lstat(job_dir) do
      {:ok, %File.Stat{uid: uid}} -> uid
      {:error, _reason} -> nil
    end
  end

  # A directory's entries, if it is one, and not through a symlink standing in for it, whose
  # listing would be a way to learn the names in a directory the agent cannot read. **Not
  # airtight:** the check and the listing are two calls by path, and an agent swapping `out` for
  # a link between them is listed through it — Erlang cannot list a directory it holds open. What
  # that leaks is names, reported as refused entries: every file is read through a handle whose
  # owner is checked (`read_open/2`), so no content crosses.
  defp list_dir(dir) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, names} <- File.ls(dir) do
      names
    else
      _not_a_directory -> []
    end
  end

  @spec prompt_path(String.t()) :: String.t()
  def prompt_path(job_dir), do: Path.join(job_dir, "prompt.md")

  @doc """
  The worker's own directory for a job, beside the job directory rather than inside it: what the
  worker writes and later reads back or uploads — a run's transcript, a command's log, the groups
  of files staged for upload, the logs fetched for a resume.

  **Not inside the job directory, because the job's Unix user owns that** and can replace any
  name in it with a link. This process runs as a more privileged user, so a transcript uploaded
  from `<job_dir>/transcript-1.jsonl` could be `/etc/forge-worker.env` by the time it is read —
  the threat `read_text/2` answers for `out/`, arriving by a file the worker wrote itself. Here
  the job cannot reach at all: the parent is the worker's, and this is made mode 0700.

  Swept with the job directories (`sweep/2`), which is also what collects a stage the link never
  uploaded because the job failed between the two.
  """
  @spec worker_dir(String.t()) :: String.t()
  def worker_dir(job_dir), do: job_dir <> ".worker"

  @doc "`worker_dir/1`, made if it is not there yet and closed to every other user."
  @spec worker_dir!(String.t()) :: String.t()
  def worker_dir!(job_dir) do
    dir = worker_dir(job_dir)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @doc "Where a run's groups of files are staged for upload (`ForgeWorker.Job.Blobs`)."
  @spec blobs_dir(String.t()) :: String.t()
  def blobs_dir(job_dir), do: Path.join(worker_dir(job_dir), "blobs")

  @doc "Where a carried session is fetched to, and staged for upload, in the worker's own directory."
  @spec session_dir(String.t()) :: String.t()
  def session_dir(job_dir), do: Path.join(worker_dir(job_dir), "session")

  @doc "Where the logs a resume is handed are fetched to, before `prepare/3` copies them in."
  @spec fetched_dir(String.t()) :: String.t()
  def fetched_dir(job_dir), do: Path.join(worker_dir(job_dir), "fetched")

  @doc "A fresh transcript path for this run: `transcript-1.jsonl`, `transcript-2.jsonl`, ..."
  @spec new_transcript_path(String.t()) :: String.t()
  def new_transcript_path(job_dir) do
    dir = worker_dir!(job_dir)
    run = dir |> File.ls!() |> Enum.count(&String.starts_with?(&1, "transcript-"))
    Path.join(dir, "transcript-#{run + 1}.jsonl")
  end

  @doc """
  Where the harness's stderr goes: the worker's own directory, not the job's. The shell that
  opens it is the worker's, and the runner reads it back for a failure's reason — so in the job
  directory it was a name the agent could replace with a link, and the next run's shell would
  truncate whatever it pointed at, or the tail would carry any file the worker can read into a
  result the platform shows. The transcript moved out for the same reason.
  """
  @spec stderr_path(String.t()) :: String.t()
  def stderr_path(job_dir), do: Path.join(worker_dir(job_dir), "stderr.log")
end
