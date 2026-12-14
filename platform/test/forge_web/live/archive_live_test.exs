defmodule ForgeWeb.ArchiveLiveTest do
  @moduledoc """
  What the screens say of an archived ticket and chat (`docs/design/storage.md` § Retention and
  archiving, `docs/design/ui.md` § The details): the `storage` fact, the *Archived on* notice with
  its Unpack dialog, a packed and a removed file's row, a restore and a jump that unpack, a chat's
  own notice and what a conversation on a packed ticket says.

  **The button is drawn only for whoever may restore the ticket, and the server refuses everyone
  else whatever was drawn**: the page of a member removed from the project after it opened is the
  test of that, and it is refused in place. What is true of the archive now (an unpacked archive's
  files are back) is what is drawn.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.ArchivedFixtures, only: [archived_at: 0, take!: 4]

  import Forge.ForgeFixtures,
    only: [
      artifact_fixture: 1,
      chat_fixture: 1,
      job_fixture: 1,
      ticket_fixture: 1,
      version_fixture: 1
    ]

  import Forge.GitFixtures
  import Forge.MergeFixtures, only: [jump_files: 0]
  import ForgeTest.Way, only: [open!: 1]
  import ForgeWeb.PageDoorFixtures, only: [published!: 3]
  import Phoenix.LiveViewTest

  alias Forge.{Archiving, Artifacts, Events, Jobs, Projects, Repo, Storage, Tickets}
  alias Forge.Archiving.{Archive, Run}

  @mib 1_048_576
  @now ~U[2026-12-13 12:00:00Z]
  @text String.duplicate("a transcript line\\n", 200)
  @zip <<80, 75, 3, 4, 0, 0, 0, 0>> <> String.duplicate(<<0, 1, 2>>, 50)

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "ar-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(jump_files()),
          default_branch: "main"
        },
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    %{project: project, ticket: ticket}
  end

  defp page(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"
  defp docs(project, ticket), do: page(project, ticket) <> "?tab=docs"
  defp unpack_page(project, ticket), do: docs(project, ticket) <> "&details=archive"

  defp ago(days), do: DateTime.add(@now, -days * 86_400 - 60)

  # A Docs row, by the name of its file.
  defp doc(name), do: ~s(#docs section[id="doc-#{name}"])

  defp key_of(version_id) do
    uri = Repo.one(from v in Artifacts.Version, where: v.id == ^version_id, select: v.blob_uri)
    {:ok, key} = Storage.key_from_uri(uri)
    key
  end

  # What `Forge.Archiving.Run` leaves in the row of a ticket it archived, with figures that read
  # as whole sizes (`670 MB`, `3 MB`) and the day `Forge.ArchivedFixtures` says it ran.
  defp archive!(ticket, attrs \\ %{}) do
    defaults = %{
      ticket_id: ticket.id,
      project_id: ticket.project_id,
      archived_at: archived_at(),
      packed_count: 12,
      packed_bytes: 670 * @mib,
      pack_bytes: 3 * @mib,
      removed_count: 4,
      removed_bytes: 210 * @mib
    }

    Repo.insert!(struct(Archive, Map.merge(defaults, attrs)))
  end

  defp unpacked!(archive, by) do
    archive
    |> Ecto.Changeset.change(
      state: :unpacked,
      unpacked_at: ~U[2026-12-12 09:00:00Z],
      unpacked_until: ~U[2027-01-27 09:00:00Z],
      unpacked_by: %{"kind" => "user", "id" => by.id}
    )
    |> Repo.update!()
  end

  defp bytes!(ticket, n) do
    query = from(t in Tickets.Ticket, where: t.id == ^ticket.id)
    {1, _rows} = Repo.update_all(query, set: [blob_bytes: n])
  end

  defp status!(ticket, status),
    do: ticket |> Ecto.Changeset.change(status: status) |> Repo.update!()

  # A file on the ticket, in the store and named by a version (`Forge.Archiving.RunTest` does the
  # same for the archive's own run).
  defp blob!(ticket, name, bytes) do
    key = "job/#{Ecto.UUID.generate()}/#{name}"
    stored!(ticket, key, name, bytes)
    key
  end

  defp stored!(ticket, key, name, bytes) do
    {:ok, info} = Storage.put(key, bytes)

    version_fixture(%{
      artifact: artifact_fixture(%{ticket: ticket, name: name, kind: :blob}),
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    })
  end

  # A ticket that closed 31 days before `@now`, with a job that finished then, one event of the
  # harness's stream, and two files: the job's transcript (text) and a build (not).
  defp closed!(project, status, ticket \\ nil) do
    ticket = ticket || ticket_fixture(%{project: project})

    job =
      %{ticket: ticket, attempt: 9}
      |> job_fixture()
      |> Ecto.Changeset.change(status: :finished, outcome: :converged, finished_at: ago(31))
      |> Repo.update!()

    for other <- Jobs.for_ticket(ticket.id), other.id != job.id do
      other |> Ecto.Changeset.change(status: :finished, outcome: :converged) |> Repo.update!()
    end

    {:ok, _event} =
      Events.append("job.harness.tool_use", {:job, job.id}, %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{"id" => "c1", "name" => "Bash", "input" => %{}}
      })

    transcript = "transcript-#{job.state}-#{job.attempt}.jsonl"
    stored!(ticket, Storage.Key.job(job.id, transcript), transcript, @text)
    stored!(ticket, Storage.Key.job(job.id, "build.zip"), "build.zip", @zip)

    ticket |> Ecto.Changeset.change(status: status, closed_at: ago(31)) |> Repo.update!()
  end

  # An ended project chat with a transcript, archived by the run.
  defp archived_chat!(project) do
    chat = chat_fixture(%{project: project, status: :finished})
    key = Storage.Key.job(chat.id, "transcript-chat.jsonl")
    {:ok, info} = Storage.put(key, @text)

    attrs = %{job_id: chat.id, name: "transcript-chat.jsonl", kind: :blob}
    artifact = Repo.insert!(Artifacts.Artifact.changeset(%Artifacts.Artifact{}, attrs))

    version_fixture(%{
      artifact: artifact,
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    })

    Repo.insert!(%Events.Event{
      actor: %{"kind" => "user", "id" => Ecto.UUID.generate()},
      type: "chat.ended",
      job_id: chat.id,
      project_id: project.id,
      payload: %{"reason" => "closed"},
      inserted_at: ago(31)
    })

    chat |> Ecto.Changeset.change(finished_at: ago(31)) |> Repo.update!()
    assert %{"archived" => 1} = Run.run(@now)
    chat
  end

  # A done ticket, resting, as `ForgeWeb.TicketJumpLiveTest` leaves one.
  defp done!(ticket) do
    for job <- Jobs.for_ticket(ticket.id) do
      job |> Ecto.Changeset.change(status: :finished, outcome: :converged) |> Repo.update!()
    end

    ticket |> Ecto.Changeset.change(state: "merged", status: :done) |> Repo.update!()
  end

  defp open_fold(view) do
    open!(view)
    view |> form("#way-sheet-form", %{"other" => "open"}) |> render_change()
  end

  describe "the storage fact" do
    test "is not drawn until the ticket's blobs have been counted", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      # What every ticket that predates the archive is until a run has counted it.
      bytes!(ticket, nil)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#ticket-facts", "branch")
      refute has_element?(view, "#ticket-facts", "storage")
    end

    test "is what the blobs weigh while the ticket is not archived, last of the facts", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      bytes!(ticket, 670 * @mib)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#ticket-facts .ui-fact:last-child", "storage")
      assert has_element?(view, "#ticket-facts .ui-fact-value--wrap", "670 MB")
    end

    test "says archived and what remains, and until when while it is unpacked", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      bytes!(ticket, 3_250_000)
      archive = archive!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#ticket-facts .ui-fact-value--wrap", "archived · 3.1 MB")

      bytes!(ticket, 248 * @mib)
      unpacked!(archive, user)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(
               view,
               "#ticket-facts .ui-fact-value--wrap",
               "archived · unpacked until 27 Jan · 248 MB"
             )
    end
  end

  describe "the archived notice" do
    test "is not drawn for a ticket nobody archived", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      {:ok, view, _html} = live(conn, page(project, ticket))

      refute has_element?(view, "#ticket-archive")
      refute has_element?(view, "#ticket-archive-dialog")
    end

    test "says when, what was packed and removed, and offers Unpack…", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#frame-details #ticket-archive", "Archived on 1 Dec 2026")
      assert has_element?(view, "#ticket-archive", "12 files packed, 670 MB → 3 MB")
      assert has_element?(view, "#ticket-archive", "4 files removed, 210 MB")
      assert has_element?(view, "#ticket-archive-unpack", "Unpack…")
      refute has_element?(view, "#ticket-archive", "Unpack again")
    end

    test "comes under the facts", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      {:ok, _view, html} = live(conn, page(project, ticket))

      {archive, _length} = :binary.match(html, ~s(id="ticket-archive"))
      {facts, _length} = :binary.match(html, ~s(id="ticket-facts"))
      assert facts < archive
    end

    test "after an unpack says until when and who did it, and offers Unpack again…", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      ticket |> archive!() |> unpacked!(user)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#ticket-archive", "Archived on 1 Dec 2026, unpacked until")
      assert has_element?(view, "#ticket-archive", "Unpacked 12 Dec 2026 by #{user.email}")
      assert has_element?(view, "#ticket-archive-unpack", "Unpack again…")
    end

    test "is where the details open when the address asks for it", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)

      {:ok, closed, _html} = live(conn, page(project, ticket))
      assert has_element?(closed, ".frame-drop--details[hidden]")

      {:ok, view, _html} = live(conn, unpack_page(project, ticket))
      refute has_element?(view, ".frame-drop--details[hidden]")
      assert has_element?(view, "#frame-details #ticket-archive-unpack")
      assert has_element?(view, "#docs")
    end

    test "is said in the details alone: no view of the ticket has a band for it", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      status!(ticket, :done)
      archive!(ticket)

      for tab <- ~w(steps changes docs activity) do
        {:ok, view, html} = live(conn, page(project, ticket) <> "?tab=#{tab}")

        assert has_element?(view, "#frame-details #ticket-archive"), tab
        assert length(Regex.scan(~r/id="ticket-archive"/, html)) == 1, tab
      end
    end
  end

  describe "the dialog" do
    test "is drawn in the notice with the four sentences, and never as a data-confirm", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      {:ok, view, html} = live(conn, page(project, ticket))

      assert has_element?(view, "dialog#ticket-archive-dialog")
      assert has_element?(view, "#ticket-archive-dialog", "puts 670 MB back on the disk")
      assert has_element?(view, "#ticket-archive-dialog", "pages, its jobs and the API until")
      assert has_element?(view, "#ticket-archive-dialog", "Then it is removed again")
      assert has_element?(view, "#ticket-archive-dialog", "The 4 removed files do not come back")
      assert has_element?(view, "#ticket-archive-dialog-keep", "Keep it packed")
      assert has_element?(view, "#ticket-archive-dialog-go", "Unpack")
      refute html =~ "data-confirm"
    end

    test "Unpack unpacks the ticket and says until when, by whom, and what was done", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = closed!(project, :done)
      assert %{"archived" => 1} = Run.run(@now)
      assert %{state: :packed} = Archiving.summary({:ticket, ticket.id})

      {:ok, view, _html} = live(conn, page(project, ticket))
      view |> element("#ticket-archive-dialog-go") |> render_click()

      assert %{state: :unpacked, unpacked_by: %{"id" => who}} =
               Archiving.summary({:ticket, ticket.id})

      assert who == user.id
      assert has_element?(view, "#ticket-archive", "unpacked until")
      assert has_element?(view, "#ticket-archive", "by #{user.email}")
      assert has_element?(view, "#ticket-archive-unpack", "Unpack again…")
      assert has_element?(view, "#ticket-facts .ui-fact-value--wrap", "archived · unpacked until")

      {:ok, activity, _html} = live(conn, page(project, ticket) <> "?tab=activity")
      assert has_element?(activity, "#ticket-events", "archived: 1 file packed, 1 file removed")
      assert has_element?(activity, "#ticket-events", "unpacked 1 file until")
      assert has_element?(activity, "#ticket-events", user.email)
    end

    test "a ticket whose pin no longer parses still offers the notice and unpacks", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = closed!(project, :done)
      assert %{"archived" => 1} = Run.run(@now)

      ticket |> Ecto.Changeset.change(workflow: %{"no longer" => "a workflow"}) |> Repo.update!()

      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, "#unreadable-pin", "can no longer be read")
      assert has_element?(view, "#ticket-archive", "packed")

      view |> element("#ticket-archive-dialog-go") |> render_click()

      assert %{state: :unpacked, unpacked_by: %{"id" => who}} =
               Archiving.summary({:ticket, ticket.id})

      assert who == user.id
      assert has_element?(view, "#ticket-archive", "unpacked until")
    end

    test "a member removed from the project after the page opened is refused where they pressed",
         ctx do
      %{conn: conn, project: project, ticket: ticket, user: admin} = ctx
      archive!(ticket)

      member = Forge.AccountsFixtures.user_fixture()
      {:ok, _member} = Projects.put_member(project, member, :member, admin)
      {:ok, view, _html} = live(log_in_user(conn, member), page(project, ticket))
      assert has_element?(view, "#ticket-archive-unpack")

      :ok = Projects.remove_member(project, member, admin)
      render_click(view, "unpack", %{"ticket" => ticket.id})

      assert %{state: :packed} = Archiving.summary({:ticket, ticket.id})
      assert has_element?(view, "#ticket-archive #ticket-archive-refusal", "you may not do that")
      # And the page stops offering what it would refuse.
      refute has_element?(view, "#ticket-archive-unpack")
      refute has_element?(view, "#ticket-archive-dialog")
    end

    test "a pack that cannot be read is refused in the notice, and nothing is unpacked", ctx do
      %{conn: conn, project: project} = ctx
      ticket = closed!(project, :done)
      assert %{"archived" => 1} = Run.run(@now)

      %{pack_key: pack} = Archiving.archive_for({:ticket, ticket.id})
      :ok = Storage.delete(pack)
      {:ok, _info} = Storage.put(pack, "not a pack")

      {:ok, view, _html} = live(conn, page(project, ticket))
      view |> element("#ticket-archive-dialog-go") |> render_click()

      assert has_element?(view, "#ticket-archive-refusal", "pack could not be read")
      assert %{state: :packed} = Archiving.summary({:ticket, ticket.id})
    end
  end

  describe "Docs" do
    test "a packed file's row says so, does not unfold, and leads to the button", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      take!(ticket, blob!(ticket, "t.jsonl", @text), :packed, [])
      {:ok, view, _html} = live(conn, docs(project, ticket))

      words = "#{doc("t.jsonl")} .work-doc-archived"
      assert has_element?(view, words, "packed · unpack the ticket to read it")

      link = ~s(#{doc("t.jsonl")} a.work-doc-unpack[href="#{unpack_page(project, ticket)}"])
      assert has_element?(view, link)

      refute has_element?(view, "#{doc("t.jsonl")} details")
      refute has_element?(view, ~s(#{doc("t.jsonl")} a[href*="/artifacts/"]))
      refute has_element?(view, doc("t.jsonl"), "Raw")
    end

    test "a removed file's row says when, and has no link", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      take!(ticket, blob!(ticket, "build.zip", @zip), :removed, [])
      {:ok, view, _html} = live(conn, docs(project, ticket))

      words = "#{doc("build.zip")} .work-doc-archived"
      assert has_element?(view, words, "removed when the ticket was archived on 1 Dec 2026")
      refute has_element?(view, "#{doc("build.zip")} a")

      # Its name wraps whoever's file it is, and is not cut at the row's edge.
      assert has_element?(view, "#{doc("build.zip")} .work-doc-name .break-all", "build.zip")
      refute has_element?(view, "#{doc("build.zip")} .work-doc-name-cut")
    end

    test "a document opens as it ever did on an archived ticket", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)

      {:ok, _version} =
        Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{content: "# Plan\n"})

      {:ok, view, _html} = live(conn, docs(project, ticket))

      assert has_element?(view, "#{doc("plan.md")} details")
      refute has_element?(view, "#{doc("plan.md")} .work-doc-archived")
    end

    test "a file the archive did not touch is a row as ever", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      blob!(ticket, "other.txt", @text)
      {:ok, view, _html} = live(conn, docs(project, ticket))

      assert has_element?(view, doc("other.txt"))
      refute has_element?(view, "#{doc("other.txt")} .work-doc-archived")
    end

    test "after an unpack the packed row is read as on any ticket, and the removed one is not",
         ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      archive = archive!(ticket)
      packed = blob!(ticket, "t.jsonl", @text)
      removed = blob!(ticket, "build.zip", @zip)

      # What an unpack leaves: the packed file is back in the store under its own key, and its
      # entry says packed still, since the pack keeps what it holds.
      take!(ticket, packed, :packed, [])
      {:ok, _info} = Storage.put(packed, @text)
      take!(ticket, removed, :removed, [])
      unpacked!(archive, user)

      {:ok, view, _html} = live(conn, docs(project, ticket))

      refute has_element?(view, "#{doc("t.jsonl")} .work-doc-archived")
      assert has_element?(view, ~s(#{doc("t.jsonl")} a[href*="/artifacts/t.jsonl/"]))
      assert has_element?(view, "#{doc("build.zip")} .work-doc-archived", "removed when")
    end

    test "a page's row says it is packed, and its screen has no frame but a notice", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      {_page, version} = published!({:ticket, ticket.id}, "form", %{"index.html" => "<p>hi</p>"})
      take!(ticket, key_of(version.files["index.html"]), :packed, [])

      {:ok, view, _html} = live(conn, docs(project, ticket))
      assert has_element?(view, "#{doc("form")} .work-doc-archived", "packed · unpack")
      refute has_element?(view, ~s(#{doc("form")} a[href$="/pages/form"]))

      {:ok, screen, _html} = live(conn, page(project, ticket) <> "/pages/form")
      assert has_element?(screen, "#page-archived", "packed · unpack the ticket to read it")
      refute has_element?(screen, "#page-frame")
      refute has_element?(screen, "#page-frame-box")
      assert has_element?(screen, "#page-bar")
    end

    test "a page of an unpacked archive has its frame", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      archive = archive!(ticket)
      {_page, version} = published!({:ticket, ticket.id}, "form", %{"index.html" => "<p>hi</p>"})
      take!(ticket, key_of(version.files["index.html"]), :packed, [])
      unpacked!(archive, user)

      {:ok, screen, _html} = live(conn, page(project, ticket) <> "/pages/form")
      assert has_element?(screen, "#page-frame")
      refute has_element?(screen, "#page-archived")
    end
  end

  describe "restoring and jumping" do
    test "Restore of a packed ticket asks, in the neutral tone, and says it unpacks", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      status!(ticket, :cancelled)
      archive!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#restore-ticket-ask", "Restore")
      assert has_element?(view, ".ui-confirm--neutral #restore-ticket-confirm")
      assert has_element?(view, "#restore-ticket-confirm", "so this unpacks it first")
      assert has_element?(view, "#restore-ticket-confirm", "Unpacking puts 670 MB back")
      assert has_element?(view, "#restore-ticket-confirm", "The 4 removed files do not come back")
      assert has_element?(view, ~s(button#restore-ticket[phx-click="restore-ticket"]))
    end

    test "Restore of a ticket that is not packed is one press, as it always was", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      status!(ticket, :cancelled)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, ~s(button#restore-ticket[phx-click="restore-ticket"]))
      refute has_element?(view, "#restore-ticket-ask")

      # Nor is it asked once it is unpacked: its files are back.
      ticket |> archive!() |> unpacked!(user)
      {:ok, view, _html} = live(conn, page(project, ticket))
      refute has_element?(view, "#restore-ticket-ask")
      assert has_element?(view, "button#restore-ticket")
    end

    test "Restore unpacks the ticket, by the same person, and brings it back", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      ticket = closed!(project, :cancelled, ticket)
      assert %{"archived" => 1} = Run.run(@now)
      assert Archiving.packed?({:ticket, ticket.id})

      {:ok, view, _html} = live(conn, page(project, ticket))
      view |> element("#restore-ticket") |> render_click()

      assert Tickets.get!(ticket.id).status == :stuck

      assert %{state: :unpacked, unpacked_by: %{"id" => who}} =
               Archiving.summary({:ticket, ticket.id})

      assert who == user.id
    end

    test "a jump out of a packed done ticket says it unpacks it first", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      done!(ticket)
      archive!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))
      open_fold(view)

      assert has_element?(view, "#way-sheet", "so this unpacks it first")
      assert has_element?(view, "#way-sheet", "Unpacking puts 670 MB back on the disk")
    end

    test "a jump out of a done ticket that is not packed says nothing of it", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      done!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))
      open_fold(view)
      assert has_element?(view, "#way-sheet", "no transition leads here")
      refute has_element?(view, "#way-sheet", "unpacks it first")

      ticket |> archive!() |> unpacked!(user)
      {:ok, view, _html} = live(conn, page(project, ticket))
      open_fold(view)
      assert has_element?(view, "#way-sheet", "no transition leads here")
      refute has_element?(view, "#way-sheet", "unpacks it first")
    end
  end

  describe "conversations" do
    test "a packed ticket says so where New chat › was, and offers none", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket))

      assert has_element?(view, "#ticket-chat-packed", "packed · unpack to open a chat")
      refute has_element?(view, ~s(a[href*="/chats/new"]))
    end

    test "an unpacked or an unarchived ticket offers New chat › as ever", ctx do
      %{conn: conn, project: project, ticket: ticket, user: user} = ctx
      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, ~s(a[href*="/chats/new"]), "New chat")

      ticket |> archive!() |> unpacked!(user)
      {:ok, view, _html} = live(conn, page(project, ticket))
      assert has_element?(view, ~s(a[href*="/chats/new"]), "New chat")
      refute has_element?(view, "#ticket-chat-packed")
    end

    test "opening one on a packed ticket by its address is refused in words", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)

      {:ok, view, _html} =
        live(conn, ~p"/chats/new?project=#{project.name}&ticket=#{ticket.number}")

      view |> form("#chat-form", %{"chat" => %{"text" => "what is this?"}}) |> render_submit()
      assert has_element?(view, "#chat-form-error", "that ticket is packed")
    end

    test "a conversation on a packed ticket has no composer, and says why", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      archive!(ticket)
      chat = chat_fixture(%{project: project, ticket_id: ticket.id, status: :hibernated})
      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

      refute has_element?(view, "#say")
      assert has_element?(view, "#chat-packed", "packed · unpack the ticket to carry on")

      link = ~s(#chat-packed a[href="#{page(project, ticket)}?details=archive"])
      assert has_element?(view, link, "unpack the ticket")
    end

    test "an ended project chat that was archived says so, and any member unpacks it", ctx do
      %{conn: conn, project: project, user: user} = ctx
      chat = archived_chat!(project)

      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")
      # The run is given a day of its own, but the archive says the day it really ran.
      day = Calendar.strftime(Archiving.summary({:chat, chat.id}).archived_at, "%-d %b %Y")
      assert has_element?(view, "#chat-archive", "Archived on #{day}")
      assert has_element?(view, "#chat-archive", "1 file packed")
      assert has_element?(view, "#chat-archive-unpack", "Unpack…")
      assert has_element?(view, "#chat-archive-dialog", "the conversation's pages and its jobs")
      refute has_element?(view, "#chat-archive-dialog", "the API")

      view |> element("#chat-archive-dialog-go") |> render_click()

      assert %{state: :unpacked, unpacked_by: %{"id" => who}} =
               Archiving.summary({:chat, chat.id})

      assert who == user.id
      assert has_element?(view, "#chat-archive", "unpacked until")
      assert has_element?(view, "#chat-archive-unpack", "Unpack again…")

      unpacked = Events.latest_for_job(chat.id, "chat.unpacked")
      assert unpacked.actor == %{"kind" => "user", "id" => user.id}
    end

    test "a chat that was never archived has no notice", %{conn: conn, project: project} do
      chat = chat_fixture(%{project: project, status: :hibernated})
      {:ok, view, _html} = live(conn, ~p"/chats/#{chat.id}")

      refute has_element?(view, "#chat-archive")
    end
  end

  describe "a conversation's swept line" do
    defp swept_chat!(project, ticket_id) do
      chat = chat_fixture(%{project: project, ticket_id: ticket_id, status: :finished})
      key = Storage.Key.job(chat.id, "transcript-chat.jsonl")
      attrs = %{job_id: chat.id, name: "transcript-chat.jsonl", kind: :blob}
      artifact = Repo.insert!(Artifacts.Artifact.changeset(%Artifacts.Artifact{}, attrs))

      version_fixture(%{
        artifact: artifact,
        content: nil,
        blob_uri: Storage.uri(key),
        content_hash: "h"
      })

      {:ok, _event} =
        Events.append("job.swept", {:job, chat.id}, %{
          ticket_id: ticket_id,
          job_id: chat.id,
          payload: %{"archived" => true}
        })

      {chat, key}
    end

    test "on a ticket leads to the ticket's Unpack, not to the chat's page", ctx do
      %{project: project, ticket: ticket} = ctx
      {chat, key} = swept_chat!(project, ticket.id)
      take!(ticket, key, :packed, [])

      assert [{"transcript", _href, %{state: :packed, href: href, noun: "ticket"}}] =
               ForgeWeb.WorkScreen.transcript_links(chat, project, nil)

      assert href == page(project, ticket) <> "?details=archive"
    end

    test "of a project chat leads to the chat's own page", ctx do
      %{project: project} = ctx
      {chat, key} = swept_chat!(project, nil)
      archive = archive!(%{id: nil, project_id: project.id}, %{ticket_id: nil, job_id: chat.id})

      Repo.insert!(%Forge.Archiving.Entry{
        key: key,
        archive_id: archive.id,
        state: :packed,
        size: 1
      })

      assert [{"transcript", _href, %{href: href, noun: "chat"}}] =
               ForgeWeb.WorkScreen.transcript_links(chat, project, nil)

      assert href == "/chats/#{chat.id}?details=archive"
    end
  end

  describe "the job page" do
    test "says a job's transcript is packed, and leads to the ticket's Unpack", ctx do
      %{conn: conn, project: project} = ctx
      ticket = closed!(project, :done)
      assert %{"archived" => 1} = Run.run(@now)
      job = Enum.find(Jobs.for_ticket(ticket.id), &(&1.attempt == 9))

      {:ok, view, _html} =
        live(conn, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}")

      assert has_element?(view, "[data-swept]", "removed when the ticket was archived on")
      assert has_element?(view, "[data-swept]", "packed · unpack the ticket to read it")
      assert has_element?(view, ~s([data-swept] a[href$="?details=archive"]))
    end
  end
end
