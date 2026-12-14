defmodule Forge.Archiving.RunTest do
  @moduledoc """
  The daily run and what it leaves (`docs/design/storage.md` § Retention and archiving): which
  tickets and chats are due, what is done with each file, what happens to the harness stream, the
  order that makes a crash harmless, and what an unpack and its expiry put back. Not async: the
  store and the retention days are configuration.
  """

  use Forge.DataCase, tier: :integration

  import Ecto.Query
  import Forge.ForgeFixtures

  alias Forge.{Archiving, Events, Repo, Storage}
  alias Forge.Archiving.{Archive, Entry, Run}
  alias Forge.Jobs.Job

  @now ~U[2026-12-13 12:00:00Z]
  @person Ecto.UUID.generate()

  @release """
  version: 1
  description: Cut a release.
  release: true
  release_files: ["dist/*"]
  initial: building
  states:
    building:
      prompt: agents/release.md
      produces: ["dist/*", "shots/*"]
      budget: { turns: 10, tokens: 200k }
    shipped: {}
  transitions:
    - { from: building, to: shipped }
  limits: { ticket_tokens: 1M }
  """

  # The fixtures take maps; a keyword reads better here, and a chat on a ticket needs its project and
  # its `ticket_id` named, which `chat_fixture/1` leaves out unless told.
  defp mk_version(opts), do: version_fixture(Map.new(opts))
  defp mk_artifact(opts), do: artifact_fixture(Map.new(opts))
  defp mk_job(opts), do: job_fixture(Map.new(opts))
  defp mk_ticket(opts \\ []), do: ticket_fixture(Map.new(opts))

  defp mk_chat(opts) do
    opts = Map.new(opts)

    case Map.pop(opts, :ticket) do
      {nil, opts} ->
        chat_fixture(opts)

      {ticket, opts} ->
        chat_fixture(
          Map.merge(opts, %{
            project: Forge.Projects.get!(ticket.project_id),
            ticket_id: ticket.id
          })
        )
    end
  end

  defp ago(days), do: DateTime.add(@now, -days * 86_400 - 60)

  # A ticket that closed `days` ago, with a job that finished then.
  defp closed(days, opts \\ []) do
    ticket =
      opts
      |> Keyword.delete(:status)
      |> mk_ticket()
      |> Ecto.Changeset.change(status: Keyword.get(opts, :status, :done), closed_at: ago(days))
      |> Repo.update!()

    {ticket, ended_job(ticket, days)}
  end

  defp ended_job(ticket, days, attrs \\ %{}) do
    mk_job(Map.put(attrs, :ticket, ticket))
    |> Job.progress_changeset(%{status: :finished, outcome: :converged, finished_at: ago(days)})
    |> Repo.update!()
  end

  # A blob on the ticket: the bytes in the store and a version that names them.
  defp blob(ticket, job, file, bytes, name \\ nil) do
    key = Storage.Key.job(job.id, file)
    {:ok, info} = Storage.put(key, bytes)
    artifact = mk_artifact(ticket: ticket, name: name || file, kind: :blob)

    mk_version(
      artifact: artifact,
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    )

    key
  end

  defp run, do: Run.run(@now)
  defp summary(ticket), do: Archiving.summary({:ticket, ticket.id})
  defp counted(ticket), do: Repo.get!(Forge.Tickets.Ticket, ticket.id).blob_bytes

  @zip <<80, 75, 3, 4, 0, 0, 0, 0>> <> String.duplicate(<<0, 1, 2>>, 50)
  @text String.duplicate("a transcript line\n", 200)

  describe "what is due" do
    test "a ticket done for the days is archived, and one done for fewer is not" do
      {old, old_job} = closed(31)
      {new, new_job} = closed(29)
      blob(old, old_job, "t.jsonl", @text)
      blob(new, new_job, "t.jsonl", @text)

      assert %{"archived" => 1, "failed" => 0} = run()

      assert %{state: :packed} = summary(old)
      assert summary(new) == nil
    end

    test "a cancelled ticket is archived like a done one" do
      {ticket, job} = closed(31, status: :cancelled)
      blob(ticket, job, "t.jsonl", @text)

      assert %{"archived" => 1} = run()
      assert summary(ticket)
    end

    test "an open ticket, a held one, one with a live job and one whose job ended lately are not" do
      open = mk_ticket()
      ended_job(open, 90)

      {held, _job} = closed(90)
      held |> Ecto.Changeset.change(held_at: ago(80)) |> Repo.update!()

      {live, _job} = closed(90)
      mk_job(ticket: live, attempt: 2)

      {lately, _job} = closed(90)
      ended_job(lately, 10, %{attempt: 2})

      stuck =
        mk_ticket() |> Ecto.Changeset.change(status: :stuck, closed_at: nil) |> Repo.update!()

      ended_job(stuck, 90)

      assert %{"archived" => 0} = run()
      for t <- [open, held, live, lately, stuck], do: assert(summary(t) == nil)
    end

    test "a ticket with a hibernated conversation is a live one and is not archived" do
      {ticket, _job} = closed(90)
      chat = mk_chat(ticket: ticket, status: :hibernated)
      assert chat.status == :hibernated

      assert %{"archived" => 0} = run()
      assert summary(ticket) == nil
    end

    test "a project chat is archived thirty days after it was ended, and one never ended is not" do
      project = project_fixture()
      ended = mk_chat(project: project, status: :finished)
      idle = mk_chat(project: project, status: :finished)

      for chat <- [ended, idle], do: blob_for_chat(chat)

      Repo.insert!(%Events.Event{
        actor: %{"kind" => "user", "id" => @person},
        type: "chat.ended",
        job_id: ended.id,
        project_id: project.id,
        payload: %{"reason" => "closed"},
        inserted_at: ago(31)
      })

      Ecto.Changeset.change(ended, finished_at: ago(31)) |> Repo.update!()
      Ecto.Changeset.change(idle, finished_at: ago(90)) |> Repo.update!()

      assert %{"archived" => 1} = run()
      assert Archiving.summary({:chat, ended.id})
      assert Archiving.summary({:chat, idle.id}) == nil
    end

    test "a project chat ended lately, one reopened since, and one not finished are not due" do
      project = project_fixture()
      due = mk_chat(project: project, status: :finished)
      lately = mk_chat(project: project, status: :finished)
      reopened = mk_chat(project: project, status: :finished)
      live = mk_chat(project: project, status: :hibernated)

      for chat <- [due, lately, reopened, live], do: blob_for_chat(chat)

      for {chat, type, days} <- [
            {due, "chat.ended", 31},
            {lately, "chat.ended", 10},
            {reopened, "chat.ended", 40},
            {reopened, "chat.reopened", 5},
            {live, "chat.ended", 31}
          ] do
        Repo.insert!(%Events.Event{
          actor: %{"kind" => "user", "id" => @person},
          type: type,
          job_id: chat.id,
          project_id: project.id,
          payload: %{"reason" => "closed"},
          inserted_at: ago(days)
        })
      end

      assert %{"archived" => 1} = run()
      assert Archiving.summary({:chat, due.id})
      for chat <- [lately, reopened, live], do: assert(Archiving.summary({:chat, chat.id}) == nil)
    end

    test "a run records itself even when nothing was due" do
      assert %{"archived" => 0, "days" => 30} = run()

      assert %Events.Event{payload: %{"archived" => 0, "cutoff" => _}} =
               Repo.one(
                 from e in Events.Event,
                   where: e.type == "archive.run",
                   order_by: [desc: e.seq],
                   limit: 1
               )
    end
  end

  defp blob_for_chat(chat) do
    key = Storage.Key.job(chat.id, "transcript-chat.jsonl")
    {:ok, info} = Storage.put(key, @text)

    artifact =
      Repo.insert!(
        Forge.Artifacts.Artifact.changeset(%Forge.Artifacts.Artifact{}, %{
          job_id: chat.id,
          name: "transcript-chat.jsonl",
          kind: :blob
        })
      )

    mk_version(
      artifact: artifact,
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    )

    key
  end

  describe "what is done with each file" do
    test "text is packed, anything else removed, and the raw bytes go after the record" do
      {ticket, job} = closed(31)
      text = blob(ticket, job, "t.jsonl", @text)
      zip = blob(ticket, job, "build.zip", @zip)
      # A file the store holds that no version names: found by the listing of the job's prefix.
      {:ok, _info} = Storage.put(Storage.Key.job(job.id, "session-aa/1.jsonl"), @text)

      assert %{"archived" => 1, "saved" => saved} = run()
      assert saved > 0

      assert {:error, {:packed, _at}} = Storage.get(text)
      assert {:error, {:removed, _at}} = Storage.get(zip)
      assert {:error, {:packed, _at}} = Storage.get(Storage.Key.job(job.id, "session-aa/1.jsonl"))
      assert {:error, {:packed, _at}} = Storage.stat(text)
      assert {:error, {:packed, _at}} = Storage.read_range(text, 0, 10)
      assert {:error, :not_found} = Storage.get(Storage.Key.job(job.id, "never-there"))

      assert %{packed: %{count: 2}, removed: %{count: 1}, pack_bytes: pack} = summary(ticket)
      assert pack > 0
      assert {:ok, %{size: ^pack}} = Storage.stat(Storage.Key.pack(ticket.id, 1))
    end

    test "a file the store holds and cannot read fails the ticket and is not taken for a binary one" do
      {ticket, job} = closed(31)
      readable = blob(ticket, job, "ok.jsonl", @text)
      locked = blob(ticket, job, "locked.jsonl", @text)
      path = Path.join(Storage.Local.root(), locked)
      File.chmod!(path, 0o000)

      try do
        # The premise: this process may not read it (a superuser could, and the test says so).
        assert {:error, :eacces} = File.read(path)

        assert %{"archived" => 0, "failed" => 1} = run()
      after
        File.chmod!(path, 0o644)
      end

      assert Archiving.archive_for({:ticket, ticket.id}) == nil
      assert {:ok, @text} = Storage.get(locked)
      assert {:ok, @text} = Storage.get(readable)
    end

    test "the read-back check passes the pack it was given and refuses any other" do
      source = Run.work_dir()
      on_exit(fn -> File.rm_rf(source) end)
      file = Path.join(source, "m.txt")
      File.write!(file, @text)
      pack = Path.join(source, "p.tar.zst")
      member = "job/#{Ecto.UUID.generate()}/m.txt"
      :ok = Archiving.Pack.build([{member, file}], pack)
      key = Storage.Key.pack(Ecto.UUID.generate(), 1)
      {:ok, _info} = Storage.put(key, {:file, pack})
      hash = Archiving.Pack.hash_file(file)
      wrong = "sha256:" <> String.duplicate("2", 64)

      check = fn expected ->
        work = Run.work_dir()

        try do
          Run.check(key, expected, work)
        after
          File.rm_rf(work)
        end
      end

      assert :ok = check.(%{member => hash})
      # Another hash for the member, a member missing from the pack, one it does not hold, none.
      assert {:error, :pack_does_not_match} = check.(%{member => wrong})
      assert {:error, :pack_does_not_match} = check.(%{member => hash, "job/x/other" => hash})
      assert {:error, :pack_does_not_match} = check.(%{})
    end

    test "a file is told by its bytes and not its name" do
      {ticket, job} = closed(31)
      png = blob(ticket, job, "notes.txt", <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0>>)
      log = blob(ticket, job, "shot.png", "this is really a log\n")

      run()

      assert {:error, {:removed, _at}} = Storage.get(png)
      assert {:error, {:packed, _at}} = Storage.get(log)
    end

    test "a text file cut in the middle of a character by the sniff is still text" do
      {ticket, job} = closed(31)
      big = String.duplicate("é", 40_000)
      key = blob(ticket, job, "big.txt", big)

      run()

      assert {:error, {:packed, _at}} = Storage.get(key)
    end

    test "the documents and the rows stay: a version of a removed file is still there" do
      {ticket, job} = closed(31)
      zip = blob(ticket, job, "build.zip", @zip)
      doc = mk_version(artifact: mk_artifact(ticket: ticket))

      run()

      assert Repo.get(Forge.Artifacts.Version, doc.id).content =~ "Refinement"

      assert Repo.exists?(
               from v in Forge.Artifacts.Version, where: v.blob_uri == ^Storage.uri(zip)
             )
    end

    test "a key another ticket's version also names is neither packed nor deleted" do
      {ticket, job} = closed(31)
      shared = blob(ticket, job, "shared.txt", @text)
      {other, _other_job} = closed(1)

      mk_version(
        artifact: mk_artifact(ticket: other, name: "elsewhere.txt", kind: :blob),
        content: nil,
        blob_uri: Storage.uri(shared),
        content_hash: Storage.hash(@text)
      )

      run()

      assert {:ok, @text} = Storage.get(shared)
      assert Repo.aggregate(from(e in Entry, where: e.key == ^shared), :count) == 0
    end

    test "a key another job's session row names is left" do
      {_ticket, job} = closed(31)
      key = Storage.Key.job(job.id, "session-aa/1.jsonl")
      {:ok, _info} = Storage.put(key, @text)
      other = ended_job(mk_ticket(), 1)
      Ecto.Changeset.change(other, session_blob: %{"key" => key}) |> Repo.update!()

      run()

      assert {:ok, @text} = Storage.get(key)
    end

    test "a done release's builds are kept as they are, a cancelled one's are removed" do
      {:ok, release} = YamlElixir.read_from_string(@release)

      {done, done_job} = closed(31, workflow: release)
      {cancelled, cancelled_job} = closed(31, workflow: release, status: :cancelled)

      kept = blob(done, done_job, "out-aa/1", @zip, "dist/app.zip")
      removed = blob(cancelled, cancelled_job, "out-aa/1", @zip, "dist/app.zip")
      shot = blob(done, done_job, "out-bb/1", @zip, "shots/one.png")

      assert %{"archived" => 2} = run()

      assert {:ok, @zip} = Storage.get(kept)
      assert {:error, {:removed, _at}} = Storage.get(removed)
      assert {:error, {:removed, _at}} = Storage.get(shot)
      assert %{kept: %{count: 1}} = summary(done)
    end

    test "a file that does not match the hash its version recorded stops the ticket, whole" do
      {ticket, job} = closed(31)
      good = blob(ticket, job, "good.txt", @text)
      bad = blob(ticket, job, "bad.txt", @text)

      # The bytes in the store are no longer the ones the version recorded.
      :ok = Storage.delete(bad)
      {:ok, _info} = Storage.put(bad, "something else entirely\n")

      assert %{"archived" => 0, "failed" => 1} = run()

      assert {:ok, @text} = Storage.get(good)
      assert {:ok, "something else entirely\n"} = Storage.get(bad)
      assert summary(ticket) == nil
      assert {:error, :not_found} = Storage.get(Storage.Key.pack(ticket.id, 1))
    end

    test "the sizes: what remains is the pack and what was kept" do
      {ticket, job} = closed(31)

      Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket.id),
        set: [blob_bytes: 5_000]
      )

      blob(ticket, job, "t.jsonl", @text)
      blob(ticket, job, "build.zip", @zip)

      run()

      pack = summary(ticket).pack_bytes
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == pack
    end
  end

  describe "the harness stream" do
    defp stream(job, types) do
      for type <- types do
        {:ok, _} =
          Events.append(type, {:job, job.id}, %{
            ticket_id: job.ticket_id,
            job_id: job.id,
            payload: %{"x" => 1}
          })
      end
    end

    defp types(job), do: job.id |> Events.for_job() |> Enum.map(& &1.type) |> Enum.sort()

    test "is swept for every job of an archived ticket, a conversation's too, by the database's list" do
      {ticket, job} = closed(31)
      chat = mk_chat(ticket: ticket, status: :finished)

      for j <- [job, chat] do
        stream(j, ~w(job.harness.tool_use job.harness.text job.harness.tool_result job.created))
      end

      run()

      for j <- [job, chat] do
        assert types(j) == Enum.sort(~w(job.harness.text job.created job.swept))
      end

      assert %Events.Event{payload: %{"removed" => 2, "archived" => true}} =
               Events.latest_for_job(job.id, "job.swept")
    end

    test "of a ticket that is not archived stays, however old its jobs" do
      ticket = mk_ticket()
      job = ended_job(ticket, 90)
      stream(job, ~w(job.harness.tool_use job.harness.tool_result))

      run()

      assert types(job) == ~w(job.harness.tool_result job.harness.tool_use)
    end

    test "an archived ticket records one event with counts and no key or content" do
      {ticket, job} = closed(31)
      blob(ticket, job, "t.jsonl", @text)
      stream(job, ~w(job.harness.tool_use))

      run()

      event = Events.for_ticket(ticket.id) |> Enum.find(&(&1.type == "ticket.archived"))

      assert Enum.sort(Map.keys(event.payload)) ==
               ~w(generation kept kept_bytes pack_bytes packed packed_bytes removed removed_bytes saved stream_events)

      assert event.payload["packed"] == 1
      assert event.payload["stream_events"] == 1
      refute inspect(event.payload) =~ "job/"
    end
  end

  describe "a crash" do
    test "after the record and before the raw bytes go leaves them, and the next run deletes them" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)

      run()
      archive = Archiving.archive_for({:ticket, ticket.id})
      assert archive.settled

      # What the crash left: the record says unsettled, and the raw bytes are back beside the pack.
      Ecto.Changeset.change(archive, settled: false) |> Repo.update!()
      {:ok, _info} = Storage.put(key, @text)
      assert {:ok, @text} = Storage.get(key)

      assert %{"settled" => 1} = run()

      assert {:error, {:packed, _at}} = Storage.get(key)
      assert Archiving.archive_for({:ticket, ticket.id}).settled
    end

    test "a pack left under the next key by a crash is replaced, not refused" do
      {ticket, job} = closed(31)
      blob(ticket, job, "t.jsonl", @text)
      {:ok, _info} = Storage.put(Storage.Key.pack(ticket.id, 1), "half a pack")

      assert %{"archived" => 1} = run()
      assert {:ok, %{size: size}} = Storage.stat(Storage.Key.pack(ticket.id, 1))
      assert size == summary(ticket).pack_bytes
    end
  end

  describe "unpacking" do
    defp unpack(ticket), do: Archiving.unpack({:ticket, ticket.id}, {:user, @person})

    test "puts every packed file back byte for byte, leaves the removed, and says until when" do
      {ticket, job} = closed(31)
      text = blob(ticket, job, "t.jsonl", @text)
      zip = blob(ticket, job, "build.zip", @zip)
      run()

      assert {:ok, %{restored: 1, bytes: bytes, until: until}} = unpack(ticket)
      assert bytes == byte_size(@text)
      assert DateTime.diff(until, DateTime.utc_now(), :day) in 6..7

      assert {:ok, @text} = Storage.get(text)
      assert {:ok, %{hash: hash}} = Storage.stat(text)
      assert hash == Storage.hash(@text)
      assert {:error, {:removed, _at}} = Storage.get(zip)

      assert %{state: :unpacked, unpacked_by: %{"id" => @person}} = summary(ticket)

      assert %{payload: %{"restored" => 1}} =
               Events.for_ticket(ticket.id) |> Enum.find(&(&1.type == "ticket.unpacked"))
    end

    test "while unpacked, a second unpack restores nothing and moves the date" do
      {ticket, job} = closed(31)
      blob(ticket, job, "t.jsonl", @text)
      run()
      {:ok, _first} = unpack(ticket)
      Repo.update_all(from(a in Archive), set: [unpacked_until: ago(0)])

      assert {:ok, %{restored: 0, bytes: 0, until: until}} = unpack(ticket)
      assert DateTime.compare(until, DateTime.utc_now()) == :gt
      # And it is what the archive keeps, not only what was answered.
      assert %{unpacked_until: ^until} = Archiving.archive_for({:ticket, ticket.id})
    end

    test "a ticket that is not archived says so" do
      {ticket, _job} = closed(1)
      assert {:error, :not_archived} = unpack(ticket)
    end

    test "a pack that cannot be read restores nothing and says so" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()

      pack = Storage.Key.pack(ticket.id, 1)
      :ok = Storage.delete(pack)
      {:ok, _info} = Storage.put(pack, "not a pack")

      assert {:error, {:unreadable_pack, _reason}} = unpack(ticket)
      assert {:error, {:packed, _at}} = Storage.get(key)
      assert %{state: :packed} = summary(ticket)
    end

    test "a member that does not match its recorded hash is refused" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()

      Repo.update_all(from(e in Entry, where: e.key == ^key),
        set: [content_hash: "sha256:" <> String.duplicate("2", 64)]
      )

      assert {:error, {:unreadable_pack, {:hash_mismatch, ^key}}} = unpack(ticket)
      assert {:error, {:packed, _at}} = Storage.get(key)
    end

    test "what an unpack put back is no longer packed, and a removed file is still removed" do
      {ticket, job} = closed(31)
      text = blob(ticket, job, "t.jsonl", @text)
      zip = blob(ticket, job, "build.zip", @zip)
      run()
      assert %{^text => {:packed, _}, ^zip => {:removed, _}} = Archiving.states([text, zip])

      assert {:ok, %{restored: 1}} = unpack(ticket)

      states = Archiving.states([text, zip])
      refute Map.has_key?(states, text)
      assert %{^zip => {:removed, _at}} = states
    end

    test "an unpack that fails halfway leaves none of the copies it wrote" do
      {ticket, job} = closed(31)
      # The pack is written, and read back, in the reverse of the keys' order: `b.txt` is put back
      # before `a.txt` is met and refused, so a copy of it is there to be deleted again.
      first = blob(ticket, job, "a.txt", @text)
      second = blob(ticket, job, "b.txt", @text <> "second\n")
      run()

      Repo.update_all(from(e in Entry, where: e.key == ^first),
        set: [content_hash: "sha256:" <> String.duplicate("2", 64)]
      )

      assert {:error, {:unreadable_pack, {:hash_mismatch, ^first}}} = unpack(ticket)

      assert {:error, {:packed, _at}} = Storage.get(second)
      assert %{state: :packed, settled: true} = Archiving.archive_for({:ticket, ticket.id})
    end

    test "settling an unpacked archive that was left unsettled keeps what the unpack restored" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()
      assert {:ok, %{restored: 1}} = unpack(ticket)

      Repo.update_all(from(a in Archive, where: a.ticket_id == ^ticket.id), set: [settled: false])
      assert :ok = Run.settle(Archiving.archive_for({:ticket, ticket.id}))

      assert {:ok, @text} = Storage.get(key)
    end

    test "a file withdrawn since is not restored" do
      {ticket, job} = closed(31)
      kept = blob(ticket, job, "kept.txt", @text)
      gone = blob(ticket, job, "withdrawn.txt", "taken back\n")
      run()

      assert :packed = Archiving.note_withdrawn(gone)
      assert Archiving.archive_for({:ticket, ticket.id}).repack

      withdraw(ticket, gone)
      assert {:ok, %{restored: 1}} = unpack(ticket)

      assert {:ok, @text} = Storage.get(kept)
      assert {:error, {:packed, _at}} = Storage.get(gone)
    end

    defp withdraw(ticket, key) do
      version =
        Repo.one!(from v in Forge.Artifacts.Version, where: v.blob_uri == ^Storage.uri(key))

      user = Forge.AccountsFixtures.user_fixture()

      Repo.insert!(%Forge.Attachments.Attachment{
        name: "withdrawn.txt",
        original_name: "withdrawn.txt",
        size: 10,
        to_kind: :ticket,
        to_event_seq: 1,
        author: %{"kind" => "user", "id" => user.id},
        ticket_id: ticket.id,
        user_id: user.id,
        artifact_version_id: version.id,
        withdrawn_at: DateTime.utc_now(),
        withdrawn_by: %{"kind" => "user", "id" => user.id},
        withdrawn_user_id: user.id
      })
    end
  end

  describe "a file withdrawn from an archive" do
    test "the pack that held only it is deleted, not kept with its bytes" do
      {ticket, job} = closed(31)
      only = blob(ticket, job, "only.txt", "taken back\n")
      run()
      assert {:ok, _info} = Storage.stat(Storage.Key.pack(ticket.id, 1))

      assert :packed = Archiving.note_withdrawn(only)
      withdraw(ticket, only)

      assert %{"archived" => 1} = run()

      assert {:error, :not_found} = Storage.get(Storage.Key.pack(ticket.id, 1))

      assert %{pack_key: nil, pack_bytes: 0, repack: false} =
               Archiving.archive_for({:ticket, ticket.id})

      assert {:error, {:removed, _at}} = Storage.get(only)
    end

    test "one withdrawn before the pack was recorded is in it, and the archive asks to be built again" do
      {ticket, job} = closed(31)
      kept = blob(ticket, job, "kept.txt", @text)
      raced = blob(ticket, job, "raced.txt", "taken back\n")
      # Its row says withdrawn and its bytes were still there when the pack was built.
      withdraw(ticket, raced)

      assert %{"archived" => 1} = run()
      assert %{repack: true} = Archiving.archive_for({:ticket, ticket.id})

      assert %{"archived" => 1} = run()
      assert %{repack: false} = Archiving.archive_for({:ticket, ticket.id})
      assert {:error, {:removed, _at}} = Storage.get(raced)
      assert {:error, {:packed, _at}} = Storage.get(kept)
    end

    test "a carried member withdrawn while the pack was built is in the pack, as a fresh one is" do
      built = %{
        carried: [{"attachments/carried.txt", "/tmp/c", "h1"}],
        fresh: [{"attachments/fresh.txt", "/tmp/f", "h2"}]
      }

      assert Run.raced?(built, ["attachments/carried.txt"])
      assert Run.raced?(built, ["attachments/fresh.txt"])
      refute Run.raced?(built, ["attachments/other.txt"])
      refute Run.raced?(%{carried: [], fresh: []}, ["attachments/carried.txt"])
    end

    test "while the ticket is unpacked a repack waits: the seven days are kept" do
      {ticket, job} = closed(31)
      kept = blob(ticket, job, "kept.txt", @text)
      gone = blob(ticket, job, "withdrawn.txt", "taken back\n")
      run()
      assert {:ok, %{restored: 2}} = unpack(ticket)

      assert :packed = Archiving.note_withdrawn(gone)
      withdraw(ticket, gone)

      assert %{"archived" => 0} = run()
      assert %{state: :unpacked} = summary(ticket)
      assert {:ok, @text} = Storage.get(kept)
    end
  end

  describe "a chat asked to be repacked while it is unpacked" do
    test "waits, as a ticket does: the seven days are kept" do
      project = project_fixture()
      chat = mk_chat(project: project, status: :finished)
      key = blob_for_chat(chat)

      Repo.insert!(%Events.Event{
        actor: %{"kind" => "user", "id" => @person},
        type: "chat.ended",
        job_id: chat.id,
        project_id: project.id,
        payload: %{"reason" => "closed"},
        inserted_at: ago(31)
      })

      Ecto.Changeset.change(chat, finished_at: ago(31)) |> Repo.update!()
      assert %{"archived" => 1} = run()
      assert {:ok, %{restored: 1}} = Archiving.unpack({:chat, chat.id}, {:user, @person})

      Repo.update_all(from(a in Archive, where: a.job_id == ^chat.id), set: [repack: true])

      assert %{"archived" => 0} = run()
      assert %{state: :unpacked} = Archiving.summary({:chat, chat.id})
      assert {:ok, @text} = Storage.get(key)
    end
  end

  describe "the end of an unpack" do
    test "removes the unpacked copies and keeps the pack, once the days are past and the ticket is closed" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()
      packed_size = counted(ticket)
      {:ok, _unpacked} = unpack_now(ticket)
      assert counted(ticket) == packed_size + byte_size(@text)
      Repo.update_all(from(a in Archive), set: [unpacked_until: ago(1)])

      assert %{"expired" => 1} = run()

      assert {:error, {:packed, _at}} = Storage.get(key)
      assert {:ok, _info} = Storage.stat(Storage.Key.pack(ticket.id, 1))
      assert %{state: :packed} = summary(ticket)
      # What the unpack added to the size is taken off again, and is not owed a second time.
      assert counted(ticket) == packed_size
      assert %Archive{restored_bytes: 0} = Archiving.archive_for({:ticket, ticket.id})
    end

    test "not while the ticket is open again" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()
      {:ok, _unpacked} = unpack_now(ticket)
      Repo.update_all(from(a in Archive), set: [unpacked_until: ago(1)])
      Ecto.Changeset.change(ticket, status: :active, closed_at: nil) |> Repo.update!()

      assert %{"expired" => 0} = run()
      assert {:ok, @text} = Storage.get(key)
    end

    test "not while a conversation is live on it" do
      {ticket, job} = closed(31)
      key = blob(ticket, job, "t.jsonl", @text)
      run()
      {:ok, _unpacked} = unpack_now(ticket)
      Repo.update_all(from(a in Archive), set: [unpacked_until: ago(1)])
      mk_chat(ticket: ticket, status: :hibernated)

      assert %{"expired" => 0} = run()
      assert {:ok, @text} = Storage.get(key)
    end

    test "a ticket done again is archived again: one new pack, built from the old and the new" do
      {ticket, job} = closed(31)
      old = blob(ticket, job, "t.jsonl", @text)
      run()
      {:ok, _unpacked} = unpack_now(ticket)

      # It was reopened, worked on and done again, long enough ago.
      second = ended_job(ticket, 31, %{attempt: 2})
      fresh = blob(ticket, second, "t2.jsonl", "the second round\n")

      Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket.id),
        set: [closed_at: ago(31)]
      )

      Repo.update_all(from(a in Archive), set: [archived_at: ago(60)])

      assert %{"archived" => 1} = run()

      assert %{generation: 2, packed: %{count: 2}, state: :packed} = summary(ticket)

      # What the earlier unpack restored is not carried into the new archive, whose size is its pack.
      assert %Archive{restored_bytes: 0} = Archiving.archive_for({:ticket, ticket.id})
      assert {:error, {:packed, _at}} = Storage.get(old)
      assert {:error, {:packed, _at}} = Storage.get(fresh)

      # The first pack goes only once the second is the record; the second holds both.
      assert {:error, :not_found} = Storage.get(Storage.Key.pack(ticket.id, 1))
      assert {:ok, _info} = Storage.stat(Storage.Key.pack(ticket.id, 2))

      assert {:ok, %{restored: 2}} = unpack_now(ticket)
      assert {:ok, @text} = Storage.get(old)
      assert {:ok, "the second round\n"} = Storage.get(fresh)
    end

    defp unpack_now(ticket), do: Archiving.unpack({:ticket, ticket.id}, {:user, @person})
  end

  describe "counting" do
    test "a ticket made now starts at 0, so its size is drawn from the first write" do
      ticket = mk_ticket()
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == 0

      job = mk_job(ticket: ticket)
      Archiving.add_bytes(job.id, 40)
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == 40
    end

    test "a ticket nobody counted is counted by the run, and one with a running job waits" do
      {counted, job} = closed(1)
      blob(counted, job, "t.jsonl", @text)

      running = mk_ticket()
      running_job = mk_job(ticket: running, status: :running)
      {:ok, _info} = Storage.put(Storage.Key.job(running_job.id, "x.log"), "x")

      # Both are what a ticket that predates the archive is: not counted yet.
      Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id in ^[counted.id, running.id]),
        set: [blob_bytes: nil]
      )

      assert %{"counted" => n} = run()
      assert n >= 1

      assert Repo.get(Forge.Tickets.Ticket, counted.id).blob_bytes == byte_size(@text)
      assert Repo.get(Forge.Tickets.Ticket, running.id).blob_bytes == nil
    end

    test "a put through the store's door, a prune and an unpack move it by the right amount" do
      {ticket, job} = closed(31)

      Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket.id),
        set: [blob_bytes: 100]
      )

      Archiving.add_bytes(job.id, 50)
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == 150
      Archiving.add_bytes(job.id, -500)
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == 0

      # Not counted yet stays not counted, whatever is added.
      Repo.update_all(from(t in Forge.Tickets.Ticket, where: t.id == ^ticket.id),
        set: [blob_bytes: nil]
      )

      Archiving.add_bytes(job.id, 50)
      assert Repo.get(Forge.Tickets.Ticket, ticket.id).blob_bytes == nil
    end
  end
end
