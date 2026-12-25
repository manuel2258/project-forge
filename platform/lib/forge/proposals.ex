defmodule Forge.Proposals do
  @moduledoc """
  Ticket proposals: an agent saying a ticket should exist, and a person deciding.

  The standard is `docs/design/ticket-proposals.md`. In one paragraph: any job may propose and
  no job may write, a proposal is one document artifact at one version scoped to the job that
  wrote it, and accepting it admits it — `Forge.Tickets.prepare_admission/2` and
  `Forge.Tickets.put_admit/5` inside `accept/4`'s own transaction, so the ticket and the decision
  are one write. A proposal is a `ticket` document that has not been admitted yet.

  Nothing here creates a ticket on its own. `accept/4` takes the acting user because admission
  is the human act that widens the envelope, which is the only reason an agent is allowed to
  propose freely in the first place.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.{Artifacts, Events, Projects, Repo, Tickets}
  alias Forge.Artifacts.{Artifact, Version}
  alias Forge.Jobs.Job
  alias Forge.Proposals.{Decision, Queued}
  alias ForgeCore.{Proposal, Workflow}

  require Logger

  # The longest artifact name that is safe to store *and* to write as a filename.
  #
  # Two limits meet here and they count different things. `artifacts.name` is `varchar(255)`,
  # which counts characters; the backlog writes the same name as a file, and a filesystem
  # component is 255 *bytes*. A name within 255 bytes satisfies both, because a string of at
  # most 255 bytes is at most 255 characters — the reverse does not hold, which is the trap: a
  # 62-character multibyte name fits the column and then makes every later job on the project
  # fail at start with ENAMETOOLONG.
  @max_artifact_name_bytes 255

  @doc """
  How many proposals one job may write (`docs/design/ticket-proposals.md` § Any job, and its limit):
  its state's `proposals` read from the ticket's pinned workflow — 0 to 5 — else the platform's
  default of two, `Forge.Jobs.config(:max_proposals_per_job, 2)`. A project chat has no workflow and
  takes the default. **A conversation's counts per turn**, a workflow job's over what it already
  stored (`put_from_result/4`).
  """
  @spec limit(Job.t()) :: non_neg_integer()
  def limit(%Job{ticket_id: ticket_id, state: state}) when is_binary(ticket_id) do
    with %Forge.Tickets.Ticket{} = ticket <- Repo.get(Forge.Tickets.Ticket, ticket_id),
         {:ok, workflow} <- Tickets.parsed_workflow(ticket),
         %ForgeCore.Workflow.State{proposals: limit} when is_integer(limit) <-
           Workflow.state(workflow, state) do
      limit
    else
      _no_declared_limit -> default_limit()
    end
  end

  def limit(%Job{}), do: default_limit()

  defp default_limit, do: Forge.Jobs.config(:max_proposals_per_job, 2)

  @doc """
  Adds the steps recording a finished run's proposals to `multi`.

  Called from the one place a job's result is written, so a proposal and the job that made it
  land in the same transaction. Proposals beyond `cap/0` are **refused loudly** — an event
  names each one — rather than dropped: the whole point of this path is that nothing an agent
  said goes missing in silence.

  **What a proposal writes is the platform's reading of its text, not the worker's**: every `raw`
  is parsed again here, so a worker of an earlier release — which refuses `priority:` and
  `depends:` and sends the text as unreadable — still has them stored readable, and a
  conversation's proposals keep the type they suggest.

  **A version that starts a wait is a queue item** (`queued_proposals`): a new file, a revision of
  one whose latest version is decided, and (`reopen/2`) a reopen. A revision of an undecided
  proposal leaves its item, or its absence, alone. The artifact's row is locked first, so a decision
  and a rewrite cannot cross. The steps are `{:proposal_wait, file}`, which `announce/1` reads once
  the transaction has committed.

  Recording is **idempotent by content**, which is what makes it safe to call more than once for
  one job. A conversation collects its proposals every turn and `out/proposals/` accumulates, so
  turn five re-reports what turn one wrote; a workflow job resumed after a blocking question does
  the same. Writing those again as new versions would reopen a proposal the operator had already
  decided, because a decision attaches to a version and the newest one would have none.
  """
  @spec put_from_result(Multi.t(), Job.t(), map(), map()) :: Multi.t()
  def put_from_result(multi, %Job{} = job, proposals, invalid) do
    stored = stored_proposals(job.id)
    {proposals, invalid} = reparse(proposals, invalid)

    {named, unnameable} =
      proposals
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.split_with(fn {file, _proposal} -> storable_name?(file) end)

    invalid =
      Enum.into(unnameable, invalid, fn {file, _} ->
        {file, %{"reason" => too_long_reason(), "raw" => nil}}
      end)

    # An unreadable proposal is written too, as the text the agent wrote. § Malformed degrades,
    # never drops promises it is "kept verbatim as a version"; recording a filename and an error
    # message in an event is not keeping it, and left nothing for a person to look at. It stays
    # open and unacceptable — `accept/4` re-parses — so the operator sees what was written and
    # declines it, which is the whole point of not dropping it.
    texts =
      Enum.map(named, fn {file, %Proposal{} = proposal} ->
        {file, Proposal.to_document(proposal)}
      end) ++ keepable(invalid)

    # What this job was already refused is not new either: it was never stored, so without this a
    # file refused on turn one — which `out/proposals/` reports again on every later turn — would
    # count as new on turn two and fit. A *rewrite* of it is another text, and is new. **Only a file
    # that is not stored is asked**: for a stored one the text may be what was refused earlier and
    # is now a revision back to it (turn one refused X, turn two stored Y, turn three writes X),
    # which is never what the limit refuses.
    refused_before = refused_digests(job.id)

    fresh =
      Enum.reject(texts, fn {file, text} ->
        case Map.get(stored, Workflow.proposal_artifact(file)) do
          %{text: ^text} -> true
          nil -> MapSet.member?(refused_before, {file, digest(text)})
          _revised -> false
        end
      end)

    # The limit is on the job, not on the call: a conversation that could add a limit's worth every
    # turn would have no limit at all, so what is already stored counts against a workflow job's —
    # but not against a conversation's, which counts per turn: a person starts every turn, so the
    # flood the limit guards against cannot come from one. A *revision* of something already stored
    # is not a new proposal, so it is never what the limit refuses.
    {revised, added} =
      Enum.split_with(fresh, fn {file, _text} ->
        Map.has_key?(stored, Workflow.proposal_artifact(file))
      end)

    room = limit(job) - if(job.kind == :chat, do: 0, else: map_size(stored))
    {new_kept, refused} = Enum.split(added, max(room, 0))

    multi =
      Enum.reduce(revised ++ new_kept, multi, fn {file, text}, multi ->
        multi
        |> lock_artifact(job, file)
        |> Artifacts.put_version(
          {:proposal, file},
          {:job, job.id},
          Workflow.proposal_artifact(file),
          :document,
          {:job, job.id},
          # `parse: false` is load-bearing rather than an optimisation, and not for the reason
          # it first looks. Without it `put_version/7` runs `Document.parse/1`, which returns
          # `{:error, {:invalid_document, _}}` for text it cannot read — and this multi is the
          # one where a job's whole result is recorded. A proposal with a malformed `question`
          # block would therefore take the job's documents, cost, outcome and event down with
          # it, and the run would look as though it had never reported.
          #
          # It also stops `Question` rows being written against a finished job's artifact.
          # Those are dead rather than dangerous — `open_questions/1` is scoped by `ticket_id`
          # and a proposal is scoped to its job, so the queue never sees them — which is worth
          # saying because the opposite is the obvious guess.
          # See `docs/design/ticket-proposals.md` § Shape.
          %{content: text, parse: false}
        )
        |> put_wait(job, file)
      end)

    multi
    |> log_refused(job, refused)
    |> log_invalid(job, invalid)
  end

  # Both parsers read the same text; the platform's is the newer. A proposal the worker sent
  # readable is parsed again from its `raw` (it may carry what the worker's parser dropped), one it
  # sent as unreadable may be readable now (a `priority:` line a worker of an earlier release
  # refused), and one that is not stays as it was. No `raw` — a file that could not be opened —
  # is left alone.
  defp reparse(proposals, invalid) do
    {kept, now_unreadable} =
      Enum.reduce(proposals, {%{}, %{}}, fn {file, %Proposal{raw: raw} = proposal}, {ok, bad} ->
        case is_binary(raw) && Proposal.parse(raw) do
          {:ok, parsed} ->
            {Map.put(ok, file, parsed), bad}

          {:error, errors} ->
            {ok, Map.put(bad, file, %{"reason" => ForgeCore.Error.format(errors), "raw" => raw})}

          false ->
            {Map.put(ok, file, proposal), bad}
        end
      end)

    {readable, still} =
      Enum.reduce(invalid, {kept, now_unreadable}, fn {file, why}, {ok, bad} ->
        case is_binary(why["raw"]) && Proposal.parse(why["raw"]) do
          {:ok, parsed} -> {Map.put(ok, file, parsed), bad}
          _unreadable -> {ok, Map.put(bad, file, why)}
        end
      end)

    {readable, still}
  end

  # The artifact's row, locked, before a new version of it is written: a decision on it takes the
  # same lock, so one that has begun finishes first and this reads it. A file that has no artifact
  # yet has nothing to lock.
  defp lock_artifact(multi, job, file) do
    Multi.run(multi, {:proposal_lock, file}, fn repo, _changes ->
      artifact =
        repo.one(
          from a in Artifact,
            where: a.job_id == ^job.id and a.name == ^Workflow.proposal_artifact(file),
            lock: "FOR UPDATE"
        )

      {:ok, artifact && %{id: artifact.id, decided: decided_latest?(repo, artifact.id)}}
    end)
  end

  defp decided_latest?(repo, artifact_id) do
    latest =
      repo.one(from v in Version, where: v.artifact_id == ^artifact_id, select: max(v.version))

    latest != nil and
      repo.exists?(
        from v in Version,
          join: d in Decision,
          on: d.artifact_version_id == v.id,
          where: v.artifact_id == ^artifact_id and v.version == ^latest
      )
  end

  # A new file, or a revision of one whose latest version was decided, starts a wait: it is a queue
  # item from now (`since`). A revision of an undecided proposal does not — the item it has, or
  # lacks, stays as it is.
  defp put_wait(multi, job, file) do
    Multi.run(multi, {:proposal_wait, file}, fn repo, changes ->
      lock = changes[{:proposal_lock, file}]
      artifact = changes[{{:proposal, file}, :artifact}]
      starts? = lock == nil or lock.decided

      if starts? do
        {:ok, _row} = upsert_wait(repo, artifact.id, job.project_id)
        {:ok, artifact.id}
      else
        {:ok, nil}
      end
    end)
  end

  defp upsert_wait(repo, artifact_id, project_id) do
    repo.insert(
      %Queued{artifact_id: artifact_id, project_id: project_id, since: DateTime.utc_now(:second)},
      on_conflict: {:replace, [:since, :project_id]},
      conflict_target: :artifact_id
    )
  end

  @doc """
  What a committed transaction's proposals started waiting: pushes each to the members of its
  project and tells every page counting the queue. Called by `Forge.Jobs` and
  `Forge.Conversations` once their transaction has committed, **never inside it**, where a push
  could go out for a result that rolls back. `Push.Watch` is per ticket and a project chat's
  proposal has no ticket, so this is the `Forge.Schedules` precedent. Nothing to do for a
  transaction that began no wait.
  """
  @spec announce(map()) :: :ok
  def announce(changes) when is_map(changes) do
    ids = for {{:proposal_wait, _file}, id} <- changes, is_binary(id), do: id

    if ids != [] do
      items = items(nil, ids)

      for project_id <- items |> Enum.map(& &1.project.id) |> Enum.uniq(),
          do: Events.notify_queue(project_id)

      Enum.each(items, &Forge.Push.waiting/1)
    end

    :ok
  end

  # Checked here rather than left to the database, because the database's answer is a raise
  # rather than an error: `put_from_result/4` runs inside the multi that records the job's whole
  # result, so a name the column refuses takes the job's documents, cost, outcome and event with
  # it — and takes them again on every retry, because the worker re-sends until it is acked.
  # Refusing the name is the same trade `parse: false` makes for the content.
  defp storable_name?(file) do
    byte_size(Workflow.proposal_artifact(file)) <= @max_artifact_name_bytes
  end

  defp too_long_reason do
    "file name too long: a proposal is stored under its own name, which must fit in " <>
      "#{@max_artifact_name_bytes} bytes once prefixed"
  end

  # The latest version of every proposal this job has already recorded, keyed by artifact name.
  defp stored_proposals(job_id) do
    latest =
      from v in Version,
        group_by: v.artifact_id,
        select: %{artifact_id: v.artifact_id, version: max(v.version)}

    Repo.all(
      from v in Version,
        join: a in Artifact,
        on: a.id == v.artifact_id,
        join: l in subquery(latest),
        on: l.artifact_id == v.artifact_id and l.version == v.version,
        where: a.job_id == ^job_id and like(a.name, ^(proposal_prefix() <> "%")),
        select: {a.name, %{text: v.content, artifact_id: a.id}}
    )
    |> Map.new()
  end

  # The unreadable ones there is text to keep, under a name short enough to store. One with no
  # text — a symlink, a directory, a file that would not open — has nothing to keep, and its
  # reason in the event log is all there ever was.
  defp keepable(invalid) do
    for {file, %{"raw" => raw}} <- invalid,
        is_binary(raw),
        storable_name?(file),
        do: {file, raw}
  end

  defp log_refused(multi, _job, []), do: multi

  defp log_refused(multi, %Job{} = job, refused) do
    Events.log(multi, :proposals_refused, "proposal.refused", {:job, job.id}, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{
        "files" => Enum.map(refused, &elem(&1, 0)),
        "cap" => limit(job),
        "digests" => Map.new(refused, fn {file, text} -> {file, digest(text)} end)
      }
    })
  end

  # The files (with a digest of their text) this job has been refused, from the events that said so.
  defp refused_digests(job_id) do
    Repo.all(
      from e in Forge.Events.Event,
        where: e.job_id == ^job_id and e.type == "proposal.refused",
        select: e.payload
    )
    |> Enum.flat_map(fn payload -> Map.to_list(payload["digests"] || %{}) end)
    |> MapSet.new()
  end

  defp digest(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp log_invalid(multi, _job, invalid) when invalid == %{}, do: multi

  defp log_invalid(multi, %Job{} = job, invalid) do
    Events.log(multi, :proposals_invalid, "proposal.unreadable", {:job, job.id}, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{"reasons" => Map.new(invalid, fn {file, why} -> {file, why["reason"]} end)}
    })
  end

  @doc """
  Every open proposal on a project, oldest first.

  Open means the latest version of the proposal's artifact has no decision. A decision on an
  earlier version does not close it — the operator rewrote the title and what they decided
  about is not what is there now, which is the rule `docs/design/data-model.md` already states
  for approvals.
  """
  @spec open(String.t()) :: [%{artifact: Artifact.t(), version: Version.t(), job: Job.t()}]
  def open(project_id) do
    Repo.all(
      from [v, a, j] in open_query(),
        where: j.project_id == ^project_id,
        select: %{artifact: a, version: v, job: j}
    )
  end

  @doc """
  How many proposals are open across every project **and are not queue items**: the digest says
  *proposed* for those and counts the items under what waits on the person, so nothing is counted
  twice (`docs/design/ticket-proposals.md` § Where it surfaces). Counted rather than listed because
  the digest says a number.
  """
  @spec open_count() :: non_neg_integer()
  def open_count, do: Repo.aggregate(from([v] in unqueued(open_query()), select: v.id), :count)

  @doc """
  How many proposals are open and not queue items across the projects this user is a member of.

  The digest is assembled per reader, so its proposal count has to be too: a number that counts
  projects the reader cannot open is a number they cannot act on.
  """
  @spec open_count(Forge.Accounts.User.t()) :: non_neg_integer()
  def open_count(%Forge.Accounts.User{} = user) do
    project_ids = Enum.map(Forge.Projects.list(user), & &1.id)

    Repo.aggregate(
      from([v, _a, j] in unqueued(open_query()),
        where: j.project_id in ^project_ids,
        select: v.id
      ),
      :count
    )
  end

  @doc """
  How many proposals each of `job_ids` wrote, decided or not: what a conversation's row counts
  (`docs/design/ui.md` § Chats on the project page). One grouped query; a job that wrote none is
  absent.
  """
  @spec counts_by_job([String.t()]) :: %{String.t() => pos_integer()}
  def counts_by_job([]), do: %{}

  def counts_by_job(job_ids) do
    Repo.all(
      from a in Artifact,
        where: a.job_id in ^job_ids and like(a.name, ^(proposal_prefix() <> "%")),
        group_by: a.job_id,
        select: {a.job_id, count(a.id)}
    )
    |> Map.new()
  end

  @doc """
  What each conversation among `job_ids` was opened with — its first message's first line, or its
  first file's name when it was opened with files alone — for naming a batch of proposals by the
  chat that wrote it (`docs/design/ui.md` § Proposals). A job with no message is absent. The
  reading is `Forge.Conversations.opening_words/1`, the one query of a chat's first words.
  """
  @spec openings([String.t()]) :: %{String.t() => String.t()}
  def openings([]), do: %{}

  def openings(job_ids) do
    job_ids
    |> Forge.Conversations.opening_words()
    |> Map.new(fn {id, text} ->
      {id, text |> to_string() |> String.split("\n", trim: true) |> List.first("")}
    end)
  end

  # Narrows an open proposal query to those that are not queue items.
  defp unqueued(query) do
    from [v, a] in query,
      left_join: q in Queued,
      on: q.artifact_id == a.id,
      where: is_nil(q.artifact_id)
  end

  @typedoc "What became of a proposal a ticket's jobs wrote."
  @type fate ::
          {:open, %{queued: boolean()}}
          | {:declined, String.t() | nil}
          | {:admitted, Forge.Tickets.Ticket.t()}

  @doc """
  Every proposal the jobs of one ticket wrote, oldest first, each with what became of it as of its
  latest version (`docs/design/ui.md` § The details): `{:open, %{queued: boolean}}`, `{:declined,
  reason}` or `{:admitted, ticket}` — an admitted one links the ticket it became. A version that was
  reopened after a decline is open again; a version decided before a newer one is not what the
  proposal says now and is not what is listed.
  """
  @spec for_ticket(String.t()) :: [
          %{artifact: Artifact.t(), version: Version.t(), title: String.t() | nil, fate: fate()}
        ]
  def for_ticket(ticket_id) do
    latest =
      from v in Version,
        group_by: v.artifact_id,
        select: %{artifact_id: v.artifact_id, version: max(v.version)}

    Repo.all(
      from v in Version,
        join: a in Artifact,
        on: a.id == v.artifact_id,
        join: j in Job,
        on: j.id == a.job_id,
        join: l in subquery(latest),
        on: l.artifact_id == v.artifact_id and l.version == v.version,
        left_join: d in Decision,
        on: d.artifact_version_id == v.id,
        left_join: t in Forge.Tickets.Ticket,
        on: t.id == d.ticket_id,
        left_join: q in Queued,
        on: q.artifact_id == a.id,
        where: j.ticket_id == ^ticket_id and like(a.name, ^(proposal_prefix() <> "%")),
        order_by: [asc: v.inserted_at, asc: a.name],
        select: %{
          artifact: a,
          version: v,
          decision: d,
          ticket: t,
          queued: not is_nil(q.artifact_id)
        }
    )
    |> Enum.map(fn row ->
      %{
        artifact: row.artifact,
        version: row.version,
        title: title_of(row.version),
        fate: fate(row)
      }
    end)
  end

  defp fate(%{decision: nil, queued: queued}), do: {:open, %{queued: queued}}

  defp fate(%{decision: %Decision{decision: :declined, comment: comment}}),
    do: {:declined, comment}

  defp fate(%{decision: %Decision{decision: :accepted}, ticket: ticket}), do: {:admitted, ticket}

  defp title_of(%Version{content: content}) do
    case Proposal.parse(content || "") do
      {:ok, proposal} -> proposal.title
      {:error, _errors} -> nil
    end
  end

  @doc """
  The proposal a ticket was admitted from, and where it came from: `%{version_id, artifact, title,
  kind, job_id, from_ticket}` — `kind` `:chat` or `:workflow`, `from_ticket` `%{number, title}` of
  the ticket whose job or conversation wrote it, or nil for a project's own chat. Nil for a ticket
  that was not admitted from a proposal. One query, by `proposal_decisions.ticket_id`.
  """
  @spec origin(String.t()) :: map() | nil
  def origin(ticket_id), do: origins([ticket_id])[ticket_id]

  @doc "`origin/1` for many tickets in one query: `%{ticket_id => origin}`, those with none absent."
  @spec origins([String.t()]) :: %{String.t() => map()}
  def origins([]), do: %{}

  def origins(ticket_ids) do
    Repo.all(
      from d in Decision,
        join: v in Version,
        on: v.id == d.artifact_version_id,
        join: a in Artifact,
        on: a.id == v.artifact_id,
        join: j in Job,
        on: j.id == a.job_id,
        left_join: t in Forge.Tickets.Ticket,
        on: t.id == j.ticket_id,
        where: d.ticket_id in ^ticket_ids,
        select: %{
          ticket_id: d.ticket_id,
          version_id: v.id,
          artifact: a.name,
          content: v.content,
          kind: j.kind,
          job_id: j.id,
          number: t.number,
          ticket_title: t.title
        }
    )
    |> Map.new(fn row ->
      {row.ticket_id,
       %{
         version_id: row.version_id,
         artifact: row.artifact,
         title: title_of(%Version{content: row.content}),
         kind: row.kind,
         job_id: row.job_id,
         from_ticket: row.number && %{number: row.number, title: row.ticket_title}
       }}
    end)
  end

  # Every proposal artifact's latest version that nothing has decided, with its artifact and the
  # job that wrote it. The latest version is found by joining a grouped subquery rather than by
  # ordering and limiting, because the caller wants one row per proposal and several proposals
  # at once.
  defp open_query(only \\ :all) do
    latest =
      from v in Version,
        group_by: v.artifact_id,
        select: %{artifact_id: v.artifact_id, version: max(v.version)}

    # `:queued` finds the latest version of the proposals that are queue items alone: this is read
    # for every page's count of the queue, and grouping every version there is would make each page
    # as slow as the history is long. Leaving the join out changes no row it returns, only what it
    # reads: an equivalent mutant.
    latest =
      if only == :queued,
        do: from(v in latest, join: q in Queued, on: q.artifact_id == v.artifact_id),
        else: latest

    from v in Version,
      join: a in Artifact,
      on: a.id == v.artifact_id,
      join: j in Job,
      on: j.id == a.job_id,
      join: l in subquery(latest),
      on: l.artifact_id == v.artifact_id and l.version == v.version,
      left_join: d in Decision,
      on: d.artifact_version_id == v.id,
      where: like(a.name, ^(proposal_prefix() <> "%")) and is_nil(d.id),
      order_by: [asc: v.inserted_at, asc: a.name]
  end

  defp proposal_prefix, do: Workflow.proposal_artifact("")

  @doc "One proposal by the id of the version being decided, with everything a page needs."
  @spec get(String.t()) :: %{artifact: Artifact.t(), version: Version.t(), job: Job.t()} | nil
  def get(version_id) do
    Repo.one(
      from v in Version,
        join: a in Artifact,
        on: a.id == v.artifact_id,
        join: j in Job,
        on: j.id == a.job_id,
        where: v.id == ^version_id and like(a.name, ^(proposal_prefix() <> "%")),
        select: %{artifact: a, version: v, job: j}
    )
  end

  @doc """
  The queue items of the proposals that are open **and** queued (`queued_proposals`): one per
  proposal, oldest wait first, for the projects named (`nil`: every project; `artifact_ids`
  narrows to those proposals). A `Forge.Queue` item of kind `:proposal` with no ticket; its
  `ref` is `proposal:<artifact id>:<unix since>`, so a reopen — a new wait — is a new item, and
  `detail` is JSON-safe because the API serves it:

  `artifact_id`, `version_id`, `name`, `title` and `lead` (nil when unreadable), `body`,
  `readable`, `reason` (why it is unreadable), the suggestions `ticket_type`, `priority` and
  `depends`, and `source` — `%{kind: "ticket" | "chat", ticket: %{number, title, state} | nil,
  words: String.t()}`.
  """
  @spec items([String.t()] | nil, [String.t()] | nil) :: [map()]
  def items(project_ids, artifact_ids \\ nil) do
    rows =
      Repo.all(
        from [v, a, j] in Ecto.Query.exclude(open_query(:queued), :order_by),
          join: q in Queued,
          as: :queued,
          on: q.artifact_id == a.id,
          where: ^scope(project_ids, artifact_ids),
          order_by: [asc: q.since, asc: a.id],
          select: %{artifact: a, version: v, job: j, since: q.since, project_id: q.project_id}
      )

    tickets =
      from(t in Forge.Tickets.Ticket,
        where: t.id in ^(rows |> Enum.map(& &1.job.ticket_id) |> Enum.reject(&is_nil/1)),
        select: struct(t, [:id, :number, :title, :state])
      )
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    openings = openings(for %{job: %{kind: :chat, id: id}} <- rows, do: id)
    projects = Map.new(Enum.uniq(Enum.map(rows, & &1.project_id)), &{&1, Projects.get!(&1)})

    Enum.map(rows, fn row ->
      %{
        kind: :proposal,
        ticket: nil,
        project: projects[row.project_id],
        since: row.since,
        question: nil,
        ref: "proposal:#{row.artifact.id}:#{DateTime.to_unix(row.since)}",
        detail: detail(row, tickets, openings)
      }
    end)
  end

  defp scope(project_ids, nil) when is_list(project_ids),
    do: Ecto.Query.dynamic([queued: q], q.project_id in ^project_ids)

  defp scope(nil, nil), do: Ecto.Query.dynamic(true)

  defp scope(_project_ids, artifact_ids),
    do: Ecto.Query.dynamic([queued: q], q.artifact_id in ^artifact_ids)

  defp detail(%{artifact: artifact, version: version, job: job}, tickets, openings) do
    {readable, fields} =
      case Proposal.parse(version.content || "") do
        {:ok, proposal} ->
          {true,
           %{
             title: proposal.title,
             lead: Proposal.lead(proposal),
             body: proposal.body,
             reason: nil,
             ticket_type: proposal.ticket_type,
             priority: proposal.priority && Atom.to_string(proposal.priority),
             depends: proposal.depends
           }}

        {:error, errors} ->
          {false,
           %{
             title: nil,
             lead: nil,
             body: version.content || "",
             reason: ForgeCore.Error.format(errors),
             ticket_type: nil,
             priority: nil,
             depends: []
           }}
      end

    ticket = job.ticket_id && tickets[job.ticket_id]

    Map.merge(fields, %{
      artifact_id: artifact.id,
      version_id: version.id,
      name: artifact.name,
      readable: readable,
      source: source(job, ticket, openings[job.id])
    })
  end

  defp source(%Job{kind: :chat}, ticket, opening) do
    %{
      kind: "chat",
      ticket: ticket && ticket_fields(ticket),
      words:
        case {opening, ticket} do
          {nil, nil} -> "a conversation"
          {nil, ticket} -> "a conversation on ##{ticket.number}"
          {opening, _ticket} -> "the chat “#{String.slice(opening, 0, 80)}”"
        end
    }
  end

  defp source(%Job{}, nil, _opening), do: %{kind: "ticket", ticket: nil, words: "a job"}

  defp source(%Job{}, ticket, _opening),
    do: %{
      kind: "ticket",
      ticket: ticket_fields(ticket),
      words: "ticket ##{ticket.number} · #{ticket.title}"
    }

  defp ticket_fields(ticket),
    do: %{number: ticket.number, title: ticket.title, state: ticket.state}

  @doc "The decision on a version, or nil while it is still open."
  @spec decision(String.t()) :: Decision.t() | nil
  def decision(version_id),
    do: Repo.one(from d in Decision, where: d.artifact_version_id == ^version_id)

  @doc """
  Accepts a proposal: admits it as a ticket and records the decision, in one transaction.

  The admitted ticket pins the project's workflow **at accept time, not at propose time**, and
  the opposite reading is plausible enough to be worth stating. A proposal is not work in
  flight and holds nothing; it should run against whatever the project declares when a person
  says go, which may be long after an agent thought of it.

  The ticket type is the person's, `ticket_type`; failing that, the one the proposal suggests,
  if it names a type the project has **now** — the same reason the workflow pins at accept;
  failing that, none, which a project with several types refuses as no type chosen
  (`docs/design/ticket-types.md` § Proposals).
  """
  @spec accept(String.t(), term(), String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, Forge.Tickets.Ticket.t()} | {:error, term()}
  def accept(version_id, user_id, comment \\ nil, ticket_type \\ nil, opts \\ []) do
    # `on_hold` is the caller's: absent, the ticket is started, as `Tickets.put_admit/5` does for
    # the engine and the fixtures. The person's own door, `Forge.Operator.accept_proposal/5`, asks
    # them to say.
    with {:ok, found} <- fetch_open(version_id),
         {:ok, proposal} <- parse(found.version) do
      admit(found, proposal, user_id, comment, ticket_type, opts)
    end
  end

  # Admission and the decision in **one** transaction. They were two: `Tickets.admit/3`
  # committed and only then did the decision insert open its own, so any failure of the second
  # left a real ticket — numbered, branched, with a first job queued — that no decision pointed
  # at and no proposal came from, while the proposal stayed open to be accepted again. Two
  # concurrent accepts hit exactly that, every time.
  #
  # The unique index on `artifact_version_id` is now the guard rather than `fetch_open/1`'s
  # check-then-act: the loser's whole transaction rolls back, ticket included.
  #
  # One thing does not roll back, and it is worth knowing: `put_admit/5`'s `:branch` step calls
  # `Git.create_branch`, which is a filesystem effect. A rolled-back accept leaves the branch
  # without the ticket that named it. That is the pre-existing shape of `admit/3` and it is the
  # right way round — a stray ref is collectable, a stray ticket spends money.
  defp admit(found, proposal, user_id, comment, ticket_type, opts) do
    project = Projects.get!(found.job.project_id)

    # `:on_hold` and `:milestone_id` are the person's, passed on to `put_admit/5` as they are given:
    # the ticket is admitted on hold and into the milestone in the transaction that records the
    # decision, or not at all.
    # `:priority` and `:depends` are the person's too; **left unsaid they are the proposal's own
    # suggestions**, the dependencies only where they are tickets of this project that can be
    # waited on now (the person is not refused for what an agent guessed).
    attrs =
      %{title: proposal.title, body: proposal.body}
      |> Map.merge(Map.new(Keyword.take(opts, [:on_hold, :milestone_id])))
      |> Map.merge(sorted(project, proposal, opts))

    with {:ok, prepared} <- prepare(project, ticket_type, proposal.ticket_type) do
      Multi.new()
      |> lock_latest(found)
      |> Tickets.put_admit(prepared, project, attrs, Forge.Actor.of(user_id))
      |> put_decision(found, user_id, :accepted, comment)
      |> Repo.transaction()
      |> case do
        {:ok, %{ticket: ticket}} ->
          Events.notify(ticket.id)
          {:ok, ticket}

        {:error, :decision, %Ecto.Changeset{errors: errors}, _changes} ->
          decision_error(errors)

        {:error, :milestone, :milestone, _changes} ->
          {:error, :milestone}

        # What the ticket would wait on, and a proposal someone rewrote since: said as they are.
        {:error, :dependencies, reason, _changes} ->
          {:error, reason}

        {:error, {:lock, _version}, reason, _changes} ->
          {:error, reason}

        {:error, step, reason, _changes} ->
          {:error, {step, reason}}
      end
    end
  end

  defp sorted(project, proposal, opts) do
    priority = Keyword.get(opts, :priority, proposal.priority)

    depends =
      if Keyword.has_key?(opts, :depends),
        do: opts[:depends] || [],
        else: valid_depends(project.id, proposal.depends)

    %{depends: depends} |> then(&if(priority, do: Map.put(&1, :priority, priority), else: &1))
  end

  @doc """
  The numbers among `numbers` that name a ticket of the project that is not cancelled: the part of
  an agent's suggested dependencies a person is offered.
  """
  @spec valid_depends(String.t(), [pos_integer()]) :: [pos_integer()]
  def valid_depends(_project_id, []), do: []

  def valid_depends(project_id, numbers) do
    existing =
      Repo.all(
        from t in Forge.Tickets.Ticket,
          where: t.project_id == ^project_id and t.number in ^numbers and t.status != :cancelled,
          select: t.number
      )

    Enum.filter(numbers, &(&1 in existing))
  end

  # The artifact's row, locked, and its latest version required to be the one decided: a decision
  # attaches to the latest version only, and an agent's rewrite takes the same lock, so the two
  # cannot cross (`docs/design/ticket-proposals.md` § Deciding). Under the lock, so what is checked
  # is what is committed.
  defp lock_latest(multi, found) do
    Multi.run(multi, {:lock, found.version.id}, fn repo, _changes ->
      _artifact =
        repo.one!(from a in Artifact, where: a.id == ^found.artifact.id, lock: "FOR UPDATE")

      if latest_in?(repo, found.version),
        do: {:ok, nil},
        else: {:error, :proposal_changed}
    end)
  end

  defp latest_in?(repo, %Version{artifact_id: artifact_id, version: version}) do
    repo.one(from v in Version, where: v.artifact_id == ^artifact_id, select: max(v.version)) ==
      version
  end

  # Only a type left unsaid falls back to the suggestion — the API's accept with no `ticket_type`.
  # The project page's select sends the type it shows, the suggestion preselected; an empty string
  # from it is a person choosing *no* type, and is admitted as none, which a project with several
  # refuses as such. A suggestion that names no type the project has now — or names one on a
  # project that has none — is no suggestion: admission goes on as though the agent had said
  # nothing. **The project's release is one of those**: it is never a type a ticket is admitted as
  # (`docs/design/ticket-types.md` § Releases), so a suggestion of it is no suggestion, and the
  # ordinary type the project has is implied or asked for as it would have been. Refusing it
  # instead left a person on the page with one ordinary type and no select no way to accept.
  # A person who *names* the release is still refused, below.
  defp prepare(project, nil, suggested) when is_binary(suggested) do
    case Tickets.prepare_admission(project, suggested) do
      {:error, {:no_ticket_types, _name}} -> Tickets.prepare_admission(project, nil)
      {:error, {:unknown_ticket_type, _name, _names}} -> Tickets.prepare_admission(project, nil)
      {:error, {:release_ticket_type, _name}} -> Tickets.prepare_admission(project, nil)
      prepared -> prepared
    end
  end

  defp prepare(project, chosen, _suggested), do: Tickets.prepare_admission(project, chosen)

  # The unique index on `artifact_version_id` is what makes two concurrent accepts safe, so the
  # constraint it raises has to come back as the same `:already_decided` that `fetch_open/1`
  # returns when it sees the decision first. Anything else from that insert is a real fault.
  defp decision_error(errors) do
    if Keyword.has_key?(errors, :artifact_version_id),
      do: {:error, :already_decided},
      else: {:error, {:decision, errors}}
  end

  @doc """
  Declines a proposal.

  Recorded rather than merely not accepted. Without the record the next job proposes the same
  thing, and the one after that — which is the failure the backlog an agent reads exists to
  prevent, and it cannot prevent it if a declined proposal leaves no trace.
  """
  @spec decline(String.t(), String.t(), String.t()) :: {:ok, Decision.t()} | {:error, term()}
  def decline(version_id, user_id, comment \\ nil) do
    with {:ok, found} <- fetch_open(version_id) do
      record_decision(found, user_id, :declined, comment)
    end
  end

  @doc """
  Declines several proposals with one shared reason, **all or none** (`docs/design/ui.md`
  § Proposals, `8c`): every decision and its event in one transaction, so one that someone has
  decided meanwhile rolls back the rest — the unique index on `artifact_version_id` is the guard,
  as it is for one. The caller has already checked who may (`Forge.Operator.decline_proposals/3`).
  """
  @spec decline_all([String.t()], String.t(), String.t() | nil) ::
          {:ok, [Decision.t()]} | {:error, term()}
  def decline_all(version_ids, user_id, comment \\ nil) do
    with {:ok, found} <- fetch_all_open(version_ids) do
      found
      |> Enum.with_index()
      |> Enum.reduce(Multi.new(), fn {one, i}, multi ->
        Multi.append(
          multi,
          Multi.new() |> lock_latest(one) |> put_decision(one, user_id, :declined, comment, i)
        )
      end)
      |> Repo.transaction()
      |> case do
        {:ok, changes} ->
          {:ok, for({{:decision, _i}, row} <- changes, do: row)}

        {:error, {:decision, _i}, %Ecto.Changeset{errors: errors}, _changes} ->
          decision_error(errors)

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    end
  end

  defp fetch_all_open(version_ids) do
    Enum.reduce_while(version_ids, {:ok, []}, fn id, {:ok, acc} ->
      case fetch_open(id) do
        {:ok, found} -> {:cont, {:ok, [found | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      error -> error
    end
  end

  @doc """
  Reopens a declined proposal (`docs/design/ticket-proposals.md` § Deciding): a new version with
  the same text, authored by the person reopening it, and `proposal.reopened` naming the declined
  version, in one transaction. The decline stays on the version it decided; the new version has
  no decision, which is what open means.

  **Only a declined one**, and only while the declined version is still the proposal's latest:
  an accepted proposal became a ticket, an open one has nothing to reopen, and a declined version
  something newer has followed — reopened already, or rewritten by its job — is not what the
  proposal says now. Each answers `{:error, :not_declined}`. The caller has already checked who
  may (`Forge.Operator.reopen_proposal/2`).
  """
  @spec reopen(String.t(), String.t()) :: {:ok, Version.t()} | {:error, term()}
  def reopen(version_id, user_id) do
    with {:ok, found} <- fetch_declined(version_id) do
      actor = Forge.Actor.of(user_id)

      Multi.new()
      |> lock_latest(found)
      |> Artifacts.put_version(
        :reopen,
        {:job, found.job.id},
        found.artifact.name,
        :document,
        actor,
        %{content: found.version.content, parse: false}
      )
      |> Events.log(:event, "proposal.reopened", actor, fn changes ->
        %{
          ticket_id: found.job.ticket_id,
          job_id: found.job.id,
          payload: %{
            "artifact" => found.artifact.name,
            "declined_version_id" => version_id,
            "version_id" => changes[{:reopen, :version}].id
          }
        }
      end)
      |> Multi.run(:wait, fn repo, _changes ->
        # A reopen is a new wait: a new reference, so it pushes again as a new proposal does.
        {:ok, _row} = upsert_wait(repo, found.artifact.id, found.job.project_id)
        {:ok, found.artifact.id}
      end)
      |> Repo.transaction()
      |> case do
        {:ok, changes} ->
          announce(%{{:proposal_wait, :reopened} => changes.wait})
          {:ok, changes[{:reopen, :version}]}

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    end
  end

  defp fetch_declined(version_id) do
    case get(version_id) do
      nil -> {:error, :not_found}
      found -> if declined_latest?(found), do: {:ok, found}, else: {:error, :not_declined}
    end
  end

  defp declined_latest?(found) do
    match?(%Decision{decision: :declined}, decision(found.version.id)) and latest?(found.version)
  end

  defp latest?(%Version{artifact_id: artifact_id, version: version}) do
    Repo.one(from v in Version, where: v.artifact_id == ^artifact_id, select: max(v.version)) ==
      version
  end

  @typedoc "A decided proposal, as the project's History draws it."
  @type decided :: %{
          decision: Decision.t(),
          version: Version.t(),
          artifact: Artifact.t(),
          job: Job.t(),
          ticket: Forge.Tickets.Ticket.t() | nil,
          latest: boolean()
        }

  @doc """
  Every decision on a project's proposals, newest first: the decided version, the job that wrote
  it, the ticket an acceptance made, and whether the decided version is still the proposal's
  latest — a declined one that is not has been reopened or rewritten since.
  """
  @spec decided(String.t()) :: [decided()]
  def decided(project_id) do
    latest =
      from v in Version,
        group_by: v.artifact_id,
        select: %{artifact_id: v.artifact_id, version: max(v.version)}

    Repo.all(
      from d in Decision,
        join: v in Version,
        on: v.id == d.artifact_version_id,
        join: a in Artifact,
        on: a.id == v.artifact_id,
        join: j in Job,
        on: j.id == a.job_id,
        join: l in subquery(latest),
        on: l.artifact_id == v.artifact_id,
        left_join: t in Forge.Tickets.Ticket,
        on: t.id == d.ticket_id,
        where: j.project_id == ^project_id,
        order_by: [desc: d.inserted_at, desc: d.id],
        select: %{
          decision: d,
          version: v,
          artifact: a,
          job: j,
          ticket: t,
          latest: l.version == v.version
        }
    )
  end

  defp fetch_open(version_id) do
    case get(version_id) do
      nil -> {:error, :not_found}
      found -> if decision(version_id), do: {:error, :already_decided}, else: {:ok, found}
    end
  end

  # The stored text is what `Proposal.to_document/1` wrote, or what a person edited it into.
  # Either way it is parsed again here rather than trusted: an operator may have rewritten it
  # into something that no longer has a title, and admitting a ticket called "" is worse than
  # refusing.
  #
  # Tagged, not a bare list of errors: `ForgeWeb.Api.FallbackController` already answers a bare
  # list as `invalid_workflow`, which is a different thing that happens to have the same shape.
  defp parse(%Version{content: content}) when is_binary(content) do
    case Proposal.parse(content) do
      {:ok, proposal} -> {:ok, proposal}
      {:error, errors} -> {:error, {:invalid_proposal, errors}}
    end
  end

  defp parse(%Version{}), do: {:error, :no_content}

  # The decision and its event, as steps. `ticket` is read from the multi's own changes when
  # there is one, so an acceptance can name the ticket the same transaction is creating.
  defp put_decision(multi, found, who, decision, comment, index \\ nil) do
    actor = Forge.Actor.of(who)

    {decision_step, event_step} =
      if index, do: {{:decision, index}, {:event, index}}, else: {:decision, :event}

    multi
    |> Multi.insert(decision_step, fn changes ->
      ticket = changes[:ticket]

      Decision.changeset(
        %Decision{},
        Map.merge(Forge.Actor.columns(actor), %{
          artifact_version_id: found.version.id,
          ticket_id: ticket && ticket.id,
          decision: decision,
          comment: comment
        })
      )
    end)
    |> Events.log(event_step, "proposal.#{decision}", actor, fn changes ->
      ticket = changes[:ticket]

      %{
        ticket_id: found.job.ticket_id,
        job_id: found.job.id,
        payload: %{
          "artifact" => found.artifact.name,
          "version_id" => found.version.id,
          "ticket_id" => ticket && ticket.id,
          "number" => ticket && ticket.number
        }
      }
    end)
  end

  defp record_decision(found, user_id, decision, comment) do
    Multi.new()
    |> lock_latest(found)
    |> put_decision(found, user_id, decision, comment)
    |> Repo.transaction()
    |> case do
      {:ok, %{decision: row}} -> {:ok, row}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end
end
