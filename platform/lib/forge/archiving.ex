defmodule Forge.Archiving do
  @moduledoc """
  Archiving: what the platform does with a ticket's blobs once it has been done or cancelled for a
  while, and what a person does to get them back (`docs/design/storage.md` § Retention and
  archiving). **Not `docs/design/archive.md`'s folder**, which is gone: *archived* here is a
  ticket's (or an ended project chat's) state, and a file is *packed* or *removed*.

  A *subject* is `{:ticket, ticket_id}` or `{:chat, job_id}`, a project chat with no ticket.

  - `gone/1` is what a read that missed asks: is that key in a pack, or removed?
  - `unpack/2` puts a packed subject's text back in the store for seven days.
  - `summary/1` and `states/1` are what the screens draw.
  - `add_bytes/2` keeps the size a subject's blobs take, which no page recomputes by walking the store.

  The daily run is `Forge.Archiving.Run`, the pack `Forge.Archiving.Pack`, the older session
  snapshots `Forge.Archiving.Sessions`.
  """

  import Ecto.Query

  alias Forge.Archiving.{Archive, Entry, Pack}
  alias Forge.{Events, Jobs, Repo, Storage}
  alias Forge.Jobs.Job

  @type subject :: {:ticket, String.t()} | {:chat, String.t()}

  # A fixed period and not a setting (`docs/design/storage.md` § Retention and archiving).
  @unpack_days 7

  @doc "How many days an unpack lasts."
  @spec unpack_days() :: pos_integer()
  def unpack_days, do: @unpack_days

  @doc "How many days after a ticket was done or cancelled it is archived: `FORGE_ARCHIVE_DAYS`."
  @spec days() :: pos_integer()
  def days, do: config(:days, 30)

  @doc "Milliseconds between runs."
  @spec every_ms() :: pos_integer()
  def every_ms, do: config(:every_ms, :timer.hours(24))

  @doc "Milliseconds after boot to the first run."
  @spec first_after_ms() :: non_neg_integer()
  def first_after_ms, do: config(:first_after_ms, :timer.minutes(10))

  defp config(key, default),
    do: Forge.Config.get_env(__MODULE__, []) |> Keyword.get(key, default)

  # -- what a miss means ----------------------------------------------------------------------

  @doc """
  What the archive did to `key`: `{:packed, at}` for a file in a pack, `{:removed, at}` for one it
  deleted, `nil` for a key it never touched. One indexed lookup; the store asks it only when a read
  found nothing.
  """
  @spec gone(String.t()) :: {:packed | :removed, DateTime.t()} | nil
  def gone(key) do
    Repo.one(
      from e in Entry,
        join: a in Archive,
        on: a.id == e.archive_id,
        where: e.key == ^key,
        select: {e.state, a.archived_at}
    )
  end

  @doc """
  `gone/1` for many keys at once, as a map of the keys that were touched. One query, for a page that
  draws a row per file. **What a page says is what is true now**: a packed entry of an archive that
  is unpacked has its bytes back in the store, so it is not in the answer, and a removed one stays.
  """
  @spec states([String.t()]) :: %{String.t() => {:packed | :removed, DateTime.t()}}
  def states([]), do: %{}

  def states(keys) do
    Repo.all(
      from e in Entry,
        join: a in Archive,
        on: a.id == e.archive_id,
        where: e.key in ^keys and (e.state == :removed or a.state == :packed),
        select: {e.key, e.state, a.archived_at}
    )
    |> Map.new(fn {key, state, at} -> {key, {state, at}} end)
  end

  # -- reading an archive ---------------------------------------------------------------------

  @doc "The archive of a subject, or nil."
  @spec archive_for(subject()) :: Archive.t() | nil
  def archive_for({:ticket, id}), do: Repo.one(from a in Archive, where: a.ticket_id == ^id)
  def archive_for({:chat, id}), do: Repo.one(from a in Archive, where: a.job_id == ^id)

  @doc "Whether the subject is archived and not unpacked: its text is in a pack."
  @spec packed?(subject()) :: boolean()
  def packed?(subject), do: match?(%Archive{state: :packed}, archive_for(subject))

  @doc """
  What a page says of the subject's archive, or nil if it has none: when, how many files of each
  kind and their bytes, the pack's size, and whether and until when it is unpacked and by whom.
  """
  @spec summary(subject()) :: map() | nil
  def summary(subject) do
    with %Archive{} = a <- archive_for(subject) do
      %{
        state: a.state,
        archived_at: a.archived_at,
        packed: %{count: a.packed_count, bytes: a.packed_bytes},
        removed: %{count: a.removed_count, bytes: a.removed_bytes},
        kept: %{count: a.kept_count, bytes: a.kept_bytes},
        pack_bytes: a.pack_bytes,
        restored_bytes: a.restored_bytes,
        unpacked_until: a.unpacked_until,
        unpacked_at: a.unpacked_at,
        unpacked_by: a.unpacked_by,
        generation: a.generation
      }
    end
  end

  @doc """
  Tells the archive a file was withdrawn: `:packed` if it is a member of a pack (the archive's next
  run builds one without it, and an unpack does not restore it), `:removed` if the archive deleted it,
  `:none` if it never touched it.
  """
  @spec note_withdrawn(String.t()) :: :packed | :removed | :none
  def note_withdrawn(key) do
    case Repo.one(from e in Entry, where: e.key == ^key, select: {e.archive_id, e.state}) do
      {archive_id, :packed} ->
        Repo.update_all(from(a in Archive, where: a.id == ^archive_id), set: [repack: true])
        :packed

      {_archive_id, :removed} ->
        :removed

      nil ->
        :none
    end
  end

  # -- the size of a subject's blobs ----------------------------------------------------------

  @doc """
  Adds `delta` bytes to what the subject of `job_id` holds: its ticket's, or the chat's own for a
  project chat. A subject not counted yet (null) stays so (`docs/design/storage.md` § Retention and
  archiving): the first run counts it, and every change before then is part of that count.
  """
  @spec add_bytes(String.t() | nil, integer()) :: :ok
  def add_bytes(_job_id, 0), do: :ok
  def add_bytes(nil, _delta), do: :ok

  def add_bytes(job_id, delta) when is_binary(job_id) and is_integer(delta) do
    case Repo.one(from j in Job, where: j.id == ^job_id, select: {j.ticket_id, j.id}) do
      {ticket_id, _id} when is_binary(ticket_id) -> add_to({:ticket, ticket_id}, delta)
      {nil, id} -> add_to({:chat, id}, delta)
      nil -> :ok
    end
  end

  @doc "`add_bytes/2` for a subject itself: an attachment claimed on a pool, a pack."
  @spec add_to(subject(), integer()) :: :ok
  def add_to({:ticket, id}, delta) do
    Repo.query!(
      "UPDATE tickets SET blob_bytes = CASE WHEN blob_bytes IS NULL THEN NULL " <>
        "ELSE GREATEST(blob_bytes + $2, 0) END WHERE id = $1",
      [Ecto.UUID.dump!(id), delta]
    )

    :ok
  end

  def add_to({:chat, id}, delta) do
    Repo.query!(
      "UPDATE jobs SET blob_bytes = CASE WHEN blob_bytes IS NULL THEN NULL " <>
        "ELSE GREATEST(blob_bytes + $2, 0) END WHERE id = $1",
      [Ecto.UUID.dump!(id), delta]
    )

    :ok
  end

  # -- unpacking ------------------------------------------------------------------------------

  @typedoc "What an unpack answers: the files and bytes it put back and the day they stay until."
  @type unpacked :: %{restored: non_neg_integer(), bytes: non_neg_integer(), until: DateTime.t()}

  @doc """
  Unpacks a subject: puts every packed file that is not withdrawn back in the store under its own
  key, byte for byte, and leaves the subject readable for `unpack_days/0` days from now
  (`docs/design/storage.md` § Retention and archiving). Unpacking an unpacked subject restores
  nothing and moves the date. The pack stays, so nothing is packed twice.

  `actor` is who did it, as `Forge.Events` takes it; it is recorded on the subject. **Whether they
  may is the caller's** (`Forge.Operator.unpack/2`, which is `restore/2`'s guard): this is the
  mechanism.

  `{:error, :not_archived}` for a subject with no archive; `{:error, {:unreadable_pack, reason}}` for
  a pack that cannot be read or whose member does not match its recorded hash, in which case nothing
  is left restored.
  """
  @spec unpack(subject(), Forge.Events.actor()) :: {:ok, unpacked()} | {:error, term()}
  def unpack(subject, actor) do
    case archive_for(subject) do
      nil -> {:error, :not_archived}
      %Archive{state: :unpacked} = archive -> extend_or_again(subject, archive, actor)
      %Archive{state: :packed} = archive -> restore(subject, archive, actor)
    end
  end

  # An expiry may have committed between the read and the lock: the archive is packed again and the
  # date would be moved on files that are gone, so the unpack restores instead. The re-check is an
  # equivalent mutant for the suite: one process cannot interleave the two, so dropping it changes
  # nothing a test can see (what it guards is the run expiring between a person's read and lock).
  defp extend_or_again(subject, archive, actor) do
    with {:error, :expired_meanwhile} <- extend(subject, archive, actor) do
      case archive_for(subject) do
        %Archive{state: :packed} = packed -> restore(subject, packed, actor)
        _gone -> {:error, :not_archived}
      end
    end
  end

  defp until_date(now), do: DateTime.add(now, @unpack_days * 86_400) |> DateTime.truncate(:second)

  defp extend(subject, %Archive{id: id}, actor) do
    now = DateTime.utc_now(:second)

    Repo.transaction(fn ->
      archive = lock(id)
      if archive.state != :unpacked, do: Repo.rollback(:expired_meanwhile)
      until = until_date(now)

      archive
      |> Ecto.Changeset.change(
        unpacked_until: until,
        unpacked_at: now,
        unpacked_by: Events.encode_actor(actor)
      )
      |> Repo.update!()

      payload = %{"restored" => 0, "bytes" => 0, "until" => DateTime.to_iso8601(until)}
      record(subject, actor, payload)
      %{restored: 0, bytes: 0, until: until}
    end)
    |> notified(subject)
  end

  defp restore(subject, %Archive{id: id}, actor) do
    now = DateTime.utc_now(:second)

    # **Committed first**: what the second transaction puts back is written to the store before it
    # commits, and a crash between leaves `settled` false, which the next run answers by deleting
    # whatever of it is there (`Forge.Archiving.Run`).
    Repo.update_all(from(a in Archive, where: a.id == ^id), set: [settled: false])

    result =
      Repo.transaction(
        fn ->
          archive = lock(id)

          case put_back(subject, archive) do
            {:ok, restored, bytes} ->
              until = until_date(now)

              archive
              |> Ecto.Changeset.change(
                state: :unpacked,
                unpacked_until: until,
                unpacked_at: now,
                unpacked_by: Events.encode_actor(actor),
                restored_bytes: archive.restored_bytes + bytes,
                settled: true
              )
              |> Repo.update!()

              add_to(subject, bytes)

              record(subject, actor, %{
                "restored" => restored,
                "bytes" => bytes,
                "until" => DateTime.to_iso8601(until)
              })

              %{restored: restored, bytes: bytes, until: until}

            {:error, reason} ->
              Repo.rollback({:unreadable_pack, reason})
          end
        end,
        timeout: :infinity
      )

    case result do
      {:ok, _unpacked} ->
        notified(result, subject)

      {:error, _reason} = error ->
        # The partial copies it wrote are the archive's to delete again, now and not tomorrow.
        archive_for(subject) |> Forge.Archiving.Run.settle()
        error
    end
  end

  # The pack's members that are packed entries and not withdrawn, put back where they were. A
  # member already in the store with its hash (a crashed earlier unpack's) is left, and a member
  # that does not match the hash recorded when it was packed is a pack that cannot be trusted.
  defp put_back(subject, %Archive{} = archive) do
    entries =
      Repo.all(from e in Entry, where: e.archive_id == ^archive.id and e.state == :packed)
      |> Map.new(&{&1.key, &1})

    if map_size(entries) == 0,
      do: {:ok, 0, 0},
      else: put_members(subject, archive, entries)
  end

  defp put_members(subject, archive, entries) do
    dir = Forge.Archiving.Run.work_dir()

    try do
      with true <- is_binary(archive.pack_key) or {:error, :no_pack},
           pack = Path.join(dir, "pack.tar.zst"),
           {:ok, _info} <- Storage.fetch(archive.pack_key, pack),
           {:ok, members} <- Pack.extract(pack, dir) do
        withdrawn = Forge.Archiving.Run.withdrawn_keys(subject)

        members
        |> Enum.filter(fn {key, _path} -> Map.has_key?(entries, key) and key not in withdrawn end)
        |> Enum.reduce_while({:ok, 0, 0}, fn {key, path}, {:ok, n, bytes} ->
          case put_member(key, path, entries[key]) do
            {:ok, size} -> {:cont, {:ok, n + 1, bytes + size}}
            {:error, _reason} = error -> {:halt, error}
          end
        end)
      end
    after
      File.rm_rf(dir)
    end
  end

  defp put_member(key, path, %Entry{content_hash: expected, size: size}) do
    cond do
      expected && Pack.hash_file(path) != expected ->
        {:error, {:hash_mismatch, key}}

      match?({:ok, %{hash: ^expected}}, Storage.stat(key)) ->
        {:ok, 0}

      true ->
        case Storage.put(key, {:file, path}) do
          {:ok, _info} -> {:ok, size}
          {:error, :exists} -> {:error, {:exists, key}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp lock(id), do: Repo.one!(from a in Archive, where: a.id == ^id, lock: "FOR UPDATE")

  defp record({:ticket, ticket_id}, actor, payload),
    do:
      {:ok, _} =
        Events.append("ticket.unpacked", actor, %{ticket_id: ticket_id, payload: payload})

  defp record({:chat, job_id}, actor, payload),
    do: {:ok, _} = Events.append("chat.unpacked", actor, %{job_id: job_id, payload: payload})

  defp notified({:ok, _unpacked} = ok, {:ticket, id}) do
    Events.notify(id)
    ok
  end

  defp notified({:ok, _unpacked} = ok, {:chat, id}) do
    Events.notify_changed(Jobs.get!(id))
    ok
  end

  defp notified(other, _subject), do: other
end
