defmodule ForgeWorker.Job.Runner do
  @moduledoc """
  Runs one job: lays out the job directory, composes the prompt, starts the harness process
  in the worktree, streams its output as events to a sink, and on exit collects the outputs
  and decides the outcome. One process per running job; it exits when the job does.

  Options:

    * `:spec` (required) - the `ForgeCore.Job.Spec`.
    * `:root` (required) - directory under which the job directory is created.
    * `:worktree` (required) - the checkout the harness runs in.
    * `:sink` - `fn event -> any` called for every harness event, in order. Default: ignore.
    * `:harness` - driver module. Default `ForgeWorker.Harness.ClaudeCode`.
    * `:harness_opts` - passed to the driver's `command/3`.
    * `:wall_clock_ms` - kill after this long. Default one hour.
    * `:grace_ms` - time between SIGTERM and SIGKILL. Default 10 seconds.
    * `:nix_env` - when true and the spec has an `env`, wrap in `nix develop .#env`.
    * `:slice` - how the process is confined (`ForgeWorker.Slice`). Default: the configured
      implementation, which is `Slice.Direct` unless the image says otherwise.
    * `:slice_opts` - the ceiling and share for this job, from the assignment.
    * `:extra_env` - additional `{name, value}` pairs for the process environment.
    * `:secrets` - the job's project secrets, sealed (`ForgeWorker.Job.Secrets`): opened at each
      spawn into the process's environment, never its arguments, and held sealed otherwise.
    * `:backlog` - the project's tickets, as the platform composed them at assignment. Written
      to `tickets/` in the job directory; see `ForgeWorker.Job.Dir.prepare/3`.
    * `:changelog` - the text of the changelog for hosted projects, as the platform sent it at
      assignment. Written to `platform/changelog.md`; see `ForgeWorker.Job.Dir.prepare/3`.
    * `:command_logs` - `[{file, path}]`, the logs of the commands a parked job invoked, copied
      to `commands/` in the job directory; see `ForgeWorker.Job.Dir.prepare/3`.
    * `:head` - the commit the worktree is at, or a function that reads it, which is asked again at a
      swap of credentials, since the agent may have committed since. Named in the continuation a
      resumed run is handed; see `ForgeCore.Prompt.continuation/3`.
    * `:max_corrections` - prompt mode only. How many times a run whose outputs could not be
      accepted is resumed with the problems listed, before it is reported (§ Correcting the
      outputs in `docs/design/claude-code-events.md`). Default 2.
    * `:start_notice_ms` - how often a harness that has been given its prompt and not yet said it
      started is reported as `job.harness.starting`, with the tail of its stderr. Default two
      minutes.
    * `:start_timeout_ms` - how long it may take before it is stopped as one that never started.
      Default thirty minutes (§ A harness that never starts in
      `docs/design/claude-code-events.md`).
    * `:memory_sample_ms` - how often the slice's reading of the job's memory is taken while the
      process runs (§ Memory in `docs/design/claude-code-events.md`). Default five seconds.
    * `:ask_credential` - `fn request -> any`, called with the request for another credential when
      this run's own is limited and the harness stopped on it (`docs/design/credentials.md` §
      Swapping a credential in place): `%{"ref", "rate_limit", "harness"}`. The answer arrives as a
      `{:credential, ref, credential | nil}` message within `:swap_wait_ms`. Nil: a limited run ends
      as a limited run always did.
    * `:swap_wait_ms` - how long to wait for that answer. Default five minutes.
    * `:hold_prompt` - streaming only. When true nothing is delivered at start: the composed
      prompt waits for the first `send_message/2` and goes down with it, as one message. A
      reopened conversation with nothing waiting to be answered is the case
      (`docs/design/conversations.md` § Lifetime).

  The harness process gets a clean environment: an allowlist of the worker's own variables
  (PATH, locale, proxies, Nix settings), a private HOME inside the job directory, what the
  driver asks for, and `:extra_env`. Nothing else from the worker leaks in. Values marked
  `{:secret, value}` reach the process's environment through a file it loads itself, and through
  no argv, no unit property and no other process's environment (`ForgeWorker.Job.Exec`).
  """

  # Temporary: a runner that exits, normally or not, is never restarted. A job that must run
  # again is re-queued as a pending row and started afresh by the platform, not restarted in
  # place; `Dir.prepare/3` clears `out/` for it, so it never inherits a dead run's outputs.
  use GenServer, restart: :temporary

  import ForgeWorker.Job.Proc, only: [is_handle: 1]

  alias ForgeCore.Job.{Correction, Outcome, Result, Spec}
  alias ForgeCore.Prompt
  alias ForgeCore.RateLimit
  alias ForgeCore.Usage
  alias ForgeWorker.Host
  alias ForgeWorker.Job.{Dir, Exec, Memory, Meter, Proc, Session}
  alias ForgeWorker.Log

  require Logger

  @default_max_corrections 2
  @default_swap_wait_ms :timer.minutes(5)
  @default_start_notice_ms :timer.minutes(2)
  @default_start_timeout_ms :timer.minutes(30)
  @default_memory_sample_ms :timer.seconds(5)
  # The tail of stderr a `starting` event carries: enough for `nix develop`'s last lines.
  @stderr_tail_bytes 2048
  # How long a conversation waits on a runner still setting up before the call gives up. The
  # default five seconds is shorter than making a slice can take, and a call that times out
  # takes the conversation with it.
  @call_timeout :timer.minutes(1)
  @default_wall_clock_ms :timer.hours(1)
  @default_grace_ms :timer.seconds(10)
  @eof_grace_ms :timer.seconds(5)
  # How long a finished prompt-mode run keeps its result for a caller who has not asked yet.
  @hold_ms :timer.seconds(5)
  @max_line 4 * 1024 * 1024

  # -- API ----------------------------------------------------------------------------------

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Blocks until the run ends. The runner exits right after replying."
  @spec await(pid(), timeout()) :: {:ok, Result.t()}
  def await(pid, timeout \\ :infinity), do: GenServer.call(pid, :await, timeout)

  @doc "Asks the runner to stop the harness. The result then reports `killed: :operator`."
  @spec cancel(pid()) :: :ok
  def cancel(pid), do: GenServer.cast(pid, :cancel)

  @doc """
  Sends a user message to a streaming harness. `:ok` means written, not answered. A conversation
  calls it only with the harness idle: the worker holds what arrives mid-turn
  (`ForgeWorker.Job.Conversation`), because the harness's own queue folds a message into the turn
  running and echoes it late (`docs/design/conversations.md` § Turns).

  `{:error, :closed}` when the handle is closed, which is a conversation whose machine was lost
  rather than a message worth retrying. A harness that has ended while its port is still open
  takes the write (`ForgeWorker.Job.Proc.write/2`).
  """
  @spec send_message(pid(), String.t()) :: :ok | {:error, :closed | :unsupported}
  def send_message(pid, text) when is_binary(text),
    do: GenServer.call(pid, {:send_message, text}, @call_timeout)

  @doc """
  Ends the turn in flight, leaving the process running. The turn it cuts is reported as
  interrupted rather than as the error the harness calls it.
  """
  @spec interrupt(pid()) :: :ok | {:error, :closed | :unsupported}
  def interrupt(pid), do: GenServer.call(pid, :interrupt, @call_timeout)

  @doc """
  Closes the harness's stdin, which is how a conversation ends: the process sees EOF and exits
  on its own, so nothing is signalled and the last turn is not cut short.
  """
  @spec close(pid()) :: :ok | {:error, :closed | :unsupported}
  def close(pid), do: GenServer.call(pid, :close, @call_timeout)

  # -- lifecycle ----------------------------------------------------------------------------

  @impl true
  def init(opts) do
    spec = Keyword.fetch!(opts, :spec)
    harness = Keyword.get(opts, :harness, ForgeWorker.Harness.ClaudeCode)
    mode = Keyword.get(Keyword.get(opts, :harness_opts, []), :mode, :prompt)

    # Refused here rather than discovered later: a harness that cannot take streaming input
    # starts perfectly well and then ignores every message, which looks like a conversation
    # that has stopped answering. This is the first caller `capabilities/0` has ever had.
    if mode == :streaming and not Map.get(harness.capabilities(), :streaming_input, false) do
      {:stop, {:unsupported, :streaming_input}}
    else
      {state, continue} = start_state(opts, spec, harness, mode)
      {:ok, state, continue}
    end
  end

  defp start_state(opts, spec, harness, mode) do
    # A session to resume is what makes this a continuation of an earlier attempt rather than
    # a fresh one, and so what decides whether `out/` is kept or cleared — for a job resuming its
    # own session. A fork is a new attempt, told its output directory is empty, and a fork run
    # again on the machine that lost it would otherwise inherit what the lost run left. A
    # conversation's documents are collected every turn, so what one left in `out/` has been
    # recorded, and a reopen that resumes its session clears it as a cold reopen always has.
    harness_opts = Keyword.get(opts, :harness_opts, [])
    resume? = Keyword.get(harness_opts, :resume_session) != nil
    fork? = Keyword.get(harness_opts, :fork_session, false)

    # The files people attached, downloaded before anything is written for the agent to read, so
    # that what the manifest names is in the folder: a file that would not download is told to
    # the agent as not received (`docs/design/attachments.md` § The folder).
    spec =
      ForgeWorker.Attachments.prepare(
        Keyword.fetch!(opts, :root),
        spec,
        Keyword.get(opts, :attachments)
      )

    job_dir =
      Dir.prepare(Keyword.fetch!(opts, :root), spec,
        resume: resume? and not fork? and spec.kind != :chat,
        backlog: Keyword.get(opts, :backlog),
        changelog: Keyword.get(opts, :changelog),
        command_logs: Keyword.get(opts, :command_logs, []),
        session: Keyword.get(opts, :session)
      )

    # Forge's MCP server, written into the job's home for the harness to read, before the slice
    # hands the directory to the job's user (`ForgeWorker.Job.Mcp`). A run given no `:mcp` — a
    # command, a machine with no platform — has none, and an earlier run's file is removed.
    ForgeWorker.Harness.prepare(harness, spec, job_dir, harness_opts)

    # Held, the prompt is composed when the message it opens with arrives, and written then:
    # `prompt.md` is the prompt as the harness was given it, and until then it has been given
    # nothing.
    #
    # `mode == :streaming` is an equivalent mutant: its only caller that holds is
    # `ForgeWorker.Job.Conversation`, which always runs streaming, and a workflow job's runner is
    # never passed `:hold_prompt`. Kept because in `:prompt` mode the shell redirects stdin from
    # `prompt.md`, and a held prompt is one that file was never written for.
    hold = mode == :streaming and Keyword.get(opts, :hold_prompt, false)

    unless hold,
      do: Dir.write_new!(Dir.prompt_path(job_dir), prompt(spec, job_dir, resume?, opts))

    transcript_path = Dir.new_transcript_path(job_dir)

    state = %{
      spec: spec,
      job_dir: job_dir,
      harness: harness,
      mode: mode,
      owner: Keyword.get(opts, :owner),
      sink: Keyword.get(opts, :sink, fn _ -> :ok end),
      grace_ms: Keyword.get(opts, :grace_ms, @default_grace_ms),
      port: nil,
      buffer: "",
      transcript_path: transcript_path,
      transcript: File.open!(transcript_path, [:write, :binary]),
      # What the harness reads its stdin from in prompt mode. A correction writes its own file
      # beside the first, so the prompt the job was given is still there to read afterwards.
      prompt_path: Dir.prompt_path(job_dir),
      # The options the process was spawned with, kept for a correction to spawn the next — behind
      # a function, because they carry the git token (`{:secret, …}` in `:extra_env`), and a value
      # in this state is a value in every crash report and `:sys.get_state/1` of this process. A
      # closure prints as a function. The credential is kept the same way for the same reason
      # (`ForgeWorker.Job.Credential.put/3`).
      spawn_opts: fn -> opts end,
      # The process this is: it goes up on every spawn, and tags what a process's own timers send
      # (`:conclude`, `:force_kill`, `:start_check`, `:sample`) so that a stale one for an earlier
      # process is dropped. **Not the correction round**, which is `corrections` and is counted
      # across a swap of credentials (`docs/design/claude-code-events.md` § A swap's respawn).
      generation: 0,
      corrections: 0,
      max_corrections: Keyword.get(opts, :max_corrections, @default_max_corrections),
      # A swap of credentials (`docs/design/credentials.md` § Swapping a credential in place): the
      # request in flight, nil otherwise; what earlier parts of the run spent, which the budget counts
      # and the result does not report (the platform counted each part at its swap); and the
      # run's own clock.
      ask_credential: Keyword.get(opts, :ask_credential),
      # Whether this run was given a credential at all: one that was not has none to swap.
      credential?: Keyword.get(harness_opts, :credential) != nil,
      # What the turn in flight is answering, as the person said it (a conversation): sent again,
      # whole, after a swap (`docs/design/conversations.md` § A turn a usage limit cut off).
      turn_text: nil,
      swap_wait_ms: setting(opts, :swap_wait_ms, @default_swap_wait_ms),
      swap: nil,
      swaps: 0,
      spent_before: nil,
      secrets: Keyword.get(opts, :secrets),
      started_at: System.monotonic_time(:millisecond),
      wall_clock_ms: Keyword.get(opts, :wall_clock_ms, @default_wall_clock_ms),
      # What the rounds before this one spent, once a correction has run: the result reports the
      # whole job, not its last process.
      prior: nil,
      # What this process has used, counted call by call, and the weighted tokens it may use
      # before forge stops it: a workflow job's budget, or a conversation's `:max_tokens` — what is
      # left of the day (`docs/design/capacity.md` § Stopping a job already running). A correction
      # round starts a new process, so a new meter and what is left of the job's budget.
      meter: Meter.new(),
      harness_state: nil,
      # The digest of the login delivered at spawn, when the credential is one that comes back:
      # the hash and not the value, kept to tell whether Codex rewrote it (`credential_return/1`).
      credential_hash: nil,
      budget_tokens: token_budget(mode, spec, opts),
      # What the session this run resumes carries, which the harness's total starts from: the
      # `cost-state` of the file it was restored from (`Session.baseline/1`). Every round of a job
      # resumes the same session, so each round's total still starts from it and it stays the same
      # for the whole job.
      baseline: Session.baseline(harness_opts),
      start_notice_ms: setting(opts, :start_notice_ms, @default_start_notice_ms),
      start_timeout_ms: setting(opts, :start_timeout_ms, @default_start_timeout_ms),
      memory_sample_ms: setting(opts, :memory_sample_ms, @default_memory_sample_ms),
      # Who hears that this machine's slice supervisor did not answer (`ForgeWorker.Health`).
      health: Keyword.get_lazy(opts, :health, &ForgeWorker.Health.server/0),
      # What the job's memory has done so far, and what has been said about it
      # (`ForgeWorker.Job.Memory`); and what the slice said of the process that last ended.
      memory:
        Memory.new(
          opts |> Keyword.get(:slice_opts, %{}) |> Map.get(:memory_max),
          # The node's, when it set one; `Memory`'s own default otherwise.
          threshold: setting(opts, :memory_pressure_full, nil)
        ),
      ending: nil,
      # When the harness was given something to start on, and so from when its silence counts.
      waiting_since: nil,
      # Stopped because it never started, which is what the result's reason then says.
      stalled: false,
      finished_event: nil,
      started_event: nil,
      rate_limit: nil,
      # Whether the sink has failed yet this run: said once, in the machine's log, rather than
      # once for every event after it.
      sink_failed: false,
      # A conversation produces one of these per turn. `finished_event` is the latest, which is
      # what the result is built from; `turns` is how many there have been, which is what tells
      # a second turn from a first.
      turns: 0,
      hold: hold,
      # What this run was asked to do to its session before its own work: `nil`, or
      # `%{mode: :process | :thread | :unsupported, size: n | nil}` — `:process` when the driver compacts
      # in a process of its own that runs first (`compacting` is then true until it ends), `:thread`
      # when the driver does it inside its own conversation (`ForgeWorker.Harness.Codex`), and
      # `size` the context the platform recorded for the session, which is the report's *before* when
      # the harness gives none. `compacted` is what the harness said it did, once it has:
      # `%{pre, post}`, the context before and after (`docs/design/claude-code-events.md` § Compaction).
      compaction: nil,
      compacting: false,
      compacted: nil,
      # The prompt the run's own work is given, when `prompt_path` is the compaction's.
      # How a held prompt is composed when the first message arrives: as a resume's, if this run
      # resumes, since a reopened conversation resuming its session is told only that it was
      # reopened (`ForgeCore.Prompt.continuation/4`). Only a conversation holds, and its
      # continuation needs the head and nothing else — not the harness options, which carry the
      # credential.
      resume: resume?,
      prompt_opts: [head: Keyword.get(opts, :head)],
      interrupting: nil,
      # A turn is in flight: from a write that began one to the turn's end. An interrupt asked
      # when none is would be written to an idle harness, and Claude Code then labels the *next*
      # turn interrupted (`docs/design/worker-channel.md` § Protocol 15).
      turn_open: false,
      killed: nil,
      # A cancel or the wall clock asked this run to stop — recorded even when `killed` is not,
      # which is a prompt-mode run that had already printed its result (`kill/2`). A run asked to
      # stop is never corrected: it is concluded as killed when a correction would have followed,
      # and `Correction.needed/2` corrects no killed run.
      kill_requested: nil,
      exit_status: nil,
      slice: nil,
      slice_context: nil,
      eof: false,
      waiters: [],
      result: nil
    }

    Process.send_after(
      self(),
      :wall_clock,
      Keyword.get(opts, :wall_clock_ms, @default_wall_clock_ms)
    )

    {plan_compaction(state, harness_opts), {:continue, {:spawn, opts}}}
  end

  # **A start that was told to compact**: `spec.start["way"]` is `"compact"` and the run resumes the
  # session it was handed (`:compact` is put in the options by `ForgeWorker.Link` from the same
  # value). A driver that says `compact: :process` has the compaction run first as a process of its
  # own, fed `/compact` — the run's own prompt is composed when it has ended — and
  # one that says `:thread` does it inside its conversation. A driver that says nothing cannot, and
  # the run ends in `start_failed` rather than running without it (`with_compaction/2`).
  defp plan_compaction(%{mode: :prompt, spec: spec} = state, harness_opts) do
    if Keyword.get(harness_opts, :compact, false) and Keyword.get(harness_opts, :resume_session) do
      mode = Map.get(state.harness.capabilities(), :compact, :unsupported)
      state = %{state | compaction: %{mode: mode, size: start_size(spec)}}

      if mode == :process do
        path = Path.join(state.job_dir, "compact.md")
        Dir.write_new!(path, "/compact\n")
        %{state | compacting: true, prompt_path: path}
      else
        state
      end
    else
      state
    end
  end

  defp plan_compaction(state, _harness_opts), do: state

  defp start_size(%Spec{start: %{"size" => size}}) when is_integer(size) and size >= 0, do: size
  defp start_size(_spec), do: nil

  # An option, else the application's setting, else the default — so a conversation, which starts
  # its runner without naming these, is timed the way the machine is configured to time it.
  defp setting(opts, key, default),
    do: Keyword.get(opts, key, ForgeWorker.Config.get_env(key, default))

  # A run that resumes its session is handed what changed while it was stopped, not the whole
  # prompt again. Chosen from `resume?`, which is `:resume_session` — the value the driver turns
  # into `--resume` — so the prompt and the flag cannot disagree. Whether the session is really
  # there is the harness's to find out: a resume it cannot honour ends before `system/init`, and
  # the platform re-queues the job with no session, which lands in the second clause
  # (`docs/design/job-prompt.md` § The continuation prompt).
  defp prompt(spec, job_dir, true = _resume?, opts) do
    fork = opts |> Keyword.get(:harness_opts, []) |> Keyword.get(:fork_session, false)

    Prompt.continuation(spec, job_dir, resolve_head(Keyword.get(opts, :head)),
      fork: fork,
      os: Host.os()
    )
  end

  defp prompt(spec, job_dir, false = _resume?, _opts),
    do: Prompt.compose(spec, job_dir, os: Host.os())

  # The head is a commit, or a function that reads it now: a swap of credentials names the commit
  # the agent has left, which is not the one the run started on.
  defp resolve_head(head) when is_function(head, 0), do: head.()
  defp resolve_head(head), do: head

  @impl true
  def handle_continue({:spawn, opts}, %{spec: spec, job_dir: job_dir, harness: harness} = state) do
    {executable, args, env} = harness.command(spec, job_dir, Keyword.get(opts, :harness_opts, []))

    # The environment is composed before the slice is made, not after, because a slice that
    # starts the process somewhere else has to be told what it is.
    {plain, secrets} = split_env(env ++ Keyword.get(opts, :extra_env, []) ++ secret_env(opts))
    {secrets_file, secret_env} = Exec.deliver_secrets(job_dir, secrets)

    plain =
      Exec.inherited_env() ++
        Exec.home_env(job_dir) ++
        Exec.memory_env(Keyword.get(opts, :slice_opts)) ++ plain

    case slice(opts, spec, job_dir, plain, secrets_file) do
      {:ok, slice, context} ->
        state = %{state | slice: slice, slice_context: context}

        {:noreply,
         with_attachments(state, opts, fn ->
           spawn_harness(
             state,
             opts,
             Keyword.get(opts, :harness_opts, []),
             {executable, args, secrets_file, secret_env},
             plain
           )
         end)}

      {:error, reason} ->
        {:noreply, conclude_without_starting(state, reason)}
    end
  end

  # The files people attached, shown read-only at `$FORGE_JOB/attachments/`, after the slice has
  # handed the directory to the job's user (a recursive `chown` would walk a mount) and before the
  # process that reads it. A run given no `:attachments` — a platform before them — has no folder.
  defp with_attachments(state, opts, start) do
    case Keyword.get(opts, :attachments) do
      nil ->
        start.()

      _entries ->
        case ForgeWorker.Attachments.start(state.job_dir) do
          :ok -> start.()
          {:error, reason} -> conclude_without_starting(state, reason)
        end
    end
  end

  # The slice is made before the process and removed after it, whatever the outcome: a Unix
  # user left behind is a Unix user left behind on every job this worker ever ran.
  defp slice(opts, %Spec{} = spec, job_dir, plain, secrets_file) do
    slice = Keyword.get(opts, :slice) || ForgeWorker.Slice.impl()

    slice_opts =
      opts
      |> Keyword.get(:slice_opts, %{})
      |> Map.merge(%{
        job_id: spec.job_id,
        worktree: Keyword.fetch!(opts, :worktree),
        job_dir: job_dir,
        env: plain,
        secrets_file: secrets_file
      })

    with {:ok, context} <- slice.prepare(slice_opts), do: {:ok, slice, context}
  end

  # A slice that cannot be made is a job that cannot run: it concludes with nothing started,
  # which `ForgeCore.Job.Outcome` already reads as an error, rather than running unconfined.
  defp conclude_without_starting(state, reason) do
    Log.line("slice.failed", :error, "could not make a slice: #{inspect(reason)}",
      job_id: state.spec.job_id
    )

    send(self(), {:conclude, state.generation})
    state
  end

  defp spawn_harness(
         state,
         opts,
         harness_opts,
         {executable, args, secrets_file, secret_env},
         plain
       ) do
    job_dir = state.job_dir

    port =
      Proc.impl().start(%{
        executable: executable,
        args: args,
        env: plain,
        cwd: Keyword.fetch!(opts, :worktree),
        output: {:lines, @max_line, Dir.stderr_path(job_dir)},
        stdin: stdin(state),
        secrets_file: secrets_file,
        secret_env: secret_env,
        nix_env:
          if(Exec.nix?(state.spec.env, Keyword.get(opts, :nix_env, false)), do: state.spec.env),
        slice: state.slice,
        slice_context: state.slice_context
      })

    # A driver that keeps a conversation of its own says what to write first (`initialize`, for
    # Codex), and that conversation starts again with each process, a correction's included.
    {first, harness_state} = ForgeWorker.Harness.init(state.harness, harness_opts)

    state = %{
      state
      | port: port,
        harness_state: harness_state,
        # Kept across a correction's new process: the login is compared with what this *run* was
        # given, and a round two that started from a refreshed one must not forget round one's.
        credential_hash: state.credential_hash || delivered_hash(harness_opts)
    }

    _ = if IO.iodata_length(first) > 0, do: write(state, first)

    # Read while the process lives, and only then: from its spawn, and from each round's own.
    Process.send_after(self(), {:sample, state.generation}, state.memory_sample_ms)

    # The prompt is composed the same way for both modes and written to the same file; in
    # streaming mode it goes down the pipe as the first message instead of being redirected in.
    case {state.mode, stateful?(state)} do
      {:streaming, _} when state.hold ->
        state

      {:streaming, _} ->
        # The person's words are what a swap sends again, and not the composed prompt: a first turn
        # that was not held is answering the spec's prompt, a swap's own start the cut-off text.
        state
        |> deliver(File.read!(state.prompt_path))
        |> Map.update!(:turn_text, &(&1 || state.spec.prompt))
        |> watch_start()

      # A job on a driver with a conversation of its own is told its prompt as a first message, as
      # a conversation is: there is no stdin redirect to read it from.
      {:prompt, true} ->
        state |> deliver(File.read!(state.prompt_path)) |> watch_start()

      {:prompt, false} ->
        watch_start(state)
    end
  end

  defp stateful?(state), do: ForgeWorker.Harness.stateful?(state.harness)

  # -- the login a run hands back ------------------------------------------------------------------
  #
  # Codex refreshes its login by itself and writes the new tokens back to `auth.json`, and a copy
  # another run refreshed first stops working (`docs/design/codex.md` § Credentials). So what a run
  # leaves of the login it was given comes back: after the process exits, and at the end of every
  # turn of a conversation, `auth.json` is read, and if its digest is not the delivered one it is
  # sealed to this machine's token and this job under a purpose of its own and put in the result or
  # the turn report. The platform decides whether to keep it (`Forge.Credentials.put_renew/3`).

  defp delivered_hash(harness_opts) do
    case harness_opts |> Keyword.get(:credential) |> resolve_credential() do
      {:chatgpt_login, json} when is_binary(json) -> :crypto.hash(:sha256, json)
      _no_login -> nil
    end
  end

  defp resolve_credential(fun) when is_function(fun, 0), do: fun.()
  defp resolve_credential(credential), do: credential

  # Nothing for a run that was not given a login, and nothing for one whose file is as it was left.
  #
  # **One read decides and seals and names the new baseline**: a second read for the baseline could
  # see a file Codex rewrote in between, and the next turn would then compare against a login that
  # was never handed back.
  defp credential_return(%{credential_hash: nil}), do: nil

  defp credential_return(%{credential_hash: delivered} = state) do
    with {:ok, text} <- Dir.read_auth(state.job_dir),
         hash = :crypto.hash(:sha256, text),
         true <- hash != delivered,
         {:ok, token_hash} <- ForgeCore.Job.Credential.token_hash(ForgeWorker.Config.token()) do
      {ForgeCore.Job.Credential.seal(text, token_hash, state.spec.job_id, :return), hash}
    else
      _unchanged_or_unreadable -> nil
    end
  end

  # Once per change: what a turn has handed back is what the next is compared against.
  defp credential_return_once(state) do
    case credential_return(state) do
      nil -> {nil, state}
      {sealed, hash} -> {sealed, %{state | credential_hash: hash}}
    end
  end

  # A correction's process starts from the login the last one left, not the one the run began with:
  # the shell prefix writes whatever it is given over `auth.json`, and a refresh token Codex has
  # already spent is not one it can use again.
  defp carry_login(harness_opts, %{credential_hash: hash} = state) when is_binary(hash) do
    with {:ok, text} <- Dir.read_auth(state.job_dir),
         true <- :crypto.hash(:sha256, text) != hash do
      Keyword.put(harness_opts, :credential, {:chatgpt_login, text})
    else
      _unchanged_or_unreadable -> harness_opts
    end
  end

  defp carry_login(harness_opts, _state), do: harness_opts

  defp put_return(harness, nil), do: harness
  defp put_return(harness, {sealed, _hash}), do: Map.put(harness, "credential_return", sealed)

  # The relay that keeps stdin open is what lets a process be written to after it starts; a job
  # whose driver has a conversation of its own needs it as a conversation does
  # (`ForgeWorker.Job.Proc.Port`, which holds the wrappers).
  defp stdin(state),
    do:
      if(stateful?(state) or state.mode == :streaming,
        do: :pipe,
        else: {:file, state.prompt_path}
      )

  # The job's project secrets, opened here at spawn and only here (`ForgeWorker.Job.Secrets`): the
  # runner's state keeps the sealed form inside `spawn_opts`, and a correction opens them again.
  defp secret_env(opts), do: opts |> Keyword.get(:secrets) |> ForgeWorker.Job.Secrets.env()

  # A variable set to `false` is one the process must not have. On Linux the process starts from
  # nothing (`env -i`), so it is dropped; **on Windows the process inherits the user's whole
  # environment**, and the credential the driver says must be absent (`ANTHROPIC_API_KEY` when an
  # OAuth token is given) is *unset* in it: it stays, as `false`, for `Proc.Windows`.
  @doc false
  @spec split_env([{String.t(), term()}]) :: {[{String.t(), term()}], [{String.t(), String.t()}]}
  def split_env(env) do
    Enum.reduce(env, {[], []}, fn
      {key, false}, {plain, secrets} ->
        if Host.windows?(), do: {plain ++ [{key, false}], secrets}, else: {plain, secrets}

      {key, {:secret, value}}, {plain, secrets} ->
        {plain, secrets ++ [{key, value}]}

      {key, value}, {plain, secrets} ->
        {plain ++ [{key, value}], secrets}
    end)
  end

  # -- calls --------------------------------------------------------------------------------

  @impl true
  def handle_call(:await, from, %{result: nil} = state),
    do: {:noreply, %{state | waiters: [from | state.waiters]}}

  # The run ended before this caller asked, and the runner stayed to hand it over (`:conclude`).
  # Having done that, it has nothing left to do.
  def handle_call(:await, _from, %{result: result} = state),
    do: {:stop, :normal, {:ok, result}, state}

  def handle_call(_request, _from, %{mode: :prompt} = state),
    do: {:reply, {:error, :unsupported}, state}

  # **Nothing is written to a harness whose credential is being swapped**: the conversation holds
  # what arrives, and a message that reached here anyway would be answered by a process about to be
  # ended. A Stop does nothing for the same reason (no turn is open); a close gives the swap up.
  def handle_call({:send_message, _text}, _from, %{swap: %{}} = state),
    do: {:reply, {:error, :swapping}, state}

  def handle_call(:close, _from, %{swap: %{answered: nil}} = state) do
    case cancel_close(state) do
      {:stop, reason, state} -> {:stop, reason, :ok, state}
      {:noreply, state} -> {:reply, :ok, state}
    end
  end

  # The first message to a held prompt carries it: the context and what the person said arrive
  # as one message and are answered in one turn. Composed the way a first start would compose
  # it with this message as its opening, so what a reopened conversation is given differs from
  # a new one's only in what the spec says about the past.
  def handle_call({:send_message, text}, _from, %{hold: true} = state) do
    prompt = prompt(%{state.spec | prompt: text}, state.job_dir, state.resume, state.prompt_opts)
    Dir.write_new!(Dir.prompt_path(state.job_dir), prompt)

    case send_text(state, prompt) do
      {:ok, state} -> {:reply, :ok, watch_start(%{state | hold: false, turn_text: text})}
      {error, state} -> {:reply, error, state}
    end
  end

  def handle_call({:send_message, text}, _from, state) do
    {reply, state} = send_text(state, text)
    {:reply, reply, if(reply == :ok, do: %{state | turn_text: text}, else: state)}
  end

  # **No turn open, no interrupt**: a Stop that reaches the runner just after a `result` would be
  # written to an idle harness, and the turn that follows would be labelled interrupted — no push,
  # and its `transition.json` dropped.
  def handle_call(:interrupt, _from, %{turn_open: false} = state), do: {:reply, :ok, state}

  def handle_call(:interrupt, _from, state) do
    request_id = "forge-" <> Integer.to_string(state.turns + 1)

    {bytes, harness_state} =
      ForgeWorker.Harness.interrupt(state.harness, request_id, state.harness_state)

    state = %{state | harness_state: harness_state}

    # A driver with nothing to interrupt writes nothing, and then there is no interrupt to label
    # the next turn with: the turn that follows is an ordinary one.
    if IO.iodata_length(bytes) == 0 do
      {:reply, :ok, state}
    else
      case write(state, bytes) do
        :ok -> {:reply, :ok, %{state | interrupting: request_id}}
        error -> {:reply, error, state}
      end
    end
  end

  # Closing stdin is the whole of it: the spike measured that the harness exits cleanly on EOF,
  # so there is nothing to signal and a turn in flight is allowed to finish.
  def handle_call(:close, _from, %{port: port} = state) when is_handle(port) do
    {:reply, close_stdin(port), state}
  end

  def handle_call(:close, _from, state), do: {:reply, {:error, :closed}, state}

  @impl true
  def handle_cast(:cancel, %{swap: %{answered: nil}} = state), do: cancel_swap(state)
  def handle_cast(:cancel, state), do: {:noreply, kill(state, :operator)}

  # -- port output --------------------------------------------------------------------------

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> chunk}}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    {:noreply, handle_line(state.buffer <> chunk, %{state | buffer: ""})}
  end

  # The exit status arrives before the last of the output: a final unterminated chunk is only
  # delivered when the pipe closes, which is strictly after the process has gone. `:eof` is the
  # message that says the output is complete, so concluding waits for both. Deferring a hop
  # instead would be a race — a self-sent message is queued immediately, and the trailing chunk
  # has not necessarily been delivered yet.
  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    maybe_conclude(%{state | exit_status: status})
  end

  def handle_info({port, :eof}, %{port: port} = state) do
    maybe_conclude(%{state | eof: true})
  end

  # **Tagged with the round it concludes.** A correction starts a second process in this one, and
  # the backstop `maybe_conclude/1` sets for the first is still in the mailbox: untagged, it would
  # conclude the second round the moment it arrived, before the harness had said anything.
  # **No test reaches the tag**: it needs a first round whose output pipe outlives its exit and a
  # second that is still running when the five-second backstop fires, which is a suite made slow
  # for one clause. Dropping it is a real bug, not an equivalent mutant — keep it.
  # **The compaction process's end** is not the run's: when it compacted, the run's own process
  # starts on the compacted session; when it did not, the run ends as a failed compaction and no
  # second process starts (`compaction_ended/1`). Tagged by the same generation, so a stale timer is
  # dropped the way it is for any process.
  def handle_info(
        {:conclude, gen},
        %{result: nil, swap: nil, generation: gen, compacting: true} = state
      ) do
    state =
      if state.buffer == "", do: state, else: handle_line(state.buffer, %{state | buffer: ""})

    Exec.remove_secrets(state.job_dir)
    compaction_ended(ended(state))
  end

  def handle_info({:conclude, gen}, %{result: nil, swap: nil, generation: gen} = state) do
    state =
      if state.buffer == "", do: state, else: handle_line(state.buffer, %{state | buffer: ""})

    # Every process's end comes here, one that never started included
    # (`conclude_without_starting/2`), so this is the one place its secrets file goes.
    Exec.remove_secrets(state.job_dir)
    state = ended(state)
    result = conclude(state)

    # A run asked to stop whose outputs would have been corrected stopped as it was asked to: it
    # is reported killed, as a run that had not printed its result is, and not as the error its
    # outputs would otherwise have made it.
    result =
      if state.kill_requested && Correction.needed(state.spec, result) != :none,
        do: conclude(%{state | killed: state.kill_requested}),
        else: result

    case correct(state, result) do
      {:ok, state} -> {:noreply, state}
      :none -> swap_or_finish(state, result)
    end
  end

  # **A process that ends while a swap is pending** (a conversation's harness exiting at its limit,
  # or being ended for the swap): its secrets are removed and its ending read, once, and nothing is
  # finished — the answer decides whether it respawns or the chat goes on without it
  # (`swap_answered/2`). One already concluded, or a stale tag, is dropped.
  def handle_info({:conclude, gen}, %{swap: %{exited: false} = swap, generation: gen} = state) do
    state =
      if state.buffer == "", do: state, else: handle_line(state.buffer, %{state | buffer: ""})

    Exec.remove_secrets(state.job_dir)
    state = ended(state)
    state = %{state | swap: %{swap | exited: true}}

    case swap do
      %{respawn_with: credential} when credential != nil -> {:noreply, respawn_swapped(state)}
      %{answered: :gave_up} -> finish_after_swap(state)
      _waiting -> {:noreply, state}
    end
  end

  # The end is reached by more than one road — the exit status and the end of output each ask for
  # it — and a runner holding its result for a late `await/1` (`stop_or_hold/2`) is still here to
  # receive the second. The first conclusion is the one; one for an earlier round is stale.
  def handle_info({:conclude, _gen}, state), do: {:noreply, state}

  # The answer to this run's request. **Only to the ref in flight**: an answer after the wait, or to
  # a request this run no longer has, is dropped, and leaves no live run on a credential the
  # platform may have moved the job to (the platform closes that run when the result names the ref).
  def handle_info({:credential, ref, answer}, %{swap: %{ref: ref, answered: nil}} = state),
    do: swap_answered(state, answer)

  def handle_info({:credential, _ref, _answer}, state), do: {:noreply, state}

  def handle_info({:swap_wait_over, ref}, %{swap: %{ref: ref, answered: nil}} = state),
    do: give_up_swap(state)

  def handle_info({:swap_wait_over, _ref}, state), do: {:noreply, state}

  # Sent only once a result is held, so there is nothing left to wait for.
  def handle_info(:release, state), do: {:stop, :normal, state}

  # **During a swap's wait the run is limited, not timed out**: the clock ending the wait is the run's
  # own, and what the worker reports is the limited run it was when it asked (criterion 10a).
  def handle_info(:wall_clock, %{swap: %{answered: nil}} = state), do: give_up_swap(state)
  def handle_info(:wall_clock, %{result: nil} = state), do: {:noreply, kill(state, :wall_clock)}
  def handle_info(:wall_clock, state), do: {:noreply, state}

  # Tagged with the round, like `:conclude`: one set for a round that then ended must not reach
  # the next round's process.
  def handle_info({:force_kill, gen}, %{port: port, result: nil, generation: gen} = state) do
    Proc.impl().signal(port, "KILL")
    {:noreply, state}
  end

  def handle_info({:force_kill, _gen}, state), do: {:noreply, state}

  # A harness that was given its prompt and has not said it started: say so, with what it wrote
  # to stderr, and stop it once it has had long enough (§ A harness that never starts). Tagged with
  # the round, like `:conclude`, so a correction's process is timed from its own start.
  def handle_info(
        {:start_check, gen},
        %{generation: gen, started_event: nil, result: nil, stalled: false} = state
      )
      when is_handle(state.port) do
    waited = System.monotonic_time(:millisecond) - state.waiting_since
    gave_up = waited >= state.start_timeout_ms

    state =
      emit(
        %{
          type: "starting",
          payload: %{
            waited_s: div(waited, 1000),
            gave_up: gave_up,
            stderr: stderr_tail(state.job_dir),
            # Whether memory is why it has not started: 2026-09-29's first chat could not exec in
            # a ceiling of two bytes, and its `starting` events said nothing but the time.
            memory: Memory.snapshot(reading(state))
          }
        },
        state
      )

    if gave_up do
      Proc.impl().signal(state.port, "TERM")
      Process.send_after(self(), {:force_kill, gen}, state.grace_ms)
      {:noreply, %{state | stalled: true}}
    else
      Process.send_after(self(), {:start_check, gen}, state.start_notice_ms)
      {:noreply, state}
    end
  end

  def handle_info({:start_check, _gen}, state), do: {:noreply, state}

  # Tagged with the round, like the others, and only while its process lives: an exit already
  # reported is a cgroup about to go, and the unit's own last reading says the rest.
  def handle_info(
        {:sample, gen},
        %{generation: gen, result: nil, exit_status: nil, slice: slice} = state
      )
      when slice != nil do
    state = observe(state, slice.memory(state.slice_context))
    Process.send_after(self(), {:sample, gen}, state.memory_sample_ms)
    {:noreply, state}
  end

  # `exit_status: nil` above is an equivalent mutant as far as the suite goes: a sample taken
  # between the exit and the conclusion reads a cgroup about to go, and what it could add the
  # unit's last reading adds anyway. Kept because a run that has ended is not one to watch.

  def handle_info({:sample, _gen}, state), do: {:noreply, state}

  # What an earlier round's process said after its round was concluded — the end of its output
  # arriving after the backstop had already stood in for it. That process is gone. Like the
  # `{:conclude, round}` tag, **no test reaches this**: it needs a round whose output pipe outlives
  # the five-second backstop. Without it the message would match no clause and crash the runner.
  def handle_info({port, _message}, state) when is_handle(port), do: {:noreply, state}

  defp finish(state, result) do
    File.close(state.transcript)
    if state.slice, do: state.slice.cleanup(state.slice_context)
    ForgeWorker.Attachments.release(state.job_dir)

    result =
      result
      |> accumulate(state)
      |> stalled(state)
      |> unstarted(state)
      |> killed_for_memory(state)
      |> with_compaction(state)
      |> stage(state)

    Enum.each(state.waiters, &GenServer.reply(&1, {:ok, result}))

    # A conversation's owner is not blocked on `await/1` — it has been handling turns all
    # along — so the result is sent to it rather than only left for a caller that will never
    # arrive. It goes before the stop, so it is in the mailbox ahead of the exit signal.
    if state.mode == :streaming, do: notify(state, {:ended, state.spec.job_id, result})

    stop_or_hold(%{state | result: result, waiters: []}, state.waiters)
  end

  # -- a harness that never starts ------------------------------------------------------------

  defp watch_start(state) do
    Process.send_after(self(), {:start_check, state.generation}, state.start_notice_ms)
    %{state | waiting_since: System.monotonic_time(:millisecond)}
  end

  # The reason a run stopped for never starting gives, in place of "no result message": that is
  # true and names nothing, and the last line of stderr is usually the thing it was stuck on.
  defp stalled(result, %{stalled: false}), do: result

  defp stalled(result, state) do
    reason = "the harness had not started after #{duration(state.start_timeout_ms)}"
    %{result | reason: with_stderr(reason, state)}
  end

  # **A harness that exited on its own before it said it started** — `systemd-run` giving up on
  # PID 1, a `nix develop` that failed, a binary that is not there — says why the way a stopped
  # one does: with stderr's last line, and not with "no result message", which is true and names
  # nothing. Only one that exited (a status) with no result message and nothing asked it to stop:
  # a resume the harness refused has a result, and its own words are the better reason.
  defp unstarted(
         result,
         %{started_event: nil, finished_event: nil, kill_requested: nil, stalled: false} = state
       )
       when is_integer(state.exit_status) do
    reason = "the harness exited with status #{state.exit_status} before it started"
    %{result | reason: with_stderr(reason, state)}
  end

  defp unstarted(result, _state), do: result

  # **Killed at its ceiling, said in words** rather than as no result message or an exit status
  # (`docs/design/claude-code-events.md` § Memory): a run with no result message, not stopped by
  # this runner, whose unit's last reading says so (`Memory.killed/2`, the one rule a command's
  # reason uses too).
  defp killed_for_memory(
         result,
         %{finished_event: nil, kill_requested: nil, stalled: false} = state
       ) do
    case Memory.killed(state.ending, state.memory.ceiling) do
      nil -> result
      killed -> %{result | reason: "the harness was " <> killed}
    end
  end

  defp killed_for_memory(result, _state), do: result

  # The slice's own lines taken out — `systemd-run`'s summary names nothing — where the slice said
  # what they are; the raw tail where no process ended to ask about.
  defp with_stderr(reason, state) do
    last =
      case state.ending do
        %{last_line: line} -> line
        nil -> state.job_dir |> stderr_tail() |> ForgeWorker.Slice.last_line()
      end

    if last, do: "#{reason}; stderr: #{last}", else: reason
  end

  # **The machine's failure, not the job's**: the slice's supervisor never answered, so the process
  # never ran (`docs/design/worker-tier.md` § How a machine finds out). Said before the run
  # concludes, and synchronously, so the link has stopped listening for this job's ending by the
  # time it arrives.
  defp unreachable(%{unreachable: reason}, health) when is_binary(reason),
    do: ForgeWorker.Health.unreachable(reason, health)

  defp unreachable(_ending, _health), do: :ok

  # -- memory -----------------------------------------------------------------------------------

  defp reading(%{slice: nil}), do: nil
  defp reading(state), do: state.slice.memory(state.slice_context)

  # A reading's events, said in order through the sink like any the harness makes.
  defp observe(state, reading) do
    {memory, events} = Memory.observe(state.memory, reading)

    Enum.reduce(events, %{state | memory: memory}, fn payload, state ->
      emit(%{type: "memory", payload: payload}, state)
    end)
  end

  # What the slice can say of the process that just ended, once, and the unit's last reading run
  # through the watch like any other — so a kill no sample saw is still an event before the result.
  defp ended(%{slice: nil} = state), do: state

  defp ended(state) do
    ending = state.slice.ended(state.slice_context, Dir.stderr_path(state.job_dir))
    unreachable(ending, state.health)
    observe(%{state | ending: ending}, ending.memory)
  end

  defp duration(ms) when ms < 60_000, do: "#{div(ms, 1000)}s"
  defp duration(ms), do: "#{div(ms, 60_000)} minutes"

  defp stderr_tail(job_dir),
    do: ForgeWorker.Slice.tail(Dir.stderr_path(job_dir), @stderr_tail_bytes)

  # -- correcting the outputs -----------------------------------------------------------------

  # A run whose harness ended cleanly but whose outputs could not be accepted is resumed — the same
  # session, the same job directory with `out/` as it was left, the same slice — and told what is
  # wrong, a bounded number of times, before anything is reported
  # (`docs/design/claude-code-events.md` § Correcting the outputs). Only in prompt mode: a
  # conversation has no outputs to accept. Only with a slice, because the next process runs in
  # the one this run was given, and a run whose slice was refused never started.
  defp correct(%{mode: :prompt, slice: slice} = state, %Result{} = result) when slice != nil do
    spent = spent(state, result.harness)

    with {:correct, problems} <- Correction.needed(state.spec, result),
         true <- state.corrections < state.max_corrections,
         session when is_binary(session) <- result.harness["session_id"],
         {:ok, budget} <- Correction.remaining(state.spec, spent) do
      round = state.corrections + 1
      text = Correction.prompt(problems, round, state.max_corrections)

      state =
        emit(
          %{
            type: "correction",
            payload: %{round: round, of: state.max_corrections, problems: problems}
          },
          state
        )

      {:ok, respawn(state, round, session, budget, text, result.harness)}
    else
      _ -> :none
    end
  end

  defp correct(_state, _result), do: :none

  defp respawn(state, round, session, budget, text, harness) do
    path = Path.join(state.job_dir, "correction-#{round}.md")
    Dir.write_new!(path, text)

    opts = state.spawn_opts.()

    harness_opts =
      opts
      |> Keyword.get(:harness_opts, [])
      |> Keyword.put(:resume_session, session)
      # Compacted once, by the process that began the run.
      |> Keyword.delete(:compact)
      |> carry_login(state)

    state = %{
      state
      | corrections: round,
        budget_tokens: budget.tokens,
        prior: add_up(state.prior, harness),
        prompt_path: path
    }

    start_again(state, opts, harness_opts, %{state.spec | budget: budget})
  end

  # **One start for every process after the first**, a correction's and a swap's: the same slice, job
  # directory and session, a new process with its own meter and generation, and the environment
  # composed afresh — every secret, the credential, the git token, the project's — in the file the
  # process loads before it `exec`s the harness, innermost, so not even `nix develop` holds them
  # (`ForgeWorker.Job.Exec`). The file is removed when the process has ended.
  defp start_again(state, opts, harness_opts, spec) do
    {executable, args, env} = state.harness.command(spec, state.job_dir, harness_opts)
    {plain, secrets} = split_env(env ++ Keyword.get(opts, :extra_env, []) ++ secret_env(opts))
    {secrets_file, secret_env} = Exec.deliver_secrets(state.job_dir, secrets)

    plain =
      Exec.inherited_env() ++
        Exec.home_env(state.job_dir) ++
        Exec.memory_env(Keyword.get(opts, :slice_opts)) ++ plain

    state = %{
      state
      | generation: state.generation + 1,
        memory: Memory.new_round(state.memory),
        meter: Meter.new(),
        port: nil,
        buffer: "",
        exit_status: nil,
        eof: false,
        started_event: nil,
        finished_event: nil
    }

    spawn_harness(state, opts, harness_opts, {executable, args, secrets_file, secret_env}, plain)
  end

  # -- swapping a credential in place ---------------------------------------------------------------
  #
  # `docs/design/credentials.md` § Swapping a credential in place. A run whose own credential blocked
  # and whose harness stopped on it asks the platform for another from the pool, and with one starts
  # the harness again in the same job directory and session. Everything the runner keeps for the run
  # as a whole — the clock, the correction rounds, what the budget has gone on — carries across; what
  # is *reported* starts again, because the platform counted each part at its swap.

  # What a part reports to the platform when it asks, of what a result's harness summary holds.
  @reported ~w(usage tokens models cost_usd turns session_id session_cost_usd resumed
               credential_return context_tokens)

  defp swap_or_finish(state, result) do
    case swap_wanted(state, result) do
      :no -> finish(state, result)
      :exhausted -> finish(state, out_of_budget(state, result))
      :ask -> {:noreply, ask(state, result)}
    end
  end

  # A prompt-mode run: it finished in error, nobody stopped it, **its own credential blocks** (by
  # `ForgeCore.RateLimit`, the rule the platform reads the same report by), it has a session to resume
  # and time and budget left. Never one that was asked to stop, and never one without a credential.
  defp swap_wanted(
         %{
           mode: :prompt,
           slice: slice,
           ask_credential: ask,
           credential?: true,
           kill_requested: nil
         } =
           state,
         %Result{status: :finished, killed: nil, outcome: :error} = result
       )
       when slice != nil and is_function(ask, 1) do
    with %DateTime{} <- RateLimit.blocks_until(result.harness["rate_limit"], DateTime.utc_now()),
         # **Never across a compaction that has not happened**: a swap resumes the session without
         # `:compact`, so the work would run on the uncompacted session and the run would then be
         # reported as a failed compaction. The limit ends it as the failure it is, which says so
         # (`with_compaction/2`).
         false <- compaction_pending?(state),
         session when is_binary(session) <- result.harness["session_id"],
         # Replacing `time_left(state) > 0` with `true` is an equivalent mutant as far as a test can
         # say: the run's clock is a timer that kills the run, and the result of a killed run has
         # `killed` set (matched above). What is left is a process that ends in the millisecond
         # before that timer's message is read, a race no test can hold, the timer being the
         # runner's own and not a function the test owns.
         true <- time_left(state) > 0 do
      case Correction.remaining(state.spec, spent(state, result.harness)) do
        {:ok, _left} -> :ask
        :exhausted -> :exhausted
      end
    else
      _not_a_limit_or_no_room -> :no
    end
  end

  defp swap_wanted(_state, _result), do: :no

  defp compaction_pending?(%{compaction: %{}, compacted: nil}), do: true
  defp compaction_pending?(_state), do: false

  defp time_left(state),
    do: state.wall_clock_ms - (System.monotonic_time(:millisecond) - state.started_at)

  # Nothing left of the budget to continue on: the run ends as a run out of budget does, naming the
  # ceiling it ran out of, rather than asking for a credential it could not use.
  defp out_of_budget(state, result) do
    spent = spent(state, result.harness)
    which = if spent.turns >= state.spec.budget.turns, do: :turns, else: :tokens

    %{
      result
      | outcome: :budget_exhausted,
        declared_outcome: nil,
        exhausted: which,
        reason: if(which == :turns, do: "turn budget reached", else: "token budget reached")
    }
  end

  defp ask(state, %Result{} = result) do
    part = accumulate(result, state).harness

    request = %{
      "rate_limit" => part["rate_limit"],
      "harness" => Map.take(part, @reported)
    }

    start_swap(state, request, result, true)
  end

  # Asks, and waits: **the machine is held for it**, up to `:swap_wait_ms` and never past the run's own
  # clock. The request goes out last, after every event the stopped part sent, from this process,
  # so the platform hears them in order (`worker-channel.md` § Protocol 19).
  defp start_swap(state, request, result, exited?) do
    ref = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    request = Map.put(request, "ref", ref)
    state = emit(%{type: "switching", payload: %{state: "asking"}}, state)

    # `min(time_left)` is an equivalent mutant: the `:wall_clock` message ends a wait that is still
    # open (`handle_info(:wall_clock, …)`, tested by sending it), so a wait longer than the clock is
    # ended by the clock either way; this only avoids a timer that outlives the run's own.
    wait = state.swap_wait_ms |> min(time_left(state)) |> max(0)
    timer = Process.send_after(self(), {:swap_wait_over, ref}, wait)

    try do
      state.ask_credential.(request)
    rescue
      # An asker that cannot ask is an answer of none: the wait would only delay the same end.
      _error -> send(self(), {:credential, ref, nil})
    end

    swap = %{
      ref: ref,
      result: result,
      timer: timer,
      exited: exited?,
      answered: nil,
      respawn_with: nil,
      session: swap_session(state, result)
    }

    %{state | swap: swap}
  end

  defp swap_session(_state, %Result{harness: %{"session_id" => session}}), do: session

  defp swap_session(%{finished_event: %{payload: payload}}, nil),
    do: Map.get(payload, :session_id)

  defp swap_session(_state, _result), do: nil

  # The streaming trigger: a turn ended in error, nobody interrupted it, and the window report the
  # harness last gave blocks, with a session to resume. The turn is reported as the turn it is first
  # (`finished/2`), and the request goes after it. Nothing is held and nothing is written until it
  # is answered.
  defp swap_turn(
         %{mode: :streaming, ask_credential: ask, credential?: true, swap: nil} = state,
         event
       )
       when is_function(ask, 1) do
    payload = event.payload

    with true <- payload[:is_error] == true and state.interrupting == nil,
         nil <- state.kill_requested,
         report when is_map(report) <- state.rate_limit,
         %DateTime{} <- RateLimit.blocks_until(window_report(report), DateTime.utc_now()),
         session when is_binary(session) <- payload[:session_id] do
      {:ok, session}
    else
      _no -> :no
    end
  end

  defp swap_turn(_state, _event), do: :no

  defp swap_answered(state, answer) do
    state = cancel_swap_timer(state)

    case answer do
      %{"sealed" => _sealed} = credential -> take_credential(state, credential)
      _none -> swap_none(state)
    end
  end

  defp swap_none(%{swap: swap} = state) do
    state = emit(%{type: "switching", payload: %{state: "none"}}, state)

    if swap.exited do
      finish_after_swap(%{state | swap: %{swap | answered: :none}})
    else
      # The harness lives on, on its own credential, as it always did: whatever was held behind the
      # cut-off turn goes now.
      notify(state, {:swap_over, state.spec.job_id})
      {:noreply, %{state | swap: nil}}
    end
  end

  defp take_credential(%{swap: swap} = state, credential) do
    state = %{state | swap: %{swap | respawn_with: credential}}

    if swap.exited do
      {:noreply, respawn_swapped(state)}
    else
      # A conversation's harness may outlive its turn: it is ended before the next starts, and the
      # exit is what starts it (`handle_info({:conclude, …})`).
      Proc.impl().signal(state.port, "TERM")
      Process.send_after(self(), {:force_kill, state.generation}, state.grace_ms)
      {:noreply, state}
    end
  end

  # The wait ran out, or the run's clock did. **The run ends as a limited run**, with the ref it did
  # not take on its result: if the platform swapped for it all the same, that is how it closes the
  # swap's run with nothing on it (`Forge.Jobs.complete/2`).
  defp give_up_swap(%{swap: swap} = state) do
    state = state |> cancel_swap_timer() |> no_answer()
    state = %{state | swap: %{swap | answered: :gave_up, respawn_with: nil}}
    end_when_exited(state)
  end

  # A cancel or a close while the answer is awaited gives the swap up in the same way, and a cancel
  # leaves the run killed as `kill/2` would: the result is concluded again for it.
  defp cancel_swap(%{swap: swap} = state) do
    state = state |> cancel_swap_timer() |> no_answer()

    state = %{
      state
      | kill_requested: state.kill_requested || :operator,
        killed: state.killed || :operator,
        swap: %{swap | answered: :gave_up, respawn_with: nil, result: nil}
    }

    end_when_exited(state)
  end

  # A close is the conversation ending, not the operator cancelling: the run is not marked killed.
  defp cancel_close(%{swap: swap} = state) do
    state = state |> cancel_swap_timer() |> no_answer()

    end_when_exited(%{state | swap: %{swap | answered: :gave_up, respawn_with: nil}})
  end

  # The line that says the request was given up on, for whatever reason.
  defp no_answer(state), do: emit(%{type: "switching", payload: %{state: "no_answer"}}, state)

  defp end_when_exited(%{swap: %{exited: true}} = state), do: finish_after_swap(state)

  defp end_when_exited(state) do
    # Still alive: ended, and the exit finishes the run.
    Proc.impl().signal(state.port, "TERM")
    Process.send_after(self(), {:force_kill, state.generation}, state.grace_ms)
    {:noreply, state}
  end

  # The run ends on the result it had when it asked — or, for a conversation, the one its ending
  # makes — carrying the ref of an answer it did not take.
  defp finish_after_swap(%{swap: swap} = state) do
    result = swap.result || conclude(state)
    result = if swap.answered == :gave_up, do: put_request(result, swap.ref), else: result
    finish(%{state | swap: nil}, result)
  end

  defp put_request(%Result{} = result, ref),
    do: %{result | harness: Map.put(result.harness || %{}, "credential_request", ref)}

  defp cancel_swap_timer(%{swap: %{timer: timer}} = state) do
    Process.cancel_timer(timer)
    state
  end

  # The new process: the credential in its environment through the sealed path of spawn and no other
  # (`ForgeWorker.Job.Credential.put/3`), **replacing the run's credential in its spawn options** so
  # that a correction after the swap runs on it too, the same session by `--resume`, and for a
  # workflow job the continuation and only what was left of the budget.
  defp respawn_swapped(%{swap: swap} = state) do
    opts = state.spawn_opts.()
    job_id = state.spec.job_id
    session = swap.session

    harness_opts =
      opts
      |> Keyword.get(:harness_opts, [])
      |> ForgeWorker.Job.Credential.put(
        %{"job_id" => job_id, "credential" => swap.respawn_with},
        state.harness.driver()
      )
      |> Keyword.put(:resume_session, session)
      # The session being resumed is this run's own, not a predecessor's to fork from.
      |> Keyword.put(:fork_session, false)
      |> Keyword.delete(:compact)

    opts = Keyword.put(opts, :harness_opts, harness_opts)
    n = state.swaps + 1

    state = %{
      state
      | swap: nil,
        swaps: n,
        spawn_opts: fn -> opts end,
        credential_hash: nil,
        rate_limit: nil,
        stalled: false,
        secrets: ForgeWorker.Job.Secrets.add_credential(state.secrets, job_id, swap.respawn_with),
        # What the credential's account has spent in the session so far is not this part's: the
        # next total starts from it (`Session.own_cost/3`).
        baseline: swapped_baseline(state, swap)
    }

    swapped_start(state, swap, opts, harness_opts, n)
  end

  defp swapped_baseline(_state, %{result: %Result{harness: %{"session_cost_usd" => total}}})
       when is_number(total),
       do: total

  defp swapped_baseline(%{finished_event: %{payload: %{total_cost_usd: total}}}, _swap)
       when is_number(total),
       do: total

  defp swapped_baseline(state, _swap), do: state.baseline

  defp swapped_start(%{mode: :prompt} = state, swap, opts, harness_opts, n) do
    # Of the result as the process made it: `total/2` adds the rounds before it and the parts before
    # the swap itself, and a result already accumulated would count the rounds twice.
    spent = total(state, swap.result.harness)

    # Not `:exhausted`: it was asked before the request went out.
    {:ok, budget} =
      Correction.remaining(state.spec, %{turns: spent["turns"], tokens: spent["usage"]})

    # A run an extension reopened was told of it by its first process, and this one is that process's
    # session continuing (`ForgeCore.Prompt.continuation/4`).
    spec = %{state.spec | budget: budget, extension: later_run(state.spec.extension)}
    path = Path.join(state.job_dir, "swap-#{n}.md")

    Dir.write_new!(
      path,
      Prompt.continuation(spec, state.job_dir, resolve_head(Keyword.get(opts, :head)), [])
    )

    state = %{
      state
      | spent_before: spent,
        prior: nil,
        budget_tokens: budget.tokens,
        prompt_path: path
    }

    start_again(state, opts, harness_opts, spec)
  end

  defp swapped_start(%{mode: :streaming} = state, swap, opts, harness_opts, n) do
    # What the stopped process used comes off what the chat may still use, so its cap counts both.
    used = Meter.usage(state.meter)
    left = if is_integer(state.budget_tokens), do: state.budget_tokens - used

    # The person's words the cut-off turn was answering, after the one line saying why they are sent
    # again; never the composed preamble, which the session already holds.
    path = Path.join(state.job_dir, "swap-#{n}.md")
    Dir.write_new!(path, Prompt.cut_off() <> "\n\n" <> (state.turn_text || ""))

    state = %{state | budget_tokens: left, prompt_path: path}
    state = start_again(state, opts, harness_opts, state.spec)
    notify(state, {:credential_swapped, state.spec.job_id, swap.respawn_with})
    state
  end

  defp later_run(%{} = extension), do: Map.put(extension, "later_run", true)
  defp later_run(other), do: other

  # Turns and weighted tokens so far: every earlier round's, and this one's, **and every earlier
  # part's before a swap** (`spent_before`), which the budget counts though the result does not
  # report it. Each round's usage is rounded on its own (`Usage.weigh/2` over that process's
  # tokens and models), so the sum can differ from weighing the summed tokens by up to one per round.
  defp spent(state, harness) do
    total = total(state, harness)
    %{turns: total["turns"], tokens: total["usage"]}
  end

  defp total(state, harness) do
    part = add_up(state.prior, harness)
    if state.spent_before, do: add_up(state.spent_before, part), else: part
  end

  defp token_budget(:prompt, %Spec{budget: %{tokens: tokens}}, _opts), do: tokens
  defp token_budget(:streaming, _spec, opts), do: Keyword.get(opts, :max_tokens)
  defp token_budget(_mode, _spec, _opts), do: nil

  @summed ~w(turns duration_ms usage)

  # Turns, time and usage are each round's own and are summed: usage is counted by this process's
  # own calls (`ForgeWorker.Job.Meter`), so a round's figure never holds the rounds before it.
  # **Cost is not**: every round resumes the
  # session the one before it ended, so a round's total already holds the rounds before it, and
  # what `harness_summary/6` reports as its `cost_usd` is the whole job's own spend so far. The
  # latest round's figure is the job's, and a round that reported none leaves the one before.
  # `duration_ms` is summed because a resume does not carry it as it carries the cost
  # (measured on 2.1.330 and 2.1.332, `docs/measurements.md` § Session resume); nothing on the
  # platform reads it.
  defp add_up(nil, harness),
    do: add_up(%{"turns" => 0, "duration_ms" => 0, "usage" => 0, "cost_usd" => 0}, harness)

  defp add_up(prior, harness) do
    @summed
    |> Map.new(fn key -> {key, (prior[key] || 0) + (harness[key] || 0)} end)
    |> Map.put("tokens", Usage.add(prior["tokens"] || %{}, harness["tokens"] || %{}))
    # Each model's tokens are summed with the rounds' before it, as the total is, wherever it is
    # (a correction round, a compaction's earlier part, the part before a swap).
    |> Map.put("models", Usage.add_models(prior["models"], harness["models"]))
    |> Map.put("cost_usd", harness["cost_usd"] || prior["cost_usd"] || 0)
    |> Map.put("session_cost_usd", harness["session_cost_usd"] || prior["session_cost_usd"])
    # A later round that made no call leaves the size the one before it reported.
    |> Map.put("context_tokens", harness["context_tokens"] || prior["context_tokens"])
  end

  # The job's result is the last round's, with what every round spent. The platform adds the cost
  # and the turns to the job once, so reporting only the last process's would lose the rest.
  defp accumulate(result, %{prior: nil}), do: result

  defp accumulate(%Result{harness: harness} = result, %{prior: prior, corrections: corrections}) do
    harness =
      harness
      |> Map.merge(add_up(prior, harness))
      |> Map.put("corrections", corrections)

    %{result | harness: harness}
  end

  # **A run can end before anyone has asked for it.** A slice refused at once concludes within the
  # call that started the runner, and a runner that stopped on concluding took the result with
  # it: `await/1` then exited with `:normal` instead of returning, the job was reported as a
  # crash rather than as the error it was, and the suite failed on it one run in several. So a
  # prompt-mode run nobody is waiting on yet holds its result for a caller who is about to ask —
  # `Link` awaits straight after starting it — and not for ever: a runner nobody awaits is one
  # somebody cancelled and walked away from, and it goes after `@hold_ms`. A conversation's owner
  # is told by message instead, and stops it as before.
  defp stop_or_hold(%{mode: :prompt} = state, []) do
    Process.send_after(self(), :release, @hold_ms)
    {:noreply, state}
  end

  defp stop_or_hold(state, _waiters), do: {:stop, :normal, state}

  # Writing to a closed handle is an error and not a crash, and a conversation whose machine was
  # lost can reach here: the failure is a value the caller can report instead of one that takes the
  # runner with it (`Proc.Port.write/2`). A port still open whose process has ended is not that
  # case (`Proc.write/2`).
  defp write(%{port: port}, iodata) when is_handle(port), do: Proc.impl().write(port, iodata)

  defp write(_state, _iodata), do: {:error, :closed}

  defp deliver(state, text) do
    {_reply, state} = send_text(state, text)
    state
  end

  # A message through the driver, which may hold it (Codex, while a turn is running) and so writes
  # nothing now: the reply is then `:ok` all the same, since it was taken.
  defp send_text(state, text) do
    {bytes, harness_state} =
      ForgeWorker.Harness.send_message(state.harness, text, state.harness_state)

    state = %{state | harness_state: harness_state}

    # **Taken is a turn open, written or held**: a driver that has a message to start but is not
    # ready (Codex, while it initialises, or one turn behind) writes nothing now and starts the turn
    # itself, and a Stop in that turn has something to stop.
    if IO.iodata_length(bytes) > 0 do
      case write(state, bytes) do
        :ok -> {:ok, %{state | turn_open: true}}
        error -> {error, state}
      end
    else
      {:ok, %{state | turn_open: true}}
    end
  end

  defp close_stdin(port), do: Proc.impl().close_input(port)

  # Concluding needs both the exit status and `:eof`. A child that outlived the harness can hold
  # the output pipe open, in which case the status arrives and `:eof` never does; the backstop
  # bounds that wait rather than hanging the job. It is not the path a healthy run takes.
  defp maybe_conclude(%{exit_status: status, eof: eof} = state) when status != nil do
    if eof do
      handle_info({:conclude, state.generation}, state)
    else
      Process.send_after(self(), {:conclude, state.generation}, @eof_grace_ms)
      {:noreply, state}
    end
  end

  defp maybe_conclude(state), do: {:noreply, state}

  defp handle_line(line, state) do
    IO.binwrite(state.transcript, [line, "\n"])

    {events, bytes, harness_state} =
      ForgeWorker.Harness.handle_line(state.harness, line, state.harness_state)

    state = %{state | harness_state: harness_state}
    _ = if IO.iodata_length(bytes) > 0, do: write(state, bytes)
    state = Enum.reduce(events, state, &emit/2)
    stop_if_over(state)
  end

  # Forge's own stop, during the run: once usage has passed the budget the process is stopped
  # through the same path as the wall clock, and the run ends `budget_exhausted`, stopped
  # `:tokens`. Asked after every line; the process ends on a signal, so a run overshoots by what
  # streams before then (`ForgeWorker.Job.Meter`).
  defp stop_if_over(%{killed: nil, kill_requested: nil} = state) do
    if Meter.over?(state.meter, state.budget_tokens), do: kill(state, :tokens), else: state
  end

  defp stop_if_over(state), do: state

  # A model call's usage is the meter's and no one else's: the timeline already has a line for
  # each thing the call said.
  defp emit(%{type: "usage", payload: payload}, state) do
    state = %{state | meter: Meter.observe(state.meter, payload)}
    after_compaction(state, payload)
  end

  # A failing sink must not take the job down with it.
  defp emit(%{type: type, payload: payload} = event, state) do
    state =
      try do
        state.sink.(%{
          type: "job.harness." <> type,
          payload: mask_swapped(state, payload),
          job_id: state.spec.job_id
        })

        state
      rescue
        error -> sink_failed(state, type, error)
      end

    case type do
      "finished" -> finished(state, event)
      "compacted" -> %{state | compacted: compacted(state, payload)}
      "started" -> %{state | started_event: event}
      "rate_limit" -> %{state | rate_limit: payload}
      _ -> state
    end
  end

  # **A run that has been swapped masks what it holds itself**, before its sink does: the sink was
  # made with the credential the run began on, and the one it was swapped to joins the run's own set
  # (`Secrets.add_credential/2`) without the sink being rebuilt. Only then, since the sink already
  # masks every event the run began with and each masking opens the secrets.
  defp mask_swapped(%{swaps: 0}, payload), do: payload
  defp mask_swapped(state, payload), do: ForgeWorker.Job.Secrets.mask(state.secrets, payload)

  # The first failure is a line in the machine's log; the rest only the journal's, since a sink
  # that fails once fails for every event after it and would fill the log with one fact.
  defp sink_failed(%{sink_failed: false} = state, type, error) do
    Log.line("event.dropped", :warning, "could not hand on #{type}: #{Exception.message(error)}",
      job_id: state.spec.job_id
    )

    %{state | sink_failed: true}
  end

  defp sink_failed(state, type, error) do
    Logger.warning("event sink failed for #{type}: #{Exception.message(error)}")
    state
  end

  # -- compacting the session before the run's own work ---------------------------------------------

  # What the harness said a compaction did: its own figures, and where it gave none the size the
  # platform recorded for the session (`pre`); `post` is what the first call after it read
  # (`after_compaction/2`) when the harness did not say.
  defp compacted(state, payload) do
    %{
      pre: Map.get(payload, :pre_tokens) || state.compaction[:size],
      post: Map.get(payload, :post_tokens)
    }
  end

  # The size of the compacted session, for a harness that does not report one (Codex): the context
  # of the first call the main thread made after it. Only the first, and only a call: a settlement
  # (`settled`, a result's spend, a compaction's included) is none.
  defp after_compaction(%{compacted: %{post: nil} = compacted} = state, payload) do
    if is_map_key(payload, :message_id) and Map.get(payload, :parent_tool_use_id) == nil do
      case Meter.context(state.meter) do
        nil -> state
        size -> %{state | compacted: %{compacted | post: size}}
      end
    else
      state
    end
  end

  defp after_compaction(state, _payload), do: state

  # The compaction process ended. It compacted — said so, and ended well, on a session it names — and
  # the run's own process starts on that session, in the same slice and job directory, with what the
  # compaction spent counted as the run's (`prior`) and taken off its budget, as a correction's round
  # is. Anything else ends the run, as a failed compaction, with nothing started after it.
  defp compaction_ended(state) do
    finished = state.finished_event && state.finished_event.payload

    cond do
      # The compaction itself spent what the job had: the run is out of its budget, which is not a
      # compaction that failed.
      state.kill_requested == :tokens and state.compacted != nil ->
        out_of_budget_in_compaction(state)

      compacted_well?(state, finished) ->
        compacted_start(state, compacted_session(state, finished))

      true ->
        failed_compaction(state)
    end
  end

  # The session the compaction left, which its ending or its start names; nil where neither does.
  defp compacted_session(state, finished) do
    (finished && Map.get(finished, :session_id)) ||
      (state.started_event && Map.get(state.started_event.payload, :session_id))
  end

  defp compacted_well?(state, finished) do
    state.compacted != nil and state.killed == nil and state.kill_requested == nil and
      finished != nil and finished.subtype == "success" and not finished.is_error and
      is_binary(compacted_session(state, finished))
  end

  defp out_of_budget_in_compaction(state) do
    state = %{state | compacting: false}
    finish(state, out_of_budget(state, conclude(state)))
  end

  defp compacted_start(state, session) do
    harness = compaction_summary(state)

    case Correction.remaining(state.spec, spent(state, harness)) do
      {:ok, budget} ->
        opts = state.spawn_opts.()
        fork = opts |> Keyword.get(:harness_opts, []) |> Keyword.get(:fork_session, false)

        harness_opts =
          opts
          |> Keyword.get(:harness_opts, [])
          |> Keyword.put(:resume_session, session)
          # The compaction's own process was the fork; what it left is this run's session.
          |> Keyword.put(:fork_session, false)
          |> Keyword.delete(:compact)
          |> carry_login(state)

        # The run's own prompt is composed again, now that the compaction's tokens have come off the
        # budget it prints (the one written at the start still says the whole of it).
        spec = %{state.spec | budget: budget}
        path = Path.join(state.job_dir, "compacted-run.md")

        Dir.write_new!(
          path,
          Prompt.continuation(spec, state.job_dir, resolve_head(Keyword.get(opts, :head)),
            fork: fork,
            os: Host.os()
          )
        )

        state = %{
          state
          | compacting: false,
            prior: add_up(state.prior, harness),
            budget_tokens: budget.tokens,
            prompt_path: path
        }

        {:noreply, start_again(state, opts, harness_opts, spec)}

      :exhausted ->
        state = %{state | compacting: false}
        finish(state, out_of_budget(state, conclude(state)))
    end
  end

  # A boundary seen and a result that was not a success is a compaction that failed: what it
  # reported (`compacted`) is dropped, so that `with_compaction/2` names the failure and not sizes.
  defp failed_compaction(state) do
    state = %{state | compacting: false, compacted: nil}
    finish(state, conclude(state))
  end

  # The compaction process's own summary, as `conclude/1` reports a round's.
  defp compaction_summary(state) do
    finished = state.finished_event && state.finished_event.payload
    started = state.started_event && state.started_event.payload

    harness_summary(
      started,
      finished,
      state.exit_status,
      state.rate_limit,
      Memory.summary(state.memory),
      {state.baseline, state.spec.job_id},
      state.meter,
      state.resume
    )
  end

  # What a run reports of its compaction, or the failure that ends it: a compaction asked for and not
  # done is an `error` whose reason names it, with `start_failed` in the harness's summary — never
  # a run that went on without it (`docs/design/workflow-grammar-v1.md` § How a return starts). A run
  # someone stopped is left as it was stopped.
  defp with_compaction(result, %{compaction: nil}), do: result

  defp with_compaction(result, %{compacted: %{} = compacted}) do
    report = %{"before" => compacted.pre, "after" => compacted.post}
    %{result | harness: Map.put(result.harness, "compaction", report)}
  end

  defp with_compaction(result, %{killed: nil, kill_requested: nil} = state) do
    why = compaction_reason(state)

    %{
      result
      | status: :finished,
        outcome: :error,
        declared_outcome: nil,
        exhausted: nil,
        reason: "the compaction failed: " <> why,
        harness:
          Map.put(result.harness, "start_failed", %{"step" => "compaction", "reason" => why})
    }
  end

  defp with_compaction(result, _state), do: result

  defp compaction_reason(%{compaction: %{mode: :unsupported}}),
    do: "this harness cannot compact a session"

  defp compaction_reason(%{finished_event: %{payload: %{is_error: true, result: text}}})
       when is_binary(text) and text != "",
       do: text

  defp compaction_reason(state),
    do: with_stderr("the harness ended without compacting the session", state)

  # A turn ended. In prompt mode there is exactly one and this is the end of the run; in
  # streaming mode there is one per turn and the process carries on, so the count is kept and
  # the owner is told. `finished_event` holds the latest rather than the first — the run's
  # result is built from the last thing the harness said, not the first.
  defp finished(state, event) do
    state = %{state | finished_event: event, turns: state.turns + 1}

    if state.mode == :streaming do
      # The job's memory as it stands at the turn's end, from a reading taken now: a conversation
      # reports a summary per turn, and this is its memory's (§ Memory).
      state = observe(state, reading(state))
      event = put_in(event.payload[:memory], Memory.summary(state.memory))

      # The process's running total so far, which the platform sets on the run
      # (`Forge.Jobs.Runs.record/3`) and does not add: every turn carries the whole.
      {returned, state} = credential_return_once(state)

      event =
        update_in(event.payload, fn payload ->
          payload
          |> Map.put(:usage_total, Meter.usage(state.meter))
          |> Map.put(:tokens_total, Meter.tokens(state.meter))
          |> Map.put(:models_total, Meter.models(state.meter))
          |> Map.put(:credential_return, returned)
        end)

      swapping = swap_turn(state, event)
      notify(state, {:turn, state.spec.job_id, state.turns, label(state, event, swapping)})
      state = %{state | interrupting: nil, turn_open: false}

      case swapping do
        {:ok, _session} ->
          request = %{"rate_limit" => window_report(state.rate_limit), "harness" => %{}}
          start_swap(state, request, nil, false)

        :no ->
          state
      end
    else
      # A job on a driver with a conversation of its own is one turn, and that turn's end is the
      # job's: closing stdin is how the process is told, as it is for a conversation.
      if stateful?(state) and is_handle(state.port), do: close_stdin(state.port)
      state
    end
  end

  # An interrupted turn reports `error_during_execution` with a null result — exactly what a
  # genuine execution error reports, which the spike measured. Only this process knows it asked
  # for the interrupt, so only this process can say so; left to the payload, an operator's own
  # Stop renders in their conversation as a failure. See `docs/design/conversations.md` § Turns.
  #
  # **A turn a swap follows is labelled `swapping`**: the conversation keeps its messages held and
  # asks for nothing more of the harness until the swap is decided.
  defp label(%{interrupting: nil}, event, {:ok, _session}),
    do: put_in(event.payload[:swapping], true)

  defp label(%{interrupting: nil}, event, :no), do: event
  defp label(_state, event, _swapping), do: put_in(event.payload[:interrupted], true)

  defp notify(%{owner: nil}, _message), do: :ok
  defp notify(%{owner: owner}, message), do: send(owner, message)

  # -- ending -------------------------------------------------------------------------------

  defp kill(%{killed: nil, port: port} = state, reason) do
    Proc.impl().signal(port, "TERM")
    Process.send_after(self(), {:force_kill, state.generation}, state.grace_ms)
    state = %{state | kill_requested: state.kill_requested || reason}

    # A harness that already produced its result finished on its own; the signal only
    # hurries the exit and must not relabel the outcome. That holds for a single-turn run,
    # where a result means the work is done — but a conversation produces one every turn and is
    # not finished by any of them, so after turn one a cancel would silently stop being recorded
    # as a cancel. In streaming mode the reason is always kept.
    if state.finished_event && state.mode == :prompt,
      do: state,
      else: %{state | killed: reason}
  end

  defp kill(state, _reason), do: state

  defp conclude(%{spec: spec, job_dir: job_dir} = state) do
    collected = Dir.collect(job_dir, spec)
    finished = state.finished_event && state.finished_event.payload
    started = state.started_event && state.started_event.payload

    run =
      Map.merge(collected, %{
        killed: state.killed,
        exit_status: state.exit_status,
        # `:result` is the harness's own closing message, and it is the only field that ever
        # names why a run failed — it used to be parsed and then dropped right here.
        result:
          finished &&
            %{
              subtype: finished.subtype,
              is_error: finished.is_error,
              text: Map.get(finished, :result)
            }
      })

    base = %Result{
      status: :finished,
      killed: state.killed,
      exit_status: state.exit_status,
      transcript_path: state.transcript_path,
      stderr_path: Dir.stderr_path(job_dir),
      documents: collected.documents,
      invalid: collected.invalid,
      missing: collected.missing,
      undeclared: collected.undeclared,
      proposals: collected.proposals,
      invalid_proposals: collected.invalid_proposals,
      harness:
        harness_summary(
          started,
          finished,
          state.exit_status,
          state.rate_limit,
          Memory.summary(state.memory),
          {state.baseline, state.spec.job_id},
          state.meter,
          state.resume
        )
        |> put_return(credential_return(state))
    }

    decide(state, spec, run, base)
  end

  # A finished run's groups of files, copied out for the link to upload
  # (`docs/design/job-prompt.md` § Groups of files). Only a finished one's: a run that parks or
  # stops on a question keeps `out/` for its resume, and the run that finishes is the one whose
  # files count.
  defp stage(%Result{status: :finished} = result, %{spec: spec, job_dir: job_dir}),
    do:
      ForgeWorker.Job.Blobs.stage(
        result,
        job_dir,
        Spec.group_outputs(spec),
        Spec.page_outputs(spec)
      )

  defp stage(result, _state), do: result

  # A conversation has no outcome, ever, and nothing asks it for one: there is no
  # transition to select, and a chat step's state is left by the person's Accept, not by anything
  # the worker reports. Running `Outcome.decide/2` over it would invent a `declared`
  # from the last turn's document and hand the engine something to act on — see
  # `docs/design/conversations.md` § Shape, where the guard against exactly that is described as
  # belonging at the one place jobs complete.
  #
  # **Except to say why a conversation was stopped for its tokens**: the process was killed past
  # `:max_tokens`, what was left of the day, and the platform records the reason as how the
  # conversation ended (the conversation's finish reads it). It is reopened like any hibernated one.
  defp decide(%{mode: :streaming}, _spec, %{killed: :tokens}, base),
    do: %{base | reason: "token budget reached"}

  defp decide(%{mode: :streaming}, _spec, _run, base), do: base

  # A run that asked for commands is parked, not finished: nothing it wrote is collected as
  # final and no outcome is decided, because it has not stopped working — it is waiting on a
  # build (`docs/design/commands.md` § How an agent invokes). Only a run that ended cleanly may
  # park: one the platform killed, or one the harness stopped for its budget or an error, is over
  # whatever it asked for. And only a job whose state may invoke; any other's `invoke.json` is
  # removed unread, so a stray file cannot turn a finished run into a round of refusals.
  defp decide(state, spec, run, base) do
    case invocations(state.job_dir, spec, run) do
      :none -> outcome(spec, run, base)
      {:ok, invocations} -> %{base | status: :parked, invocations: invocations}
      {:error, reason} -> %{base | status: :parked, invocation_error: reason}
    end
  end

  defp invocations(job_dir, %Spec{may_invoke: grants}, run) do
    # `run.killed == nil` is an equivalent mutant here: a run that invokes is a single-turn run,
    # and `kill/2` leaves `killed` nil on one that already has its result — so a killed run is
    # one with no result, which `run.result != nil` already refuses. Kept for what it says.
    clean? =
      run.killed == nil and run.result != nil and run.result.subtype == "success" and
        not run.result.is_error

    if clean? and map_size(grants) > 0 do
      Dir.invocations(job_dir)
    else
      File.rm_rf(Dir.invoke_path(job_dir))
      :none
    end
  end

  defp outcome(spec, run, base) do
    case Outcome.decide(spec, run) do
      {:waiting, questions} ->
        %{base | status: :waiting, questions: questions}

      # `exhausted` is asked of the same run, because the outcome atom cannot carry it: a job
      # that ran out of turns and one that ran out of money are both `:budget_exhausted`, and
      # which it was is what the job row has to say (`capacity.md` § Four exhaustions).
      {:finished, outcome, declared, reason} ->
        %{
          base
          | outcome: outcome,
            declared_outcome: declared,
            reason: reason,
            exhausted: Outcome.exhausted(run)
        }
    end
  end

  # `rate_limit` is the last window report of the run, which is how the platform tells a run its
  # account's limit stopped from one that failed at its work (`docs/design/credentials.md` § A
  # limit reached mid-run). In the result rather than left to the timeline: timeline events are
  # unacked, and a lost one would turn a limit back into a failure.
  #
  # `memory` is the ceiling, the peak and the OOM kills — the unit's own last reading where there is
  # one (§ Memory in `docs/design/claude-code-events.md`) — and nil where nothing was read.
  defp harness_summary(
         started,
         finished,
         exit_status,
         rate_limit,
         memory,
         {baseline, job_id},
         meter,
         resumed
       ) do
    started = started || %{}
    finished = finished || %{}
    total = Map.get(finished, :total_cost_usd)

    # String keys, because this is the provider's own summary and it crosses the channel as
    # JSON. An atom key here would arrive as a string key there, and the platform would read
    # nil for the cost of every job.
    %{
      "session_id" => Map.get(finished, :session_id) || Map.get(started, :session_id),
      "model" => Map.get(started, :model),
      "version" => Map.get(started, :version),
      "subtype" => Map.get(finished, :subtype),
      "is_error" => Map.get(finished, :is_error),
      "turns" => Map.get(finished, :num_turns),
      # What this run spent, and the session's total as the harness reported it. The platform
      # still keeps the second with the session file, for a worker older than this one, which
      # took it off the next resume's total; this one reads the figure from the file itself
      # (`Session.restore/5`). The harness's total starts from what a restored file carries, so
      # reporting it as the run's own charged a resume for its session's past.
      "cost_usd" => Session.own_cost(total, baseline, job_id),
      "session_cost_usd" => total,
      "duration_ms" => Map.get(finished, :duration_ms),
      # Weighted tokens and the tokens by kind behind them, counted from this process's own calls
      # (`ForgeWorker.Job.Meter`); the harness's own summary of its usage is kept beside them.
      "usage" => Meter.usage(meter),
      "tokens" => Meter.tokens(meter),
      # What each named model used of them, each weighed by its class in `usage`; what no name
      # accounts for is `tokens` less these (`ForgeCore.Usage.remainder/2`).
      "models" => Meter.models(meter),
      # The context of the last call this process's main thread made, nil when it made none: the
      # size the platform keeps to decide how the next attempt starts
      # (`docs/design/claude-code-events.md` § The size a run reports).
      "context_tokens" => Meter.context(meter),
      "claude_usage" => Map.get(finished, :claude_usage),
      "exit_status" => exit_status,
      "rate_limit" => rate_limit && window_report(rate_limit),
      "memory" => memory,
      # Whether this run resumed its session, which only the worker knows: `Session.check/7` drops a
      # resume it will not attempt (a version mismatch, a file that is not the session's own) and
      # the run is a cold start with the full prompt. The platform records it on the run, so a job
      # a person extended can say it started without its session (`docs/design/claude-code-events.md`
      # § Resume). The same value that chose `--resume` and the prompt, and so cannot disagree — and
      # so false of a job's first run too, which had no session to resume: the job page reads it only
      # of a run an extension reopened.
      "resumed" => resumed
    }
  end

  defp window_report(report) do
    %{
      "status" => Map.get(report, :status),
      "resets_at" => Map.get(report, :resets_at),
      "rate_limit_type" => Map.get(report, :rate_limit_type)
    }
  end
end
