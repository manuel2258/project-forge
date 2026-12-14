defmodule Forge.Archiving.Run do
  @moduledoc """
  The daily run (`docs/design/storage.md` § Retention and archiving), in this order, each subject in
  its own `try` so that one failure is counted and the run goes on:

  1. **Settle** every archive whose raw bytes were not yet deleted (a crash, an unpack that did not finish).
  2. **Expire** unpacked archives past their date.
  3. **Prune** the older session snapshots of every job that has some, and **count** the subjects
     whose size was never counted.
  4. **Archive** each ticket and ended project chat that is due.
  5. Record one `archive.run` event, even when nothing was due.

  **A subject is archived in the order that makes a crash harmless**: its text is written as one pack,
  read back and checked member by member against the hashes recorded when it was read from the store;
  only then does one transaction record the archive, delete the harness stream events of its jobs and
  say so; and only after that are the raw bytes deleted, under the archive's row lock
  (`settle/1`), where every store change is one that can be made twice. A crash anywhere leaves
  either the raw files, or a checked pack with or without some raw files beside it, and `settled`
  false, which step 1 of the next run finishes.

  **Which events go is the database's say**: `forge_event_swept/1`, the SQL function the
  `events_append_only` trigger asks too (`docs/design/storage.md` § Retention and archiving).
  """

  import Ecto.Query

  alias Forge.Archiving
  alias Forge.Archiving.{Archive, Entry, Pack, Sessions}
  alias Forge.Artifacts.Version
  alias Forge.Attachments.Attachment
  alias Forge.{Conversations, Events, Repo, Storage, Tickets}
  alias Forge.Events.Event
  alias Forge.Jobs.Job
  alias Forge.Storage.Key
  alias Forge.Tickets.Ticket

  require Logger

  defmodule Unreadable do
    @moduledoc false
    # A key the store holds and could not read: raised by the planning, turned into `{:error, _}` by
    # `archive/2` (and counted as a failure by the run), so that nothing is classed by a read that failed.
    defexception [:key, :reason]

    @impl true
    def message(%{key: key, reason: reason}), do: "could not read #{key}: #{inspect(reason)}"
  end

  # What of a file is read to say whether it is text: the first 64 KiB.
  @sniff 65_536

  # What the one transaction that records an archive may take: the events of a ticket's jobs go in it.
  @timeout :infinity

  defmacrop moment(t) do
    quote do
      fragment(
        "GREATEST(COALESCE(?, ?), (SELECT MAX(j.finished_at) FROM jobs j WHERE j.ticket_id = ?))",
        unquote(t).closed_at,
        unquote(t).updated_at,
        unquote(t).id
      )
    end
  end

  # -- the run ----------------------------------------------------------------------------------

  @doc """
  One run as of `now`. Returns the figures its `archive.run` event carries: counts, sizes and
  dates, never a file's name or content.
  """
  @spec run(DateTime.t()) :: map()
  def run(now \\ DateTime.utc_now()) do
    days = Archiving.days()
    cutoff = now |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)
    now = DateTime.truncate(now, :second)

    settled = settle_all()
    expired = expire(now)
    sessions = Sessions.prune_all()
    counted = count_uncounted()
    archived = archive_due(cutoff)

    payload = %{
      "archived" => length(archived.done),
      "failed" => archived.failed,
      "saved" => archived.saved,
      "stream_events" => archived.events,
      "sessions_files" => sessions.files,
      "sessions_bytes" => sessions.bytes,
      "settled" => settled,
      "expired" => expired,
      "counted" => counted,
      "days" => days,
      "cutoff" => DateTime.to_iso8601(cutoff)
    }

    {:ok, _event} = Events.append("archive.run", :system, %{payload: payload})
    payload
  end

  @doc "A directory of the platform's own temporary root for one piece of work, to be removed after."
  @spec work_dir() :: Path.t()
  def work_dir do
    dir = Path.join(Forge.TempFile.dir(), "archive-" <> Key.nonce())
    File.mkdir_p!(dir)
    dir
  end

  # -- settling -----------------------------------------------------------------------------------

  defp settle_all do
    ids = Repo.all(from a in Archive, where: not a.settled, select: a.id)
    Enum.count(ids, fn id -> guarded(id, fn -> settle(Repo.get(Archive, id)) end) == :ok end)
  end

  @doc """
  Deletes what an archive left in the store that should not stay: every entry's raw bytes (only the
  removed ones while the archive is unpacked, whose packed ones are what the unpack restored) and
  the pack it replaced, then marks it settled. **Under the archive's row lock**, and every change to
  the store is one that can be made twice, so a crash leaves it unsettled and this runs again.
  """
  @spec settle(Archive.t() | nil) :: :ok | {:error, term()}
  def settle(nil), do: :ok

  def settle(%Archive{id: id}) do
    result =
      Repo.transaction(
        fn ->
          archive = Repo.one!(from a in Archive, where: a.id == ^id, lock: "FOR UPDATE")

          if archive.settled do
            :ok
          else
            delete_raw(archive)
            if archive.old_pack_key, do: delete!(archive.old_pack_key)

            archive
            |> Ecto.Changeset.change(settled: true, old_pack_key: nil)
            |> Repo.update!()

            :ok
          end
        end,
        timeout: @timeout
      )

    with {:ok, :ok} <- result, do: :ok
  end

  defp delete_raw(%Archive{id: id, state: state}) do
    for %{key: key, state: entry_state} <-
          Repo.all(
            from e in Entry, where: e.archive_id == ^id, select: %{key: e.key, state: e.state}
          ),
        state == :packed or entry_state == :removed do
      delete!(key)
    end
  end

  defp delete!(key) do
    case Storage.delete(key) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback({:delete, key, reason})
    end
  end

  # -- expiring an unpack ---------------------------------------------------------------------

  defp expire(now) do
    ids =
      Repo.all(
        from a in Archive,
          where: a.state == :unpacked and a.unpacked_until < ^now,
          select: a.id
      )

    Enum.count(ids, fn id -> guarded(id, fn -> expire_one(id, now) end) == :ok end)
  end

  defp expire_one(id, now) do
    result =
      Repo.transaction(
        fn ->
          archive = Repo.one!(from a in Archive, where: a.id == ^id, lock: "FOR UPDATE")
          subject = subject_of(archive)
          lock_subject(subject)

          if archive.state == :unpacked and archive.unpacked_until < now and closed?(subject) and
               not live?(subject) do
            archive
            |> Ecto.Changeset.change(state: :packed, settled: false, restored_bytes: 0)
            |> Repo.update!()

            Archiving.add_to(subject, -archive.restored_bytes)
            archive
          else
            Repo.rollback(:not_expirable)
          end
        end,
        timeout: @timeout
      )

    case result do
      {:ok, archive} -> settle(archive)
      # Nothing to expire after all: a ticket reopened, or a conversation opened, since it was read.
      {:error, :not_expirable} -> :skipped
      {:error, _reason} = error -> error
    end
  end

  defp subject_of(%Archive{ticket_id: id}) when is_binary(id), do: {:ticket, id}
  defp subject_of(%Archive{job_id: id}), do: {:chat, id}

  defp lock_subject({:ticket, id}),
    do: Repo.one!(from t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")

  defp lock_subject({:chat, id}),
    do: Repo.one!(from j in Job, where: j.id == ^id, lock: "FOR UPDATE")

  defp closed?({:ticket, id}), do: Repo.get!(Ticket, id).status in [:done, :cancelled]
  defp closed?({:chat, id}), do: Conversations.ended?(id)

  # A job that is not finished is live: a conversation opened on the ticket since included.
  defp live?({:ticket, id}),
    do: Repo.exists?(from j in Job, where: j.ticket_id == ^id and j.status != :finished)

  defp live?({:chat, id}),
    do: Repo.exists?(from j in Job, where: j.id == ^id and j.status in [:pending, :running])

  # -- counting ------------------------------------------------------------------------------------

  # Subjects never counted, with no job running now (a running one is still writing): the size of
  # what its jobs hold and of the files its versions name outside them. Exact enough to draw; the
  # archive sets it exactly.
  defp count_uncounted do
    tickets =
      Repo.all(
        from t in Ticket,
          where: is_nil(t.blob_bytes),
          where:
            fragment(
              "NOT EXISTS (SELECT 1 FROM jobs j WHERE j.ticket_id = ? AND j.status = 'running')",
              t.id
            ),
          select: t.id
      )

    chats =
      Repo.all(
        from j in Job,
          where: j.kind == :chat and is_nil(j.ticket_id) and is_nil(j.blob_bytes),
          where: j.status != :running,
          select: j.id
      )

    count_each(Enum.map(tickets, &{:ticket, &1})) + count_each(Enum.map(chats, &{:chat, &1}))
  end

  defp count_each(subjects) do
    Enum.count(subjects, fn subject ->
      guarded(subject, fn ->
        info = info(subject)
        total = info |> candidates() |> Map.values() |> Enum.map(& &1.size) |> Enum.sum()
        set_bytes(subject, total)
      end) == :ok
    end)
  end

  defp set_bytes({:ticket, id}, bytes) do
    Repo.update_all(from(t in Ticket, where: t.id == ^id and is_nil(t.blob_bytes)),
      set: [blob_bytes: bytes]
    )

    :ok
  end

  defp set_bytes({:chat, id}, bytes) do
    Repo.update_all(from(j in Job, where: j.id == ^id and is_nil(j.blob_bytes)),
      set: [blob_bytes: bytes]
    )

    :ok
  end

  # -- what is due ----------------------------------------------------------------------------------

  defp due_ticket_ids(cutoff, only \\ nil) do
    query =
      from t in Ticket,
        left_join: a in Archive,
        on: a.ticket_id == t.id,
        where: t.status in [:done, :cancelled] and is_nil(t.held_at),
        where: moment(t) < type(^cutoff, :utc_datetime),
        # A repack waits for an unpack to run out: settling a repacked archive deletes the copies an
        # unpack restored, which it was promised would stay for its days.
        where: is_nil(a.id) or (a.repack and a.state == :packed) or a.archived_at < moment(t),
        where:
          fragment(
            "NOT EXISTS (SELECT 1 FROM jobs j WHERE j.ticket_id = ? AND j.status <> 'finished')",
            t.id
          ),
        order_by: [asc: moment(t)],
        select: t.id

    Repo.all(if only, do: where(query, [t], t.id == ^only), else: query)
  end

  # A project chat: ended for good, not live, ended before the cut-off, not archived (or asked to repack).
  defp due_chat_ids(cutoff, only \\ nil) do
    query =
      from j in Job,
        left_join: a in Archive,
        on: a.job_id == j.id,
        where: j.kind == :chat and is_nil(j.ticket_id) and j.status == :finished,
        where: is_nil(a.id) or (a.repack and a.state == :packed),
        order_by: [asc: j.finished_at],
        select: j.id

    ids = Repo.all(if only, do: where(query, [j], j.id == ^only), else: query)
    ended = Conversations.ended_ids(ids)

    Enum.filter(ids, fn id ->
      with true <- MapSet.member?(ended, id),
           %Event{inserted_at: at} <- Events.latest_for_job(id, "chat.ended") do
        DateTime.compare(at, cutoff) == :lt
      else
        _not_due -> false
      end
    end)
  end

  defp due?({:ticket, id}, cutoff), do: id in due_ticket_ids(cutoff, id)
  defp due?({:chat, id}, cutoff), do: id in due_chat_ids(cutoff, id)

  defp archive_due(cutoff) do
    subjects =
      Enum.map(due_ticket_ids(cutoff), &{:ticket, &1}) ++
        Enum.map(due_chat_ids(cutoff), &{:chat, &1})

    results =
      Enum.map(subjects, fn subject ->
        {subject, guarded(subject, fn -> archive(subject, cutoff) end)}
      end)

    done = for {_subject, {:ok, summary}} <- results, do: summary

    %{
      done: done,
      failed:
        Enum.count(results, fn {_subject, result} ->
          match?({:error, _}, result) or result == :error
        end),
      saved: done |> Enum.map(& &1.saved) |> Enum.sum(),
      events: done |> Enum.map(& &1.events) |> Enum.sum()
    }
  end

  # `fun`'s result, or `:error` for one that raised: a subject that fails is counted and logged and
  # the run goes on with the next.
  defp guarded(what, fun) do
    case fun.() do
      {:error, reason} = error ->
        Logger.error("archiving #{inspect(what)} failed: #{inspect(reason)}")
        error

      result ->
        result
    end
  rescue
    error ->
      Logger.error("archiving #{inspect(what)} raised: #{Exception.message(error)}")
      :error
  end

  # -- archiving one subject ------------------------------------------------------------------------

  @doc """
  Archives one subject now, as the run does: `{:ok, summary}`, or `{:error, reason}` leaving the store
  as it was (a pack that failed its check is deleted; raw files are deleted only by `settle/1`, after
  the record).
  """
  @spec archive(Archiving.subject(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def archive(subject, cutoff) do
    work = work_dir()

    try do
      info = info(subject)
      old = Archiving.archive_for(subject)
      plan = plan(info, old)

      with {:ok, built} <- build(info, plan, old, work),
           {:ok, summary} <- record(info, plan, built, old, cutoff) do
        # Not matched: a settle that fails leaves the archive unsettled, which the next run finishes.
        _ = settle(Archiving.archive_for(subject))
        {:ok, summary}
      end
    rescue
      error in Unreadable -> {:error, {:unreadable, error.key, error.reason}}
    after
      File.rm_rf(work)
    end
  end

  # The subject's rows: its jobs, and what pins what it may keep.
  defp info({:ticket, id}) do
    ticket = Repo.get!(Ticket, id)
    job_ids = Repo.all(from j in Job, where: j.ticket_id == ^id, select: j.id)

    %{
      subject: {:ticket, id},
      id: id,
      ticket: ticket,
      job_ids: job_ids,
      project_id: ticket.project_id
    }
  end

  defp info({:chat, id}) do
    job = Repo.get!(Job, id)
    %{subject: {:chat, id}, id: id, ticket: nil, job_ids: [id], project_id: job.project_id}
  end

  # What belongs to the subject in a table with a `ticket_id` and a `job_id`: its ticket's, or any of
  # its jobs'. A project chat has no ticket, and `nil` is not something an Ecto comparison takes.
  # The table is the query's first binding for an attachment and its second for a version's artifact.
  defp owned(%{ticket: nil, job_ids: job_ids}, :first), do: dynamic([x], x.job_id in ^job_ids)
  defp owned(%{ticket: nil, job_ids: job_ids}, :second), do: dynamic([_, x], x.job_id in ^job_ids)

  defp owned(%{ticket: %Ticket{id: ticket_id}, job_ids: job_ids}, :first),
    do: dynamic([x], x.ticket_id == ^ticket_id or x.job_id in ^job_ids)

  defp owned(%{ticket: %Ticket{id: ticket_id}, job_ids: job_ids}, :second),
    do: dynamic([_, x], x.ticket_id == ^ticket_id or x.job_id in ^job_ids)

  @doc "The store keys of the subject's files that a person withdrew: their bytes are gone for good."
  @spec withdrawn_keys(Archiving.subject()) :: [String.t()]
  def withdrawn_keys(subject) do
    info = info(subject)

    Repo.all(
      from a in Attachment,
        join: v in Version,
        on: v.id == a.artifact_version_id,
        where: not is_nil(a.withdrawn_at),
        where: ^owned(info, :first),
        select: v.blob_uri
    )
    |> Enum.flat_map(fn uri ->
      case Storage.key_from_uri(uri || "") do
        {:ok, key} -> [key]
        :error -> []
      end
    end)
  end

  # Every key that could belong to the subject, with its size and the hash a version recorded for it:
  # what its jobs' prefixes list, and what its versions name (an attachment's `upload/…` key sits
  # outside every prefix). Minus what the archive already holds, and what anything outside the
  # subject also names (criterion 37). Keys with nothing in the store are not candidates.
  defp candidates(info) do
    listed =
      for id <- info.job_ids,
          {:ok, items} <- [Storage.list(Key.job(id, ""))],
          %{key: key, size: size} <- items,
          into: %{},
          do: {key, %{size: size, hash: nil, names: []}}

    named = version_keys(info)

    merged =
      Enum.reduce(named, listed, fn %{key: key, hash: hash, name: name}, acc ->
        Map.update(acc, key, %{size: nil, hash: hash, names: [name]}, fn c ->
          %{c | hash: c.hash || hash, names: [name | c.names]}
        end)
      end)

    merged |> without_held_elsewhere(info) |> sized()
  end

  defp version_keys(info) do
    Repo.all(
      from v in Version,
        join: a in assoc(v, :artifact),
        where: like(v.blob_uri, "store:%"),
        where: ^owned(info, :second),
        select: {v.blob_uri, v.content_hash, a.name}
    )
    |> Enum.flat_map(fn {uri, hash, name} ->
      case Storage.key_from_uri(uri) do
        {:ok, key} -> [%{key: key, hash: hash, name: name}]
        :error -> []
      end
    end)
  end

  defp without_held_elsewhere(candidates, info) do
    keys = Map.keys(candidates)

    held = MapSet.new(Repo.all(from e in Entry, where: e.key in ^keys, select: e.key))

    # A key a version of something outside the subject names (`ticket_id` of another, or a job that is
    # not this subject's), or the session another job's row names, is theirs.
    uris = Enum.map(keys, &Storage.uri/1)

    own_ticket = info.ticket && info.ticket.id

    outside =
      Repo.all(
        from v in Version,
          join: a in assoc(v, :artifact),
          where: v.blob_uri in ^uris,
          select: {v.blob_uri, a.ticket_id, a.job_id}
      )
      |> Enum.reject(fn {_uri, ticket_id, job_id} ->
        (own_ticket != nil and ticket_id == own_ticket) or job_id in info.job_ids
      end)
      |> Enum.flat_map(fn {uri, _ticket_id, _job_id} ->
        case Storage.key_from_uri(uri) do
          {:ok, key} -> [key]
          :error -> []
        end
      end)
      |> MapSet.new()

    sessions =
      MapSet.new(
        Repo.all(
          from j in Job,
            where:
              j.id not in ^info.job_ids and fragment("?->>'key' = ANY(?)", j.session_blob, ^keys),
            select: fragment("?->>'key'", j.session_blob)
        )
      )

    Map.reject(candidates, fn {key, _c} ->
      MapSet.member?(held, key) or MapSet.member?(outside, key) or MapSet.member?(sessions, key)
    end)
  end

  # The size of a key a version named and no listing gave, and the drop of one the store does not have.
  defp sized(candidates) do
    Enum.reduce(candidates, %{}, fn
      {key, %{size: nil} = c}, acc ->
        case Storage.read_range(key, 0, 0) do
          {:ok, %{size: size}} -> Map.put(acc, key, %{c | size: size})
          {:error, :not_found} -> acc
          {:error, reason} -> raise Unreadable, key: key, reason: reason
        end

      {key, c}, acc ->
        Map.put(acc, key, c)
    end)
  end

  # What is done with each candidate: kept (a done release's builds, and what a key outside the
  # subject also names, already dropped), packed (text) or removed (any other).
  defp plan(info, old) do
    candidates = candidates(info)
    kept_names = kept_groups(info)

    {kept, rest} =
      Enum.split_with(candidates, fn {_key, c} ->
        Enum.any?(c.names, &kept_name?(&1, kept_names))
      end)

    sorted =
      Enum.map(rest, fn {key, c} ->
        {if(text?(key), do: :text, else: :other), key, c}
      end)

    %{
      text: for({:text, key, c} <- sorted, do: {key, c}),
      other: for({:other, key, c} <- sorted, do: {key, c}),
      kept: kept,
      old: old
    }
  end

  # The groups of files a release ticket that ended done keeps: its builds are what a shipped version
  # is downloaded from (`Forge.ReleaseRecords`).
  defp kept_groups(%{ticket: %Ticket{status: :done} = ticket}) do
    if Forge.ReleaseTickets.release?(ticket) do
      Tickets.workflow(ticket).release_files
      |> Enum.map(&(ForgeCore.Workflow.group_name(&1) <> "/"))
    else
      []
    end
  end

  defp kept_groups(_info), do: []

  defp kept_name?(name, prefixes), do: Enum.any?(prefixes, &String.starts_with?(name, &1))

  # Whether the file is text, by its first 64 KiB and not by its name: valid UTF-8 (a sequence cut
  # at the end of what was read allowed) and no NUL.
  defp text?(key) do
    case Storage.read_range(key, 0, @sniff) do
      {:ok, %{size: size, bytes: bytes}} ->
        not String.contains?(bytes, <<0>>) and valid_text?(bytes, size > byte_size(bytes))

      # A key that is not there is not text and nothing is lost by saying so (`sized/1` drops it
      # before it gets here). **Any other error fails the subject**: a file that could not be read
      # is not a binary one, and `settle/1` deletes what the plan calls binary with no copy anywhere.
      {:error, :not_found} ->
        false

      {:error, reason} ->
        raise Unreadable, key: key, reason: reason
    end
  end

  defp valid_text?(bytes, cut?) do
    String.valid?(bytes) or
      (cut? and
         Enum.any?(1..3, fn k ->
           k < byte_size(bytes) and String.valid?(binary_part(bytes, 0, byte_size(bytes) - k))
         end))
  end

  # -- the pack --------------------------------------------------------------------------------------

  # Fetches each text file, checks it against the hash a version recorded for it, carries the old
  # pack's members, builds the pack, puts it, reads it back and checks every member.
  defp build(info, plan, old, work) do
    with {:ok, fresh} <- fetch_text(plan.text, work),
         {:ok, carried} <- carry(info, old, work) do
      members = carried ++ fresh
      expected = Map.new(members, fn {key, _path, hash} -> {key, hash} end)

      if members == [] do
        # **No member left means no pack**, whatever the old one held: its bytes are what a person
        # withdrew, and the old pack is the one `replaced_pack/2` hands to `settle/1` to delete.
        {:ok,
         %{
           pack_key: nil,
           pack_bytes: 0,
           new_pack?: false,
           expected: %{},
           carried: carried,
           fresh: fresh
         }}
      else
        put_pack(info, old, work, members, expected, carried, fresh)
      end
    end
  end

  defp fetch_text(text, work) do
    Enum.reduce_while(text, {:ok, []}, fn {key, c}, {:ok, acc} ->
      path = Path.join([work, "new", key])

      case Storage.fetch(key, path) do
        {:ok, %{hash: hash}} when is_nil(c.hash) or c.hash == hash ->
          {:cont, {:ok, [{key, path, hash} | acc]}}

        {:ok, %{hash: _other}} ->
          {:halt, {:error, {:hash_mismatch, key}}}

        {:error, reason} ->
          {:halt, {:error, {:fetch, key, reason}}}
      end
    end)
  end

  # A second archive carries what the first held: the old pack's packed members, but not one a
  # person has withdrawn since.
  defp carry(_info, nil, _work), do: {:ok, []}
  defp carry(_info, %Archive{pack_key: nil}, _work), do: {:ok, []}

  defp carry(info, %Archive{} = old, work) do
    packed =
      Map.new(
        Repo.all(from e in Entry, where: e.archive_id == ^old.id and e.state == :packed),
        &{&1.key, &1}
      )

    dir = Path.join(work, "old")
    File.mkdir_p!(dir)
    withdrawn = withdrawn_keys(info.subject)

    with {:ok, _info} <- Storage.fetch(old.pack_key, Path.join(dir, "pack.tar.zst")),
         {:ok, members} <- Pack.extract(Path.join(dir, "pack.tar.zst"), dir) do
      carried =
        for {key, path} <- members,
            %Entry{content_hash: hash} <- [packed[key]],
            key not in withdrawn,
            do: {key, path, hash}

      {:ok, carried}
    end
  end

  defp put_pack(info, old, work, members, expected, carried, fresh) do
    generation = if old, do: old.generation + 1, else: 1
    pack_key = Key.pack(info.id, generation)
    local = Path.join(work, "pack.tar.zst")

    # What sits at the next key can only be an unrecorded leftover of a crash.
    with :ok <- Storage.delete(pack_key),
         :ok <- Pack.build(Enum.map(members, fn {key, path, _hash} -> {key, path} end), local),
         {:ok, %{size: size}} <- Storage.put(pack_key, {:file, local}),
         :ok <- check(pack_key, expected, work) do
      {:ok,
       %{
         pack_key: pack_key,
         pack_bytes: size,
         new_pack?: true,
         expected: expected,
         carried: carried,
         fresh: fresh
       }}
    else
      {:error, reason} ->
        Storage.delete(pack_key)
        {:error, {:pack, reason}}
    end
  end

  # **The check that precedes every deletion**: the pack as the store holds it, decompressed, has
  # exactly the members expected and each one's bytes hash to what they did when they were read.
  # Public for its own test, which hands it a pack that does not match (nothing else makes one).
  @doc false
  @spec check(String.t(), %{String.t() => String.t()}, Path.t()) :: :ok | {:error, term()}
  def check(pack_key, expected, work) do
    verify = Path.join(work, "verify")
    File.mkdir_p!(verify)
    path = Path.join(verify, "pack.tar.zst")

    with {:ok, _info} <- Storage.fetch(pack_key, path),
         {:ok, members} <- Pack.extract(path, verify) do
      found = Map.new(members, fn {key, file} -> {key, Pack.hash_file(file)} end)
      if found == expected, do: :ok, else: {:error, :pack_does_not_match}
    end
  end

  # -- recording --------------------------------------------------------------------------------------

  defp record(info, plan, built, old, cutoff) do
    now = DateTime.utc_now(:second)

    result =
      Repo.transaction(
        fn -> record_in_transaction(info, plan, built, old, cutoff, now) end,
        timeout: @timeout
      )

    case result do
      {:ok, {summary, swept}} ->
        notify(info, swept)
        {:ok, summary}

      {:error, reason} ->
        # The new pack is nothing's: delete it (never the old one, the next archive's own record
        # does that once this one is settled).
        if built.new_pack?, do: Storage.delete(built.pack_key)
        {:error, reason}
    end
  end

  defp record_in_transaction(info, plan, built, old, cutoff, now) do
    lock_subject(info.subject)

    # **The same conditions the run chose it by**, asked again under the row's lock: a ticket
    # restored or reopened since is skipped. In one process this cannot differ from the run's own
    # read, so dropping it changes nothing a test can see (an equivalent mutant); what it guards is
    # a person acting between the two.
    unless due?(info.subject, cutoff), do: Repo.rollback(:not_due)

    archive = upsert_archive(info, built, old, now)
    entries = entry_rows(archive, plan, built, now)

    Repo.insert_all(Entry, entries,
      conflict_target: :key,
      on_conflict: {:replace, [:archive_id, :state, :size, :content_hash]}
    )

    drop_withdrawn(archive, old, built)

    counts = counts(archive.id)
    raced? = withdrawn_in_pack?(info, built)
    kept = plan.kept |> Enum.map(fn {_key, c} -> c.size end)
    kept_bytes = Enum.sum(kept)

    archive =
      archive
      |> Ecto.Changeset.change(
        packed_count: counts.packed.count,
        packed_bytes: counts.packed.bytes,
        removed_count: counts.removed.count,
        removed_bytes: counts.removed.bytes,
        kept_count: length(kept),
        kept_bytes: kept_bytes,
        repack: raced?
      )
      |> Repo.update!()

    swept = sweep_streams(info, now)

    saved = fresh_bytes(plan) - max(built.pack_bytes - ((old && old.pack_bytes) || 0), 0)

    payload = %{
      "generation" => archive.generation,
      "packed" => length(plan.text),
      "packed_bytes" => sum(plan.text),
      "removed" => length(plan.other),
      "removed_bytes" => sum(plan.other),
      "kept" => length(kept),
      "kept_bytes" => kept_bytes,
      "pack_bytes" => built.pack_bytes,
      "saved" => saved,
      "stream_events" => swept |> Enum.map(fn {_job, n, _event} -> n end) |> Enum.sum()
    }

    event(info.subject, payload)
    set_blob_bytes(info.subject, built.pack_bytes + kept_bytes)

    {%{saved: saved, events: payload["stream_events"]}, swept}
  end

  # A file withdrawn while the pack was being built was read before its bytes went: it is in the
  # pack, and the archive asks to be built again without it. A *fresh* member had no entry to mark;
  # a *carried* one had its entry marked by `Archiving.note_withdrawn/1`, but the record below then
  # writes `repack: false` over that mark, and `drop_withdrawn/3` leaves the entry packed because
  # the new pack holds it. Both are asked the same question, of what the pack really holds.
  defp withdrawn_in_pack?(info, built), do: raced?(built, withdrawn_keys(info.subject))

  @doc false
  # Public for its test: a withdrawal between reading the carried files and recording the pack
  # cannot be interleaved from one process, so the question is asked of what it is given.
  @spec raced?(%{carried: [tuple()], fresh: [tuple()]}, [String.t()]) :: boolean()
  def raced?(%{carried: carried, fresh: fresh}, withdrawn) do
    Enum.any?(carried ++ fresh, fn {key, _path, _hash} -> key in withdrawn end)
  end

  defp sum(list), do: list |> Enum.map(fn {_key, c} -> c.size end) |> Enum.sum()
  defp fresh_bytes(plan), do: sum(plan.text) + sum(plan.other)

  defp upsert_archive(info, built, old, now) do
    attrs = %{
      pack_key: built.pack_key,
      old_pack_key: replaced_pack(old, built),
      pack_bytes: built.pack_bytes,
      archived_at: now,
      state: :packed,
      settled: false,
      repack: false,
      unpacked_until: nil,
      # The new count below is the pack and what was kept, so nothing restored is left over from an
      # earlier unpack for a later expiry to subtract.
      restored_bytes: 0
    }

    case old do
      nil ->
        subject =
          if match?({:ticket, _}, info.subject),
            do: %{ticket_id: info.id},
            else: %{job_id: info.id}

        %Archive{project_id: info.project_id, generation: 1}
        |> Map.merge(subject)
        |> Ecto.Changeset.change(attrs)
        |> Repo.insert!()

      %Archive{} ->
        old
        |> Ecto.Changeset.change(Map.put(attrs, :generation, old.generation + 1))
        |> Repo.update!()
    end
  end

  # The pack this archive replaces, which `settle/1` deletes once the new one is the record.
  defp replaced_pack(%Archive{pack_key: key}, %{pack_key: new}) when key != new, do: key
  defp replaced_pack(_old, _built), do: nil

  defp entry_rows(archive, plan, built, now) do
    hashes = built.expected

    packed =
      for {key, c} <- plan.text,
          do: %{
            key: key,
            archive_id: archive.id,
            state: :packed,
            size: c.size,
            content_hash: hashes[key],
            inserted_at: now
          }

    removed =
      for {key, c} <- plan.other,
          do: %{
            key: key,
            archive_id: archive.id,
            state: :removed,
            size: c.size,
            content_hash: nil,
            inserted_at: now
          }

    packed ++ removed
  end

  # A member of the old pack that a person has withdrawn is not in the new one, and is removed.
  defp drop_withdrawn(_archive, nil, _built), do: :ok

  defp drop_withdrawn(archive, %Archive{id: id}, built) do
    Repo.update_all(
      from(e in Entry,
        where:
          e.archive_id == ^id and e.state == :packed and e.key not in ^Map.keys(built.expected)
      ),
      set: [state: :removed]
    )

    archive
  end

  defp counts(archive_id) do
    rows =
      Repo.all(
        from e in Entry,
          where: e.archive_id == ^archive_id,
          group_by: e.state,
          select: {e.state, count(e.key), fragment("COALESCE(SUM(?), 0)::bigint", e.size)}
      )

    for state <- [:packed, :removed], into: %{} do
      {n, bytes} =
        case List.keyfind(rows, state, 0) do
          {_state, n, bytes} -> {n, bytes}
          nil -> {0, 0}
        end

      {state, %{count: n, bytes: bytes}}
    end
  end

  # **Which rows go is the database's say** (`forge_event_swept/1`): the harness stream of every job of
  # the subject, conversations on a ticket included, and `job.swept` in their place where some went.
  defp sweep_streams(info, now) do
    {_n, job_ids} =
      Repo.delete_all(
        from(e in Event,
          where: e.job_id in ^info.job_ids and fragment("forge_event_swept(?)", e.type),
          select: e.job_id
        )
      )

    for {job_id, n} <- Enum.frequencies(job_ids) do
      job = Repo.get!(Job, job_id)

      {:ok, event} =
        Events.append("job.swept", :system, %{
          ticket_id: job.ticket_id,
          job_id: job_id,
          payload: %{
            "removed" => n,
            "archived" => true,
            "at" => DateTime.to_iso8601(now),
            "ended" => job.finished_at && DateTime.to_iso8601(job.finished_at)
          }
        })

      {job_id, n, event}
    end
  end

  defp event({:ticket, id}, payload),
    do: {:ok, _} = Events.append("ticket.archived", :system, %{ticket_id: id, payload: payload})

  defp event({:chat, id}, payload),
    do: {:ok, _} = Events.append("chat.archived", :system, %{job_id: id, payload: payload})

  defp set_blob_bytes({:ticket, id}, bytes),
    do: Repo.update_all(from(t in Ticket, where: t.id == ^id), set: [blob_bytes: bytes])

  defp set_blob_bytes({:chat, id}, bytes),
    do: Repo.update_all(from(j in Job, where: j.id == ^id), set: [blob_bytes: bytes])

  # After the commit, never inside it.
  defp notify(info, swept) do
    for {job_id, _n, event} <- swept, do: Events.notify_job(job_id, event)

    case info.subject do
      {:ticket, id} -> Events.notify(id)
      {:chat, id} -> Events.notify_changed(Repo.get!(Job, id))
    end
  end
end
