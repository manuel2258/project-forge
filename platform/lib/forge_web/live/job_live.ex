defmodule ForgeWeb.JobLive do
  @moduledoc """
  One job, inside its ticket's frame (`docs/design/ui.md` § The job page): the title is the
  ticket, the subline the job, and the strip the ticket's, so the way out is the strip.

  **The outcome is the headline**, the three figures one line under it, and what the job did, its
  manifest and what it wrote behind a segmented switch — the strip's tabs belong to the ticket.
  Where it stands — its plan, its facts, the earlier attempts at this state in this visit — is a
  column on the right of a wide screen, a band under the title on a portrait one, and follows the
  stream on a phone: one markup, placed by `areas/job.css`.

  **A running job has Stop** (`#job-stop`, behind a confirm, by the headline): a workflow job or
  command of the ticket's current state, running, on an open ticket. It is two operations that
  already exist and nothing new — `Forge.Operator.hold/2` unless the ticket is already on hold, then
  `Forge.Operator.stop_now/2` — so it is a member's, recorded in Activity as the hold it is with the
  person's name (`ticket.held`, then `ticket.stopped`), and the state runs again when the ticket is
  released. A press names the run it was drawn on: if that run is no longer running (it ended, or a
  retry has started another attempt) the press holds nothing and stops nothing, and the refusal is
  said by the headline (`#job-stop-refusal`), in words. It stops
  what *Stop now* stops; ticket 89 (a stop never stops the job's systemd unit) is not fixed by it.

  **The stream reads in order, newest at the bottom**, a page at a time from the end, pinned there
  while the reader is (`ForgeWeb.Operator.Components.scroll_pane/1`). A running job's is tailed,
  because someone who opened it is looking at that one piece of work (`ui.md` § Motion and
  structure).
  """

  use ForgeWeb, :live_view

  import Ecto.Query, only: [from: 2]
  import ForgeWeb.Indicators
  import ForgeWeb.Actions, only: [checklist: 1, clip: 1, line: 1]
  import ForgeWeb.Operator.Components, only: [scroll_pane: 1]
  import ForgeWeb.UI.Data, only: [eyebrow: 1, fact_list: 1]
  import ForgeWeb.UI.Forms, only: [segmented: 1]

  alias Forge.{Artifacts, Events, Jobs, Tickets}
  alias Forge.Events.Stream
  alias Forge.Jobs.{Memory, Runs}

  alias ForgeWeb.{
    Actions,
    BuildViews,
    Diff,
    FileType,
    Format,
    Granting,
    JobStream,
    Markdown,
    TicketViews,
    WayForward,
    WorkScreen
  }

  alias ForgeWeb.Components.{Access, GrantSheet, StartSwitch}
  alias ForgeWeb.Operator.{Decision, Drafts, Ways}

  @panes ~w(stream manifest wrote)
  @shows ~w(transcript raw)

  # A ticket's live job's statuses, as its page's chip reads them: the chip points at one of these.
  @live [:pending, :running, :waiting, :parked]

  @impl true
  def mount(%{"project" => name, "number" => number, "job_id" => job_id}, _session, socket) do
    {ticket, project} = Tickets.fetch!(name, number)
    ForgeWeb.Access.project_scope!(socket.assigns.current_scope, project)

    job =
      Enum.find(
        Jobs.for_ticket(ticket.id) ++ Jobs.commands_for_ticket(ticket.id),
        &(&1.id == job_id)
      ) ||
        raise Ecto.NoResultsError, queryable: Jobs.Job

    if connected?(socket) do
      Events.subscribe()
      Events.subscribe_job(job.id)
      if job.kind == :command, do: Jobs.Lines.subscribe(job.id)
    end

    {:ok,
     socket
     |> assign(
       project: project,
       ticket: ticket,
       job_id: job.id,
       pane: "stream",
       show: "transcript",
       log_earlier: 0,
       stop_refusal: nil,
       # The way forward's bar and sheet (`docs/design/ui.md` § The way forward): what an operation
       # of the ticket's refused, and what was typed in the sheet.
       refusal: nil,
       drafts: Drafts.init()
     )
     |> Decision.init()
     |> Granting.init()
     |> ForgeWeb.Capacity.project(project)
     |> load()
     |> open_streams()
     |> load_ticket()}
  end

  defp load(%{assigns: %{job_id: job_id, ticket: ticket, project: project}} = socket) do
    job = Jobs.get!(job_id)
    # A page's files are not rows of the job's *Wrote*: the page is one (`ForgeWeb.PageViews`).
    page_names = ForgeWeb.PageViews.names({:ticket, ticket.id})
    pages = ForgeWeb.PageViews.written(%{project: project, ticket: ticket, chat: nil}, job.id)

    written =
      Enum.reject(Artifacts.written_by(job.id), fn {artifact, _v} ->
        ForgeWeb.PageViews.member?(page_names, artifact.name)
      end)

    socket
    |> assign(
      page_title: "#{project.name}##{ticket.number} · #{job.state} ##{job.attempt}",
      job: job,
      spec: Jobs.spec(job),
      written: written,
      pages: pages,
      written_names:
        MapSet.union(
          MapSet.new(written, fn {artifact, _v} -> artifact.name end),
          MapSet.new(pages, & &1.name)
        ),
      refusals: Jobs.refusals(job),
      reads: Jobs.Reads.count(job.id),
      access: Granting.view(job, project, socket.assigns.current_scope.user),
      waiting_on: Jobs.waiting_on(job),
      runs: Runs.for_job(job.id),
      # The viewer's own credentials' names, and the runs a usage limit ended: what each run says it
      # ran on and how it stopped (`docs/design/ui.md` § The job page, ticket 105).
      credentials: Forge.Credentials.names(socket.assigns.current_scope.user),
      limited_runs: limited_runs(job.id),
      extensions: extensions(job),
      # What the page says of the whole job, each read by a query of its own and not taken from the
      # page of the stream it holds (`docs/design/ui.md` § The job page).
      plan: plan(job.id),
      memory: Memory.trouble(job.id),
      held: held(job.id),
      # Why a command waiting for a machine has not gone out, and the command that left the copy it
      # started from, when it did (`docs/design/ui.md` § The job page).
      wait: wait(job),
      warm_from: warm_from(job),
      # A command's steps, its output with the time of each line and the explorer's way in
      # (`docs/design/ui.md` § The job page, ticket 84): nothing of them for any other job.
      steps: command_steps(job),
      build_copy: build_copy(ticket, job),
      failures: Stream.failures(job.id),
      began: began(job),
      start_failed: StartSwitch.failure(start_failed(job)),
      transcripts: WorkScreen.transcript_links(job, project, ticket),
      now: DateTime.utc_now()
    )
    |> load_log()
  end

  # How the attempt began and who chose it (`ForgeWeb.Components.StartSwitch`), for a job that
  # records it; nil for one that does not.
  defp began(%{start: nil}), do: nil

  defp began(job) do
    start = %{
      way: job.start,
      chosen_by: job.start_by,
      reason: job.start_reason,
      size: job.start_size,
      limit: job.start_limit,
      compacted: Jobs.compaction(job),
      transition: job.start_by == :transition && Jobs.entering_transition(job)
    }

    %{
      how: StartSwitch.how(start),
      why: StartSwitch.why(start),
      by: StartSwitch.chosen_by(start, chooser(job))
    }
  end

  # What the worker or the check said when the attempt's start failed: kept on the finish, as
  # `start_failed`'s step and reason.
  defp start_failed(%{outcome: :error, id: id}) do
    case Events.latest_for_job(id, "job.finished") do
      %{payload: %{"start_failed" => %{} = failed}} -> failed
      _none -> nil
    end
  end

  defp start_failed(_job), do: nil

  defp chooser(%{start_by: :person, start_user_id: id}) when is_binary(id),
    do: Forge.Accounts.addresses([id])[id]

  defp chooser(_job), do: nil

  defp command_steps(%{kind: :command, status: :finished, id: id}), do: Jobs.command_steps(id)
  # Reported with the result, so a command that has not ended has none to show yet.
  defp command_steps(%{kind: :command}), do: :running
  defp command_steps(_job), do: nil

  # The command's copy when it is still on its machine and a person may look into it: the
  # latest kept on that machine, which `Forge.WarmBuilds.copies/1` lists. Nil for anything else.
  defp build_copy(ticket, %{kind: :command, id: id, warm_kept: true}),
    do: Enum.find(Forge.WarmBuilds.copies(ticket), &(&1.job.id == id))

  defp build_copy(_ticket, _job), do: nil

  # The output as the page draws it: the newest lines, with their times — live while the command
  # runs, from the log and the times beside it after it ends (`Forge.Jobs.command_log/2`).
  defp load_log(%{assigns: %{job: %{kind: :command} = job, log_earlier: earlier}} = socket),
    do: assign(socket, command_log: Jobs.command_log(job, tail: 1_000, earlier: earlier))

  defp load_log(socket), do: assign(socket, command_log: nil)

  # The reason a pending job is waiting, in the sentence it is drawn with: the warm build's is
  # `ForgeCore.WarmBuild.wait_sentence/0`, every other the scheduler's own words
  # (`Forge.Events.summary/1`).
  defp wait(job) do
    case Jobs.current_wait(job) do
      nil -> nil
      %{payload: %{"reason" => "warm"}} -> ForgeCore.WarmBuild.wait_sentence()
      event -> Events.summary(event)
    end
  end

  # The command whose warm copy this one started from, by name and short id, for the link beside
  # "started from this ticket's warm build". Nil for any other start, and when it is gone.
  defp warm_from(%{warm_from_id: nil}), do: nil

  defp warm_from(%{warm_from_id: id}) do
    from = Jobs.get!(id)
    %{id: from.id, command: (Jobs.spec(from).command || %{})["name"]}
  rescue
    Ecto.NoResultsError -> nil
  end

  # The streams, opened on mount: the transcript's newest page now, the raw log when it is first
  # shown. A rejoining page reads each back as far as it was held, in one query bounded by that
  # (`docs/design/ui.md` § A reconnect is not a reload).
  defp open_streams(%{assigns: %{job_id: job_id}} = socket) do
    reach = reach(socket)
    stream = JobStream.new(job_id)

    stream =
      case JobStream.reach(reach["activity"], job_id) do
        nil -> JobStream.open(stream)
        position -> JobStream.rejoin(stream, position)
      end

    raw = JobStream.new(job_id, :raw)

    raw =
      case JobStream.reach(reach["raw"], job_id) do
        nil -> raw
        position -> JobStream.rejoin(raw, position)
      end

    assign(socket, stream: stream, raw: raw)
  end

  defp reach(socket) do
    with true <- connected?(socket),
         %{"reach" => %{} = reach} <- get_connect_params(socket) do
      reach
    else
      _none -> %{}
    end
  end

  # A reload reads what arrived above what each stream holds; one not yet opened is only counted.
  defp reload_streams(%{assigns: %{stream: stream, raw: raw}} = socket),
    do: assign(socket, stream: JobStream.reload(stream), raw: JobStream.reload(raw))

  # A command's `timeout` as the workflow writes it (`20m`, not `1200s`): one writer for every time
  # on a page (`ForgeCore.Duration.format/1`). A spec with none says `0s`, as it did.
  defp command_timeout(%{"timeout_ms" => ms}) when is_integer(ms) and ms > 0,
    do: ForgeCore.Duration.format(ms)

  defp command_timeout(_command), do: "0s"

  # What a person gave this job, oldest first, with who (an address, or the token's name) and the
  # cap raise that came with each: none for a job nobody extended, which the page then does not
  # mention (`docs/design/ui.md` § The job page).
  defp extensions(%{id: job_id}) do
    extensions =
      job_id |> Forge.Jobs.Extensions.all() |> Forge.Repo.preload([:user, :token, :via_token])

    raises =
      Map.new(
        Forge.Repo.all(
          from r in Forge.Tickets.CapRaise,
            where: r.extension_id in ^Enum.map(extensions, & &1.id)
        ),
        &{&1.extension_id, &1}
      )

    for {extension, n} <- Enum.with_index(extensions, 1),
        do: %{record: extension, number: n, raise: raises[extension.id], who: who(extension)}
  end

  defp extension_number(extensions, id),
    do: Enum.find_value(extensions, fn e -> e.record.id == id && e.number end)

  defp who(%{token: %{name: name}}), do: "API · " <> name
  defp who(%{user: %{email: email}, via_token: %{name: name}}), do: "#{email} · via token #{name}"
  defp who(%{user: %{email: email}}), do: email
  defp who(_other), do: nil

  # What the page knows of its ticket rather than of its job: the strip's counts, the job running
  # now and the attempts at this job's state in this visit. Read on mount and when the ticket
  # changes, never per event of the job's own stream.
  defp load_ticket(%{assigns: %{project: project, ticket: %{id: id}, job: job}} = socket) do
    ticket = Tickets.get!(id)
    jobs = Jobs.for_ticket(ticket.id)
    current = List.last(jobs)

    socket
    |> assign(
      ticket: ticket,
      strip:
        TicketViews.strip_of(project, ticket, current, {job.id, socket.assigns.stream.count}),
      live: live(current, job),
      attempts: attempts(jobs, job)
    )
    |> assign_way(Ways.read(project, ticket))
  end

  # What the bar and its sheet are drawn on, read again with the ticket. When it is not what the
  # sheet was opened on, the sheet folds and drops its note and pick (`WayForward.key/1`).
  defp assign_way(socket, inputs) do
    socket = Decision.put(socket, inputs[:decision])
    socket = Decision.fold(socket, WayForward.key(inputs))

    assign(socket, way_inputs: inputs, way: WayForward.model(inputs, :job))
  end

  # Whether the dock holds the bar: something to press, or a refusal to say where it was pressed.
  defp way_bar?(%{way: way, decision_error: error, refusal: refusal}) do
    way.ways != [] or way.others != [] or way.links != [] or error != nil or
      WayForward.refused_here?(refusal)
  end

  # The job running now while the person reads another (`6e`): the chip still points at it.
  defp live(%{id: id, status: status} = current, job) when status in @live and id != job.id,
    do: current

  defp live(_current, _job), do: nil

  # The attempts at this job's state in this visit: the run of the ticket's jobs in that state
  # that this job is part of, oldest first — Steps' own grouping. A command's attempt counts the
  # ticket's commands rather than a state's visits, so a command's page has none.
  defp attempts(jobs, %{kind: :workflow, id: id}) do
    jobs
    |> Enum.chunk_by(& &1.state)
    |> Enum.find([], fn visit -> Enum.any?(visit, &(&1.id == id)) end)
  end

  defp attempts(_jobs, _command), do: []

  # Only a count: a title or a file name from another ticket never reaches this layout. The events
  # behind the count are left out of every list of events (`Forge.Events.archive_reads/1` reads
  # them), so no row of the stream names a file either (`docs/design/tokens.md` § A job's access).
  defp read_line(0), do: "nothing opened"
  defp read_line(1), do: "1 file opened"
  defp read_line(count), do: "#{count} files opened"

  # The runs a usage limit ended, by id, from the `run_id` each `job.rate_limited` names: a run from
  # before the field carries none and so is not said to have been limited.
  defp limited_runs(job_id) do
    for %{payload: %{"run_id" => run_id}} <- Events.for_job_types(job_id, ["job.rate_limited"]),
        is_binary(run_id),
        into: MapSet.new(),
        do: run_id
  end

  # A run's parts, one per model it used and one for what no name accounts for, each with its share
  # of the run's figure (`ForgeCore.Usage.split/2`, so the shares add up to it exactly) and whether
  # it is a Claude model in no class. Nil for a run that has no tokens per model, drawn as a single
  # line of tokens by kind.
  defp run_parts(%{models: nil}, _job), do: nil

  defp run_parts(%{models: models, tokens: tokens, usage: usage}, job) do
    case ForgeCore.Usage.parts(ForgeCore.Usage.normalize(tokens), models) do
      [] ->
        nil

      parts ->
        claude? = Jobs.harness(job) == "claude_code"

        for {{name, used, _units}, share} <- Enum.zip(parts, ForgeCore.Usage.split(usage, parts)) do
          class = ForgeCore.Usage.class(name)

          %{
            name: name,
            label: name || "model not recorded",
            class: class,
            share: share,
            tokens: used,
            flagged?: claude? and is_binary(name) and is_nil(class)
          }
        end
    end
  end

  # A part has tokens, so a share that rounds to no weighted token is under a hundredth of a window,
  # not none: `Format.windows(0)` would say `0 windows`.
  defp part_windows(0), do: "<0.01 windows"
  defp part_windows(share), do: Format.windows(share) || "—"

  # What a run says it ran on: the credential's name for its owner, that it was another member's for
  # anyone else, nothing for a run recorded with none.
  defp run_credential(%{credential_id: nil}, _names), do: nil

  defp run_credential(%{credential_id: id}, names) do
    case Map.fetch(names, id) do
      {:ok, name} -> {:own, name}
      :error -> :other
    end
  end

  # What each run held, by name and version, from its `job.secrets` record — never a value, which
  # nothing on the platform side keeps in a form this page could show (`secrets.md` § Surfaces).
  defp held(job_id),
    do: for(%{payload: payload} <- Events.for_job_types(job_id, ["job.secrets"]), do: payload)

  # Only a workflow job's and a command's: a conversation is not opened here, and only a
  # conversation runs without a secret it named, so a run on this page has nothing gone to show.
  defp held_line(%{"held" => held}),
    do: Enum.map_join(held, ", ", &"#{&1["name"]} v#{&1["version"]}")

  # Per job, so the subscription is the filter. What the harness streams is added to the log the
  # page holds (`ForgeWeb.JobStream`); anything else on the topic — a wait, the run ending —
  # reloads. Adding rather than reloading is a saving and not a behaviour — this page holds
  # nothing a reload takes away — so the `streamed?/1` test answering false here is an
  # equivalent mutant: what it saves is the job, its spec and its log read again per event.
  @impl true
  def handle_info({:job_event, id, event}, %{assigns: %{job_id: id}} = socket) do
    if JobStream.streamed?(event) do
      {:noreply, socket |> add(:stream, event) |> add(:raw, event) |> touch(event)}
    else
      {:noreply, reload(socket)}
    end
  end

  def handle_info({:job_event, _id, _event}, socket), do: {:noreply, socket}

  def handle_info({:ticket_changed, id}, %{assigns: %{ticket: %{id: id}}} = socket),
    do: {:noreply, socket |> load() |> reload_streams() |> load_ticket()}

  def handle_info({:ticket_changed, _}, socket), do: {:noreply, socket}

  # What the worker streams of a running command's output (`Forge.Jobs.Lines`): the page's log is
  # read again from what is held, which is the whole of the live answer.
  def handle_info({:command_lines, id, _from, _lines}, %{assigns: %{job_id: id}} = socket),
    do: {:noreply, load_log(socket)}

  def handle_info({:command_lines, _id, _from, _lines}, socket), do: {:noreply, socket}

  # What a streamed event changes beyond the stream: the plan, the memory warning and the failure
  # link are queries of their own (`load/1`), read again only for the event that can move them.
  defp touch(socket, %{type: "job.harness.memory"}),
    do: assign(socket, memory: Memory.trouble(socket.assigns.job_id))

  defp touch(socket, %{type: "job.harness.tool_use", payload: %{"name" => "TodoWrite"}}),
    do: assign(socket, plan: plan(socket.assigns.job_id))

  defp touch(socket, %{type: "job.harness.tool_result", payload: %{"is_error" => true}}),
    do: assign(socket, failures: Stream.failures(socket.assigns.job_id))

  defp touch(socket, %{type: type}) do
    if String.ends_with?(type, "error"),
      do: assign(socket, failures: Stream.failures(socket.assigns.job_id)),
      else: socket
  end

  defp add(socket, key, event) do
    case JobStream.add(Map.fetch!(socket.assigns, key), event) do
      :seen -> socket
      {:ok, stream} -> assign(socket, key, stream)
    end
  end

  @impl true
  def handle_event("more", _params, %{assigns: %{show: "raw"}} = socket),
    do: {:noreply, assign(socket, raw: JobStream.older(socket.assigns.raw))}

  def handle_event("more", _params, socket),
    do: {:noreply, assign(socket, stream: JobStream.older(socket.assigns.stream))}

  # A thousand more lines above the thousand shown, of a command's output.
  def handle_event("log-earlier", _params, %{assigns: %{log_earlier: n}} = socket),
    do: {:noreply, socket |> assign(log_earlier: n + 1_000) |> load_log()}

  def handle_event("notices", _params, %{assigns: %{stream: stream}} = socket) do
    drawn = stream |> JobStream.held() |> WorkScreen.entries(stream.notices) |> length()
    {:noreply, assign(socket, stream: JobStream.toggle_notices(stream, drawn))}
  end

  # The first failure, which may be on a page not read: read back to it, then scroll to it. The job's
  # failures are counted by the database, and where the first one is, not by what is held.
  def handle_event("first-failure", _params, %{assigns: %{failures: {_n, nil}}} = socket),
    do: {:noreply, socket}

  def handle_event("first-failure", _params, %{assigns: %{failures: {_n, first}}} = socket) do
    stream = socket.assigns.stream

    stream =
      case JobStream.held(stream) do
        [%{seq: oldest} | _rest] when oldest <= first -> stream
        _older_than_held -> JobStream.rejoin(stream, first)
      end

    {:noreply,
     socket
     |> assign(stream: stream, show: "transcript")
     |> push_event("scroll-to", %{id: "job-events-#{first}"})}
  end

  # Which of Stream · Manifest · Wrote is on screen, and which of the stream's three readings: the
  # page's own, read by nothing else. A value the switch does not draw changes nothing.
  def handle_event("pane", %{"value" => pane}, socket) when pane in @panes,
    do: {:noreply, assign(socket, pane: pane)}

  def handle_event("pane", _params, socket), do: {:noreply, socket}

  def handle_event("show", %{"value" => show}, socket) when show in @shows do
    raw = socket.assigns.raw

    raw =
      if show == "raw" and not JobStream.open?(raw), do: JobStream.open(raw), else: raw

    {:noreply, assign(socket, show: show, raw: raw)}
  end

  def handle_event("show", _params, socket), do: {:noreply, socket}

  # Stop (`docs/design/ui.md` § The job page): the hold, unless the ticket is on hold already, and
  # then the stop of what runs — each the operation of that name, with its guard, as *Put on hold*
  # and *Stop now* call them in the ticket's details. Read again before either, so what is
  # decided is the ticket as it is now; a run that ended in between is not stopped and nothing is
  # held (the drawn job is checked first), and the refusal is said here.
  #
  # **A press names the run it was drawn on**: the job drawn is read again, and when it is no
  # longer running — attempt 1 ended and a retry started attempt 2 before the press arrived — the
  # press stops nothing, holds nothing and says so, and is never taken for a stop of the new run.
  def handle_event("job:stop", _params, socket) do
    user = socket.assigns.current_scope.user
    ticket = Tickets.get!(socket.assigns.ticket.id)

    with true <- stoppable?(Jobs.get!(socket.assigns.job.id), ticket) || {:error, :not_running},
         {:ok, held} <- hold_for_stop(ticket, user),
         {:ok, _stopped} <- Forge.Operator.stop_now(held, user) do
      {:noreply,
       socket
       |> assign(stop_refusal: nil)
       |> put_flash(:info, "Stopped; the ticket is on hold and runs again when released")
       |> reload()}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> assign(stop_refusal: "Failed: " <> ForgeWeb.Operator.Actions.describe(reason))
         |> reload()}
    end
  end

  # The way forward's press, translated into the operation it is (`ForgeWeb.WayForward.action/3`):
  # the approval's decision, or one of the ticket's own operations, each with the guard it has
  # wherever it is pressed. The sheet folds when it was done, and stays, with what was typed in it,
  # when it was refused, so that the refusal is drawn where it was acted.
  def handle_event("way:take", params, socket) do
    case WayForward.action(params["way"], params, socket.assigns.ticket) do
      {:decision, "decision:decide" = event, params} ->
        Decision.handle_event(event, params, socket, &reload/1)

      {:action, event, params} ->
        # Something the operations do not know (a crafted press with no job to extend) is a press
        # that does nothing, not a crash of the page.
        case ForgeWeb.Operator.Actions.handle(event, params, socket) do
          {:handled, socket} -> {:noreply, socket |> reload() |> Decision.settle()}
          _unknown -> {:noreply, socket}
        end

      # A job's page has no step to accept (a job is not a conversation).
      _nothing_here ->
        {:noreply, socket}
    end
  end

  def handle_event("way:" <> _ = event, params, socket),
    do: {:noreply, WayForward.state(event, params, socket)}

  # Granting access, withdrawing a grant and refusing a request (`ForgeWeb.Granting`): the job is
  # named by the press and resolved against the viewer's membership, then by `Forge.Operator`.
  def handle_event("grant:" <> _ = event, params, socket), do: access_event(event, params, socket)

  def handle_event("access:" <> _ = event, params, socket),
    do: access_event(event, params, socket)

  defp access_event(event, params, socket) do
    {_outcome, socket} = Granting.handle(event, params, socket)
    {:noreply, reload(socket)}
  end

  defp hold_for_stop(%{held_at: nil} = ticket, user), do: Forge.Operator.hold(ticket, user)
  defp hold_for_stop(ticket, _user), do: {:ok, ticket}

  defp reload(socket), do: socket |> load() |> reload_streams() |> load_ticket()

  # Whether this page's job is one Stop would stop: a workflow job or command of the ticket's
  # state as it is now, running, on a ticket that is still open.
  defp stoppable?(%{kind: kind, state: state, status: :running}, %{state: state, status: status})
       when kind in [:workflow, :command],
       do: status in Tickets.Ticket.open_statuses()

  defp stoppable?(_job, _ticket), do: false

  # Each `produces` entry as the declaration says it, beside the name the artifact is recorded
  # under — `{"deck.md!", "deck.md"}`, `{"shots/*", "shots"}`, `{"plan.md", "plan.md"}` — and
  # whether it is missing: neither written nor refused.
  defp declared(spec, written, refusals) do
    for entry <- spec.produces do
      recorded = ForgeCore.Workflow.produced_name(entry)

      {entry, recorded,
       not MapSet.member?(written, recorded) and not Map.has_key?(refusals, recorded)}
    end
  end

  defp log_archived(nil, _href), do: nil

  defp log_archived({_artifact, version}, href),
    do: ForgeWeb.ArchiveViews.archived(version, href, "ticket")

  # Why there is no log to link, which is three different things.
  defp no_log(command, job) do
    cond do
      command["produces"] == nil ->
        "not recorded on the ticket: the command declares no artifact for it"

      job.status == :finished ->
        "not recorded on the ticket: no log came back from the machine"

      true ->
        "recorded on the ticket once the command ends"
    end
  end

  # -- the stream ---------------------------------------------------------------------------

  # The stream in reading order: what `WorkScreen.entries/2` draws of the page held, oldest at the
  # top, and how many earlier entries wait behind the control above it.
  defp transcript(%JobStream{} = stream) do
    entries = stream |> JobStream.held() |> WorkScreen.entries(stream.notices)
    total = stream.count + if(stream.notices, do: stream.notice_count, else: 0)
    {Enum.reverse(entries), max(total - length(entries), 0)}
  end

  # Each row's minute where it differs from the row above's, in reading order: on a phone the time
  # is said once a minute as a divider rather than on every row, where `21:50:56` nine times took a
  # fifth of the width (UX pass, B5). The first row always opens its minute.
  defp minutes(ats) do
    ats
    |> Enum.map_reduce(nil, fn at, previous ->
      minute = at && Calendar.strftime(at, "%H:%M")
      {if(minute != previous, do: minute), minute}
    end)
    |> elem(0)
  end

  defp seq({:action, event, _action}), do: event.seq
  defp seq({:event, event}), do: event.seq

  defp at({:action, event, _action}), do: event.inserted_at
  defp at({:event, event}), do: event.inserted_at

  defp clock(nil), do: nil
  defp clock(at), do: Calendar.strftime(at, "%H:%M:%S")

  # -- where it stands -----------------------------------------------------------------------

  # The agent's own plan: its latest `TodoWrite`, read as the transcript reads one, from a query of
  # its own (`Forge.Events.Stream.latest_todo/2`) and not from the page of the stream held.
  defp plan(job_id) do
    case Stream.latest_todo(job_id, false) do
      nil -> []
      event -> event.payload |> Forge.Conversations.action(event.inserted_at) |> Actions.todos()
    end
  end

  # What its runs used between them, in weighted tokens: the run ledger, which every figure of
  # usage is read from (`Forge.Jobs.Runs`, `Forge.Usage`).
  defp spent(runs), do: runs |> Enum.map(& &1.usage) |> Enum.sum()

  # Where it ran: the latest run's machine, by the first eight of its id as a machine's page shows
  # it, and **the operating system when it is not Linux** — *machine 4c2e91a0 · windows*
  # (`docs/design/ui.md` § The job page). A Linux job says nothing more, as before.
  defp machine(_job, []), do: nil

  defp machine(job, runs) do
    case List.last(runs).worker_id do
      nil ->
        nil

      id ->
        "machine " <> String.slice(id, 0, 8) <> if(job.os == :windows, do: " · windows", else: "")
    end
  end

  # When the run it is in started (`ui.md` § A job waiting for a machine: a running line's age is
  # the current run's), and how long ago; a job not running, its first start.
  defp started(%{started_at: nil}, _runs, _now), do: "—"

  defp started(job, runs, now) do
    at =
      case {job.status, List.last(runs)} do
        {:running, %{finished_at: nil, started_at: at}} -> at
        _first -> job.started_at
      end

    "#{Calendar.strftime(at, "%H:%M")} · #{Format.ago(at, now)}"
  end

  # The model it ran on, or the project's when the job named none, and the effort beside it.
  defp model(job),
    do: [job.model || "the project's", job.effort] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

  # A job that is not over is drawn with the job state's dot before its subline.
  defp job_mark(job), do: if(job.status in @live, do: :job)

  defp subline(ticket, job, spec), do: "##{ticket.number} · #{job_name(job, spec)}"

  defp job_name(%{kind: :command, state: state}, spec), do: "$ #{spec.command["name"]} · #{state}"
  defp job_name(job, _spec), do: "#{job.state} ##{job.attempt}"

  defp job_path(project, ticket, job),
    do: ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title={@ticket.title}
      subline={subline(@ticket, @job, @spec)}
      subline_lead={ForgeWeb.TicketViews.own_workflow_lead(@ticket)}
      mark={job_mark(@job)}
      running={@job.status == :running}
      context={{@project.name, ~p"/projects/#{@project.name}"}}
      back={{"#{@project.name}##{@ticket.number}", ~p"/tickets/#{@project.name}/#{@ticket.number}"}}
      views={@strip}
      measure={nil}
    >
      <:composer :if={@live || way_bar?(assigns)}>
        <WayForward.bar
          :if={way_bar?(assigns)}
          way={@way}
          open={@decision_open}
          error={@decision_error}
          refusal={@refusal}
        />
        <div :if={@live} class="ticket-dock ticket-dock--chip">
          <.link id="job-chip" navigate={job_path(@project, @ticket, @live)} class="ticket-job-chip">
            <ForgeWeb.Indicators.mark topology={:job} running={@live.status == :running} />
            {@live.state} #{@live.attempt} · {wait_words(@live) || @live.status}
          </.link>
        </div>
      </:composer>
      <:sheet :if={way_bar?(assigns) or @grant_sheet}>
        <GrantSheet.sheet sheet={@grant_sheet} />
        <WayForward.sheet
          :if={way_bar?(assigns)}
          way={@way}
          inputs={@way_inputs}
          open={@decision_open}
          note={@decision_note}
          pick={@decision_pick}
          other={@decision_other}
          error={@decision_error}
          refusal={@refusal}
          drafts={@drafts}
          project={@project.name}
        />
      </:sheet>

      <.command_page :if={@job.kind == :command} {assigns} />
      <.job_page :if={@job.kind != :command} {assigns} />
    </Layouts.app>
    """
  end

  # Stop, neutral and asked in place: it puts the ticket on hold, which is what the sentence says,
  # and the refusal of a press that arrived too late is drawn here, where the person acted, even
  # when the run has ended and the button is gone (`docs/design/ui.md` § Errors stay where you
  # acted).
  attr :stoppable, :boolean, required: true
  attr :refusal, :string, default: nil

  defp stop_control(assigns) do
    ~H"""
    <div :if={@stoppable or @refusal} id="job-stop-row" class="job-stop">
      <.confirm
        :if={@stoppable}
        id="job-stop"
        label="Stop"
        act="Stop it"
        sentence="Stop this run? The ticket is put on hold and the run stops. The state runs again when you release the ticket."
        tone="neutral"
        size="md"
        phx-click="job:stop"
      />
      <.error_note :if={@refusal} id="job-stop-refusal">{@refusal}</.error_note>
    </div>
    """
  end

  defp job_page(assigns) do
    assigns =
      assign(assigns,
        spent: spent(assigns.runs),
        push_refused: Forge.Events.push_refusal(assigns.job.id)
      )

    ~H"""
    <div id="job-page" class="job-page">
      <%!-- How far back each stream was read, for a socket that drops and rejoins to read it back
            as far (`docs/design/ui.md` § A reconnect is not a reload). --%>
      <span
        id="stream-reach"
        hidden
        data-activity={JobStream.reach_of(@stream)}
        data-raw={JobStream.reach_of(@raw)}
      ></span>
      <header class="job-head">
        <.back_row project={@project} ticket={@ticket} job={@job} spec={@spec} runs={@runs} />

        <div id="job-headline" class="job-headline">
          <.outcome
            :if={@job.declared_outcome || @job.outcome}
            value={@job.declared_outcome || to_string(@job.outcome)}
            bucket={@job.declared_outcome && bucket(@job.outcome)}
            class="job-outcome"
          />
          <.outcome :if={@job.declared_outcome && @job.outcome} value={to_string(@job.outcome)} />
          <%!-- Which ceiling stopped it, where one did. Only a `budget_exhausted` job has one, and
                such a job declared nothing, so this qualifies the outcome beside it and never the
                agent's own word. --%>
          <.ceiling job={@job} />
          <.job_status :if={is_nil(@job.outcome)} status={@job.status} />
        </div>
        <.stop_control stoppable={stoppable?(@job, @ticket)} refusal={@stop_refusal} />
        <ForgeWeb.TicketViews.push_refused :if={@push_refused} refused={@push_refused} />

        <%!-- **The turns a job used, not a ratio.** `job.turns` is the harness's `num_turns`
              summed over every invocation this job has had — a run the engine resumed after a
              rate limit adds to it — while `spec.budget.turns` is the `--max-turns` ceiling each
              single invocation gets. Drawn as `37/30` the pair claimed a cap had been breached by
              seven that was never breached at all; the ceiling is a fact of its own, saying what
              it bounds. --%>
        <p id="job-figures" class="job-figures">
          <span id="job-turns">{Format.counted(@job.turns, "turn")}</span>
          · <span id="job-usage" title={Format.exact(@spent)}>{Format.windows(@spent) || "—"}</span>
          · {Format.duration(@job)}
        </p>

        <%!-- Which is which, once there is an outcome to name: a running job has neither. --%>
        <p :if={@job.declared_outcome || @job.outcome} id="job-caption" class="job-caption">
          <%= if @job.declared_outcome && @job.outcome do %>
            What the agent declared, then what the engine concluded.
          <% else %>
            The engine's outcome. The agent declared nothing.
          <% end %>
        </p>

        <%!-- Only when memory was the trouble, so it is seen without opening the stream
              (`docs/design/capacity.md` § Memory, which a job holds rather than spends). --%>
        <p :if={@memory} id="job-memory" class="job-memory">{Memory.words(@memory)}</p>

        <%!-- A job parked for a person's decision on its request says so where a job waiting on
              anything else says why (`docs/design/ui.md` § Access). --%>
        <p :if={:access in @waiting_on} id="job-wait" class="job-caption">waiting for access</p>
      </header>

      <section id="job-stand" class="job-stand" aria-label="Where it stands">
        <div class="job-stand-plan">
          <.eyebrow>Its plan</.eyebrow>
          <div :if={@plan != []} id="job-plan" class="job-plan"><.checklist todos={@plan} /></div>
          <p :if={@plan == []} class="job-none">no plan written</p>

          <div :if={length(@attempts) > 1} id="job-attempts" class="job-attempts">
            <.eyebrow>Attempts this visit</.eyebrow>
            <ul>
              <li :for={attempt <- @attempts} id={"attempt-#{attempt.id}"} class="job-attempt">
                <span class="job-dim">#{attempt.attempt}</span>
                <.outcome :if={attempt.outcome} value={to_string(attempt.outcome)} />
                <.job_status :if={is_nil(attempt.outcome)} status={attempt.status} />
                <span class="job-dim">{Format.counted(attempt.turns, "turn")}</span>
                <.link
                  :if={attempt.id != @job.id}
                  navigate={job_path(@project, @ticket, attempt)}
                  class="job-attempt-open"
                >
                  Open ›
                </.link>
                <span :if={attempt.id == @job.id} class="job-attempt-open job-dim">this one</span>
              </li>
            </ul>
          </div>
          <%!-- What people gave the job, oldest first, and why. Absent for a job nobody extended:
                an empty heading would say it might have been. A note is text, shown as typed. --%>
          <div :if={@extensions != []} id="job-extensions" class="job-attempts">
            <.eyebrow>{if length(@extensions) == 1, do: "Extension", else: "Extensions"}</.eyebrow>
            <ul>
              <li :for={e <- @extensions} id={"extension-#{e.record.id}"} class="job-run">
                <span class="job-run-head">
                  <span class="job-dim">extension {e.number}</span>
                  <span title={Format.exact(e.record.tokens)}>
                    +{ForgeCore.Usage.format(e.record.tokens)}<span :if={e.record.turns}>, +{e.record.turns} turns</span>, +{ForgeCore.Duration.format(
                      e.record.timeout_ms
                    )}
                  </span>
                </span>
                <span class="job-run-kinds">
                  {e.who || "a person"} · {Calendar.strftime(e.record.inserted_at, "%m-%d %H:%M")}
                </span>
                <span :if={e.raise} class="job-run-kinds">
                  cap raised {ForgeCore.Usage.format(e.raise.from_tokens)} → {ForgeCore.Usage.format(
                    e.raise.to_tokens
                  )}
                </span>
                <span
                  :if={e.record.note}
                  id={"extension-#{e.record.id}-note"}
                  class="job-run-kinds whitespace-pre-wrap [overflow-wrap:anywhere]"
                >{e.record.note}</span>
              </li>
            </ul>
          </div>
          <%!-- What each process used (ticket 43): windows with the exact weighted tokens in the
                title, and its tokens by kind — a converted run has none, only the dollars the
                migration read, and says so. --%>
          <div :if={@runs != []} id="job-runs" class="job-attempts">
            <.eyebrow>{if length(@runs) == 1, do: "Run", else: "Runs"}</.eyebrow>
            <ul>
              <li :for={{run, n} <- Enum.with_index(@runs, 1)} id={"run-#{run.id}"} class="job-run">
                <span class="job-run-head">
                  <span class="job-dim">run {n}</span>
                  <span title={Format.exact(run.usage)}>{Format.windows(run.usage) || "—"}</span>
                </span>
                <%!-- What it ran on, by the viewer's right to the name, and how it ended when a usage
                      limit ended it. --%>
                <span
                  :if={match?({:own, _}, run_credential(run, @credentials))}
                  id={"run-#{run.id}-credential"}
                  class="job-run-kinds max-w-full truncate"
                  title={elem(run_credential(run, @credentials), 1)}
                >
                  on {elem(run_credential(run, @credentials), 1)}
                </span>
                <span
                  :if={run_credential(run, @credentials) == :other}
                  id={"run-#{run.id}-credential"}
                  class="job-run-kinds"
                >
                  on another member's credential
                </span>
                <span
                  :if={MapSet.member?(@limited_runs, run.id)}
                  id={"run-#{run.id}-limited"}
                  class="job-run-kinds text-warning"
                >
                  stopped by its usage limit
                </span>
                <%!-- **A run lists its tokens per model** when the worker said which model used them
                      (`job_runs.models`): a head line each with the model's class and its share of
                      the run's figure, and its tokens by kind beneath. A run with none — recorded
                      before ticket 120 and not restated, or by an older worker — keeps today's single
                      line. A Claude model in no class is flagged; a Codex model never is. --%>
                <div
                  :for={{part, i} <- Enum.with_index(run_parts(run, @job) || [])}
                  id={"run-#{run.id}-model-#{i}"}
                  class="job-run-part"
                >
                  <span class="job-run-head">
                    <span class="job-run-model">
                      <span class="job-dim min-w-0 truncate" title={part.name || part.label}>
                        {part.label}
                      </span>
                      <span :if={part.class} class="job-dim flex-none">· {part.class}</span>
                    </span>
                    <span class="job-dim flex-none" title={Format.exact(part.share)}>
                      {part_windows(part.share)}
                    </span>
                  </span>
                  <span class="job-run-kinds">{Format.kinds(part.tokens)}</span>
                  <span :if={part.flagged?} class="job-run-kinds text-warning">
                    in no model class: counted at the common weights
                  </span>
                </div>
                <span
                  :if={run_parts(run, @job) == nil && Format.kinds(run.tokens)}
                  class="job-run-kinds"
                >
                  {Format.kinds(run.tokens)}
                </span>
                <span :if={run.converted} class="job-run-kinds">converted from dollars</span>
                <%!-- Which extension reopened it, and — when the worker says so — that it could not
                      resume the session and started from the prompt (`docs/design/ui.md`). Only a
                      run an extension reopened: the worker says `resumed: false` of a job's first
                      run too, which had no session to resume. --%>
                <span :if={run.extension_id} id={"run-#{run.id}-extension"} class="job-run-kinds">
                  extension {extension_number(@extensions, run.extension_id)}
                </span>
                <span
                  :if={run.extension_id && run.resumed == false}
                  id={"run-#{run.id}-cold"}
                  class="job-run-kinds"
                >
                  started without its session
                </span>
              </li>
            </ul>
          </div>
        </div>

        <Access.section
          :if={@access}
          job={@job}
          project={@project.name}
          grant={@access.grant}
          request={@access.request}
          me={@current_scope.user.id}
          admin={@access.admin}
          words={@access.words}
          error={@access_error}
          now={@now}
        />

        <div class="job-stand-facts">
          <.eyebrow>This job</.eyebrow>
          <.fact_list id="job-facts" dense>
            <:fact label="state">{@job.state}</:fact>
            <:fact label="attempt">#{@job.attempt}</:fact>
            <:fact :if={@began} label="began">
              <span id="job-began">{@began.how}</span>
              <span :if={@began.why} class="job-dim"> · {@began.why}</span>
            </:fact>
            <:fact :if={@began} label="chosen by">
              <span id="job-chosen-by">{@began.by}</span>
            </:fact>
            <:fact :if={@start_failed} label="start failed">
              <span id="job-start-failed" class="text-warning">{@start_failed}</span>
            </:fact>
            <:fact label="started">{started(@job, @runs, @now)}</:fact>
            <%!-- The ceiling beside the figure and named as what it bounds: per run. A spec made
                  without a budget — a fixture's, a look's — has none to name. --%>
            <:fact label="turns">
              {@job.turns}<span :if={@spec.budget}> · {@spec.budget.turns} turns per run</span>
            </:fact>
            <:fact label="usage">
              <span title={Format.exact(@spent)}>{Format.windows(@spent) || "—"}</span>
              <span :if={@job.usage_converted} class="job-dim"> · converted from dollars</span>
            </:fact>
            <:fact label="harness">
              <span id="job-harness">{Forge.Jobs.harness_line(@job, @project)}</span>
            </:fact>
            <:fact label="model">{model(@job)}</:fact>
            <%!-- The credential the job is on now, to its owner alone: a name is its owner's
                  (`docs/design/credentials.md` § Swapping a credential in place). --%>
            <:fact :if={Map.has_key?(@credentials, @job.credential_id)} label="credential">
              <span
                id="job-credential"
                class="block max-w-full truncate"
                title={@credentials[@job.credential_id]}
              >
                {@credentials[@job.credential_id]}
              </span>
            </:fact>
            <:fact :if={machine(@job, @runs)} label="worker">{machine(@job, @runs)}</:fact>
            <:fact label="branch">{@spec.branch}</:fact>
            <:fact label="base">{Diff.short(@ticket.base_commit)}</:fact>
            <:fact :if={@held != []} label="secrets">
              <span class="job-secrets">
                <span :for={run <- @held} class="block">{held_line(run)}</span>
              </span>
            </:fact>
            <:fact label="environment">{@spec.env || "none"}</:fact>
            <:fact label="read">
              <span class="job-read">{read_line(@reads)}</span>
            </:fact>
            <:fact :if={@job.harness_session_id} label="session">
              {@job.harness_session_id}
            </:fact>
          </.fact_list>
        </div>
      </section>

      <section id="job-work" class="job-work">
        <.segmented
          id="job-panes"
          size="sm"
          on_select="pane"
          value={@pane}
          options={[
            {"Stream #{@stream.count}", "stream"},
            {"Manifest", "manifest"},
            {"Wrote #{length(@written) + length(@pages)}", "wrote"}
          ]}
        />

        <.stream
          :if={@pane == "stream"}
          job={@job}
          spec={@spec}
          stream={@stream}
          raw={@raw}
          failures={@failures}
          transcripts={@transcripts}
          show={@show}
        />
        <.manifest
          :if={@pane == "manifest"}
          job={@job}
          spec={@spec}
          written_names={@written_names}
          refusals={@refusals}
        />
        <.wrote
          :if={@pane == "wrote"}
          project={@project}
          ticket={@ticket}
          written={@written}
          pages={@pages}
        />
      </section>
    </div>
    """
  end

  attr :project, :map, required: true
  attr :ticket, :map, required: true
  attr :job, :map, required: true
  attr :spec, :map, required: true
  attr :runs, :list, required: true

  # The drill-in's back row (`6c`, `6e`): back to the ticket's Steps, where every one of its jobs
  # is, then which job this is and where it ran.
  defp back_row(assigns) do
    ~H"""
    <div class="job-back-row">
      <.link navigate={~p"/tickets/#{@project.name}/#{@ticket.number}?tab=steps"} class="job-back">
        ‹ Steps
      </.link>
      <span id="job-name" class="job-name">{job_name(@job, @spec)}</span>
      <span :if={machine(@job, @runs)} class="job-dim">{machine(@job, @runs)}</span>
    </div>
    """
  end

  attr :job, :map, required: true
  attr :spec, :map, required: true
  attr :stream, :any, required: true
  attr :raw, :any, required: true
  attr :failures, :any, required: true
  attr :transcripts, :list, required: true
  attr :show, :string, required: true

  defp stream(assigns) do
    {entries, earlier} = transcript(assigns.stream)

    assigns =
      assign(assigns,
        entries: Enum.zip(entries, minutes(Enum.map(entries, &at/1))),
        earlier: earlier
      )

    ~H"""
    <%!-- One switch on the page, the panes'; what the stream shows is a quiet toggle in its head,
          and the prompt is an input, so it is the Manifest's (UX pass, B14). --%>
    <div class="job-stream-head">
      <span class="job-dim">{WorkScreen.stream_heading(@job, @stream.count)}</span>
      <%!-- In the head's own mono, in danger ink, while the job has a failure — counted by the
            database and not by what is held: pressed, it reads back to the first one when it is
            older than the page, and scrolls to it. It was a full-width outline button that read as
            the page's primary act (UX pass, B15). --%>
      <button
        :if={@show == "transcript" and elem(@failures, 0) > 0}
        type="button"
        id="job-first-error"
        phx-click="first-failure"
        class="job-first-error"
      >
        ✗ {elem(@failures, 0)} failed · first ↑
      </button>
      <button
        type="button"
        id="job-raw-toggle"
        phx-click="show"
        value={if @show == "raw", do: "transcript", else: "raw"}
        phx-value-value={if @show == "raw", do: "transcript", else: "raw"}
        aria-pressed={to_string(@show == "raw")}
        class="job-raw-toggle"
      >
        raw log
      </button>
    </div>

    <.scroll_pane
      :if={@show == "transcript"}
      id="job-stream"
      height={nil}
      class="job-pane"
      chains_on_phone
    >
      <WorkScreen.load_older :if={@stream.more} id="job-earlier" event="more" class="job-earlier">
        ▸ {if @earlier > 0, do: "#{@earlier} earlier", else: "earlier"}
      </WorkScreen.load_older>
      <ol id="job-events" class="job-entries" data-scroll-items>
        <li
          :for={{entry, minute} <- @entries}
          :key={seq(entry)}
          id={"job-events-#{seq(entry)}"}
          class="job-entry"
          data-minute={minute}
        >
          <span class="job-entry-time">{clock(at(entry))}</span>
          <div class="job-entry-main">
            <%= case entry do %>
              <% {:action, _event, action} -> %>
                <div data-activity="action"><.line line={{:one, action}} /></div>
              <% {:event, %{type: "job.harness.text"} = event} -> %>
                <%!-- The agent's words as the transcript draws them: a box, its Markdown
                      rendered, never clipped (`ui.md` § Activity: the whole of an agent's text). --%>
                <div class="job-said" data-said="agent">
                  <div class="doc msg">{Markdown.to_html(event.payload["text"], %{})}</div>
                </div>
              <% {:event, %{type: "job.swept"} = event} -> %>
                <WorkScreen.swept_line event={event} transcripts={@transcripts} />
              <% {:event, event} -> %>
                <%!-- A memory row's type in `warning`: not waiting on a person, and not an error
                      either (`docs/design/capacity.md` § Memory). --%>
                <span class={[
                  "job-entry-type",
                  String.ends_with?(event.type, "error") && "text-danger",
                  event.type == "job.harness.memory" && "text-warning"
                ]}>
                  {String.replace_prefix(event.type, "job.harness.", "")}
                </span>
                <div class="job-entry-detail"><.clip text={Forge.Events.detail(event)} /></div>
            <% end %>
          </div>
        </li>
      </ol>
      <p :if={@job.status == :finished} id="job-stream-end" class="job-stream-end">
        finished · {@job.outcome} · {clock(@job.finished_at)}
      </p>
    </.scroll_pane>

    <div :if={@show == "transcript"} class="job-stream-foot">
      <%!-- Only when there is something behind it. --%>
      <button
        :if={@stream.notice_count > 0}
        type="button"
        phx-click="notices"
        id="job-notices"
        class="ui-btn ui-btn--secondary ui-btn--md"
      >
        {if @stream.notices, do: "Hide", else: "Show"} {@stream.notice_count} harness notices
      </button>
    </div>

    <.raw_log :if={@show == "raw"} raw={@raw} />
    """
  end

  attr :raw, :any, required: true

  # Every event as it was recorded, oldest first, nothing paired and nothing hidden: the record the
  # transcript is drawn from. Paged from the end, as the transcript is.
  defp raw_log(assigns) do
    events = JobStream.held(assigns.raw)

    assigns =
      assign(assigns,
        events: Enum.zip(events, minutes(Enum.map(events, & &1.inserted_at))),
        earlier: max(assigns.raw.count - length(events), 0)
      )

    ~H"""
    <.scroll_pane id="job-raw-pane" height={nil} class="job-pane" chains_on_phone>
      <WorkScreen.load_older :if={@raw.more} id="job-raw-earlier" event="more" class="job-earlier">
        ▸ {if @earlier > 0, do: "#{@earlier} earlier", else: "earlier"}
      </WorkScreen.load_older>
      <ol id="job-raw" class="job-entries" data-scroll-items>
        <li
          :for={{event, minute} <- @events}
          :key={event.seq}
          id={"job-raw-#{event.seq}"}
          class="job-entry"
          data-minute={minute}
        >
          <span class="job-entry-time">{clock(event.inserted_at)}</span>
          <div class="job-entry-main">
            <span class="job-entry-type">{event.type}</span>
            <div class="job-entry-detail"><.clip text={Forge.Events.detail(event)} /></div>
          </div>
        </li>
      </ol>
    </.scroll_pane>
    """
  end

  attr :job, :map, required: true
  attr :spec, :map, required: true
  attr :written_names, :any, required: true
  attr :refusals, :map, required: true

  # "from planning on done · the engine took it": the arrival's own words, without its comment,
  # which is drawn as the person wrote it.
  defp arrival_line(%{"from" => from} = entered) do
    on = if entered["outcome"], do: " on #{entered["outcome"]}", else: ""
    who = if entered["by"] == "person", do: "a person took it", else: "the engine took it"
    "from #{from}#{on} · #{who}"
  end

  defp manifest(assigns) do
    ~H"""
    <div id="job-manifest" class="job-manifest">
      <%!-- What the job was handed to do, first: an input like the rest of the manifest, folded
            because it is long and read once (UX pass, B14). --%>
      <details
        :if={@spec.prompt}
        id="job-prompt"
        class="job-prompt-fold"
        phx-mounted={Actions.keep_open()}
      >
        <summary class="job-prompt-summary">The prompt it was given</summary>
        <pre id="state-prompt" class="job-prompt">{@spec.prompt}</pre>
      </details>

      <%!-- How the ticket arrived on this visit, and the comment it came with: a transition's, a
            rejection's, or the note a person wrote when they ran the state again — text, as typed
            (`docs/design/job-prompt.md` § How the job arrived). Nothing for a job that arrived from nothing (the first visit
            to the first state). --%>
      <div :if={@spec.entered} id="job-arrival">
        <.eyebrow>How it arrived</.eyebrow>
        <p class="job-dim">{arrival_line(@spec.entered)}</p>
        <p
          :if={is_binary(@spec.entered["comment"]) and @spec.entered["comment"] != ""}
          id="job-arrival-comment"
          class="job-prompt whitespace-pre-wrap [overflow-wrap:anywhere]"
          phx-no-format
        >{@spec.entered["comment"]}</p>
      </div>

      <.eyebrow>Pinned manifest</.eyebrow>
      <.fact_list dense>
        <:fact label="commit">{Diff.short(@spec.commit)}</:fact>
        <:fact :if={@spec.budget} label="budget">
          {@spec.budget.turns} turns per run · {Format.windows(@spec.budget.tokens) || "—"} · {ForgeCore.Duration.format(
            Forge.Jobs.own_timeout_ms(@job)
          )} per run
        </:fact>
      </.fact_list>

      <.eyebrow>Inputs, at their exact version</.eyebrow>
      <ul class="job-list">
        <li :for={input <- @spec.inputs} class="job-list-row">
          <span class="truncate">{input.name}</span>
          <span class="job-dim">v{input.version}</span>
        </li>
        <li :if={@spec.inputs == []} class="job-none">none</li>
      </ul>

      <.eyebrow>Allowed outcomes</.eyebrow>
      <ul class="job-list">
        <li :for={name <- @spec.outcomes} class="job-list-row">
          <.outcome value={name} />
          <span :if={name == @job.declared_outcome} class="job-dim">← declared</span>
        </li>
      </ul>

      <%!-- What it declared, and what it actually wrote. A job that failed for a missing output
            appears in the first list and not the second, and that difference is the whole story
            of the run. The declaration is drawn as written, marker and all, and looked up by the
            name the artifact is really recorded under: a presentation declared `deck.md!`
            arrives as `deck.md`, and comparing the raw string would call every one of them "not
            written". --%>
      <.eyebrow>Declares</.eyebrow>
      <ul class="job-list">
        <li
          :for={{name, recorded, missing} <- declared(@spec, @written_names, @refusals)}
          class={["job-declared", missing && "job-dim"]}
        >
          {name}<span :if={missing}> not written</span><span
            :if={Map.has_key?(@refusals, recorded)}
            class="text-danger"
          > refused</span>
          <%!-- A refused document is not kept, so why is only here: the reason a job ended
                `error` having written its document. --%>
          <pre
            :if={Map.has_key?(@refusals, recorded)}
            id={"refused-#{recorded}"}
            class="job-refusal"
          >{@refusals[recorded]}</pre>
        </li>
        <li :if={@spec.produces == []} class="job-none">nothing</li>
      </ul>
    </div>
    """
  end

  attr :project, :map, required: true
  attr :ticket, :map, required: true
  attr :written, :list, required: true
  attr :pages, :list, default: []

  # What the job produced, each with its type's tile: a text one read where it is with its bytes
  # one button further (`ui.md` § Reading an artifact), anything else linked to its exact bytes
  # (§ Addressable artifact versions) — a page, once, and linked to the page (§ Pages).
  defp wrote(assigns) do
    ~H"""
    <ul id="job-wrote" class="job-wrote">
      <li :for={page <- @pages} id={"wrote-page-#{page.name}"}>
        <.link href={page.href} class="job-file">
          <FileType.file_icon artifact={%{name: page.name, kind: :page}} />
          <span class="job-file-name">{page.name}</span>
          <span class="job-dim">v{page.version}</span>
          <span class="job-dim" aria-hidden="true">›</span>
        </.link>
      </li>
      <li :for={{artifact, version} <- @written}>
        <ForgeWeb.Peek.peek
          id={ForgeWeb.Peek.id("wrote", artifact.name, version.version)}
          where={ForgeWeb.ArtifactRead.ticket(@project.name, @ticket)}
          name={artifact.name}
          version={version.version}
          kind={artifact.kind}
          class="job-file"
        >
          <FileType.file_icon artifact={artifact} />
          <span class="job-file-name">{artifact.name}</span>
          <span class="job-dim">v{version.version}</span>
        </ForgeWeb.Peek.peek>
      </li>
      <li :if={@written == [] and @pages == []} class="job-none">this run wrote nothing</li>
    </ul>
    """
  end

  defp kept_words(%{warm_kept: true, warm_size: size}) when is_integer(size),
    do: "kept as this ticket's warm build (#{ForgeWeb.Blob.size_label(size)})"

  defp kept_words(%{warm_kept: true}), do: "kept as this ticket's warm build"

  defp kept_words(%{warm_unkept: reason}) when is_binary(reason),
    do: "not kept as this ticket's warm build: " <> ForgeCore.WarmBuild.reason_sentence(reason)

  defp kept_words(_job), do: "not kept as this ticket's warm build"

  # How big a binary script is, from what the spec carries: the bytes' count, or nothing more than
  # *size unknown* when the base64 does not decode (a spec the platform wrote always does).
  defp binary_size(base64) when is_binary(base64) do
    case Base.decode64(base64) do
      {:ok, bytes} -> Format.counted(byte_size(bytes), "byte")
      :error -> "size unknown"
    end
  end

  # `docs/design/ui.md` § The job page: a command's page is the job page with what a command has —
  # its exit status, the script as it ran, its argument vector, its commit, its timeout, the job
  # that invoked it and its log — and none of an agent's turns, budget or prompt.
  defp command_page(assigns) do
    command = assigns.spec.command

    assigns =
      assign(assigns,
        command: command,
        log:
          Enum.find(assigns.written, fn {artifact, _v} -> artifact.name == command["produces"] end),
        no_log: no_log(command, assigns.job),
        unpack_href: ~p"/tickets/#{assigns.project.name}/#{assigns.ticket.number}?details=archive"
      )

    # A stored log the archive took is not a link that opens: it says so (`ForgeWeb.ArchiveViews`).
    assigns = assign(assigns, :log_archived, log_archived(assigns.log, assigns.unpack_href))

    ~H"""
    <div id="job-page" class="job-page">
      <header class="job-head">
        <.back_row project={@project} ticket={@ticket} job={@job} spec={@spec} runs={@runs} />
        <div id="job-headline" class="job-headline">
          <.exit_status job={@job} class="job-outcome" />
        </div>
        <.stop_control stoppable={stoppable?(@job, @ticket)} refusal={@stop_refusal} />
        <%!-- Beside the duration and timeout, what the worker said of the warm build: stored per
              command so it survives a log that is unreadable or never came — where its tree came
              from, and whether its build was kept. A worker that does not report them leaves both
              nil and neither is drawn. --%>
        <p id="job-figures" class="job-figures break-words">
          {Format.duration(@job)} · timeout {command_timeout(@command)}<span
            :if={@job.warm_source}
            id="job-warm-source"
          > · started from {ForgeCore.WarmBuild.source_phrase(@job.warm_source)}<.link
            :if={@warm_from}
            id="job-warm-from"
            navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@warm_from.id}"}
            class="text-link"
          >, left by {@warm_from.command}</.link></span><span
            :if={@job.warm_kept != nil}
            id="job-warm-kept"
          > · {kept_words(@job)}</span>
        </p>
        <p :if={@wait} id="job-wait" class="job-caption">{@wait}</p>
        <p class="job-caption">The script's exit status, or the engine's reason it has none.</p>
        <BuildViews.steps :if={@steps} steps={@steps} worker_id={@job.worker_id} />
      </header>

      <section id="job-stand" class="job-stand" aria-label="As it ran">
        <div class="job-stand-facts">
          <.eyebrow>As it ran</.eyebrow>
          <.fact_list dense>
            <:fact label="arguments">
              <span id="command-args">{ForgeCore.Workflow.Command.argv(@command["args"])}</span>
            </:fact>
            <:fact label="commit">{Diff.short(@command["at"])}</:fact>
            <:fact label="script">{@command["run"]}</:fact>
            <:fact label="environment">{@spec.env || "none"}</:fact>
            <:fact :if={machine(@job, @runs)} label="worker">{machine(@job, @runs)}</:fact>
            <:fact :if={@held != []} label="secrets">
              <span class="job-secrets">
                <span :for={run <- @held} class="block">{held_line(run)}</span>
              </span>
            </:fact>
          </.fact_list>

          <.link
            :if={@job.parent_job_id}
            navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@job.parent_job_id}"}
            class="job-file"
          >
            <span class="job-file-name">invoked by {@job.state}</span>
            <span class="job-dim" aria-hidden="true">›</span>
          </.link>

          <.eyebrow>Log</.eyebrow>
          <%!-- The copy this command kept, while it is still on its machine: the explorer's way
                in (`docs/design/ui.md` § The explorer). --%>
          <.link
            :if={@build_copy}
            id="job-explore"
            navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/builds/#{@job.id}"}
            class="job-file"
          >
            <span class="job-file-name">Explore this build</span>
            <span class="job-dim" aria-hidden="true">›</span>
          </.link>
          <div :if={@log && @log_archived} id="command-log-archived" class="job-file">
            <FileType.file_icon artifact={elem(@log, 0)} />
            <span class="job-file-name">{elem(@log, 0).name}</span>
            <ForgeWeb.ArchiveViews.row_words archived={@log_archived} />
          </div>
          <ForgeWeb.Peek.peek
            :if={@log && !@log_archived}
            id="command-log-file"
            where={ForgeWeb.ArtifactRead.ticket(@project.name, @ticket)}
            name={elem(@log, 0).name}
            version={elem(@log, 1).version}
            kind={elem(@log, 0).kind}
            class="job-file"
          >
            <FileType.file_icon artifact={elem(@log, 0)} />
            <span class="job-file-name">{elem(@log, 0).name}</span>
            <span class="job-dim">v{elem(@log, 1).version}</span>
          </ForgeWeb.Peek.peek>
          <p :if={!@log} class="job-none">{@no_log}</p>
        </div>
      </section>

      <section id="job-work" class="job-work">
        <BuildViews.command_log log={@command_log} job={@job} unpack_href={@unpack_href} />
        <.eyebrow>Script</.eyebrow>
        <%!-- A script that is not text — an `.exe` a Windows command runs — is not drawn as text:
              its bytes are what the worker was given and a `<pre>` of them would be noise. --%>
        <p :if={@command["script_base64"]} id="command-script-binary" class="job-none">
          binary script, {binary_size(@command["script_base64"])}
        </p>
        <pre :if={!@command["script_base64"]} id="command-script" class="job-prompt">{@command["script"]}</pre>
      </section>
    </div>
    """
  end
end
