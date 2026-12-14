defmodule ForgeWeb.ArtifactReadTest do
  @moduledoc """
  A text artifact read where it is named, with Raw beside it (`docs/design/ui.md` § Reading an
  artifact): what `ForgeWeb.ArtifactRead` reads, a row that expands in place (`ForgeWeb.Peek`) and
  one that stays a link, and the version's own page a link in prose opens (`ForgeWeb.ArtifactLive`).
  Not async: the store's directory is application configuration.
  """

  use ForgeWeb.ConnCase, tier: :integration

  # The id of a Docs row's peek (`ForgeWeb.Peek.id/3`), as a selector.
  defp pk(name, version \\ nil), do: "#" <> ForgeWeb.Peek.id("docs-peek", name, version)

  import Phoenix.LiveViewTest
  import Forge.GitFixtures

  alias Forge.{Artifacts, Projects, Storage, Tickets}
  alias ForgeWeb.ArtifactRead

  # One row, whose scope a test moves: what the queue does when it comes to another ticket's item.
  defmodule PeekHost do
    @moduledoc false
    use Phoenix.LiveView

    def mount(_params, %{"where" => where}, socket), do: {:ok, assign(socket, where: where)}

    def handle_info({:where, where}, socket), do: {:noreply, assign(socket, where: where)}

    def render(assigns) do
      ~H"""
      <ForgeWeb.Peek.peek id="row" where={@where} name="plan.md" version={1} kind={:document}>
        plan.md
      </ForgeWeb.Peek.peek>
      """
    end
  end

  setup :register_and_log_in_user

  setup %{user: user} do
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Storage, store) end)

    {:ok, project} =
      Projects.register(
        %{name: "read-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    %{project: project, ticket: ticket, where: ArtifactRead.ticket(project.name, ticket)}
  end

  defp doc!(ticket, name, content) do
    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :document, :system, %{content: content})

    version
  end

  defp blob!(ticket, name, bytes) do
    key = Storage.Key.job(Ecto.UUID.generate(), Path.basename(name))
    {:ok, _info} = Storage.put(key, bytes)

    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :blob, :system, %{blob_uri: Storage.uri(key)})

    version
  end

  defp raw(project, ticket, name, version),
    do:
      "/tickets/#{project.name}/#{ticket.number}/artifacts/#{URI.encode_www_form(name)}/#{version}"

  describe "ArtifactRead.read/3" do
    test "a document is drawn as Docs draws it, and a text file as its text", %{
      ticket: ticket,
      where: where
    } do
      doc!(ticket, "plan.md", "# The plan\n")
      blob!(ticket, "build.log", "compiled\nfailed: scores\n")

      assert {:ok, {:html, html}} = ArtifactRead.read(where, "plan.md", 1)
      assert Phoenix.HTML.safe_to_string(html) =~ "<h1>The plan</h1>"

      assert {:ok, {:text, "compiled\nfailed: scores\n"}} =
               ArtifactRead.read(where, "build.log", 1)
    end

    # A log says what it was doing at the top and why it stopped at the bottom: both, and how
    # much is between them, never the whole of a text larger than a document may be.
    test "a text larger than a document is its two ends and what was cut", %{
      ticket: ticket,
      where: where
    } do
      max = ForgeCore.Document.max_bytes()
      log = "first line\n" <> String.duplicate("noise\n", div(max, 6) + 10) <> "why it stopped\n"
      blob!(ticket, "build.log", log)

      assert {:ok, {:text, text}} = ArtifactRead.read(where, "build.log", 1)
      assert String.starts_with?(text, "first line\n")
      assert String.ends_with?(text, "why it stopped\n")
      assert text =~ "bytes cut, of #{byte_size(log)}"
      assert byte_size(text) < max + 100
    end

    test "says why it draws nothing: not text, a changeset, withdrawn, not there", %{
      project: project,
      ticket: ticket,
      user: user,
      where: where
    } do
      blob!(ticket, "package/app.apk", "PK\x03\x04")

      {:ok, _} =
        Artifacts.record_version(ticket.id, "changeset", :blob, :system, %{blob_uri: "git:abc123"})

      attach!(project, {:ticket, ticket.id}, user, "notes.txt", "a person's notes")

      {:ok, _} =
        Forge.Attachments.withdraw({:ticket, ticket.id}, user, "attachments/notes.txt", 1, "no")

      doc!(ticket, "plan.md", "# P\n")

      assert ArtifactRead.read(where, "package/app.apk", 1) == {:error, :not_text}
      assert ArtifactRead.read(where, "changeset", 1) == {:error, :changeset}
      assert ArtifactRead.read(where, "attachments/notes.txt", 1) == {:error, :withdrawn}
      assert ArtifactRead.read(where, "plan.md", 2) == {:error, :not_found}
      assert ArtifactRead.read(where, "nothing.md", 1) == {:error, :not_found}
    end

    # The name is looked for in the one scope given: a conversation's own document is not the
    # ticket's, nor the ticket's the conversation's.
    test "reads in the scope it is given and no other", %{
      project: project,
      ticket: ticket,
      where: where
    } do
      {:ok, chat} = Forge.Conversations.open(project, "notes")

      {:ok, _} =
        Artifacts.record_version({:job, chat.id}, "n.md", :document, {:job, chat.id}, %{
          content: "# The chat's\n"
        })

      doc!(ticket, "plan.md", "# The ticket's\n")
      in_chat = ArtifactRead.chat(project, chat.id)

      assert {:ok, {:html, html}} = ArtifactRead.read(in_chat, "n.md", 1)
      assert Phoenix.HTML.safe_to_string(html) =~ "<h1>The chat"
      assert ArtifactRead.read(where, "n.md", 1) == {:error, :not_found}
      assert ArtifactRead.read(in_chat, "plan.md", 1) == {:error, :not_found}
    end

    test "readable?/1 is the name and kind's, as the tile is" do
      for {name, kind} <- [
            {"plan", :document},
            {"a.log", :blob},
            {"lib/x.ex", :blob},
            {"t.txt", :blob}
          ],
          do: assert(ArtifactRead.readable?(%{name: name, kind: kind}), name)

      for {name, kind} <- [
            {"a.png", :blob},
            {"a.apk", :blob},
            {"a.zip", :blob},
            {"manifest", :blob},
            {"changeset", :blob},
            {"site", :page}
          ],
          do: refute(ArtifactRead.readable?(%{name: name, kind: kind}), name)
    end
  end

  defp attach!(project, pool, user, original, bytes) do
    path = Path.join(ForgeTest.Case.tmp_dir(), "#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:ok, upload} = Forge.Attachments.stage(project, user, {:file, path}, original)
    File.rm!(path)
    batch = %Forge.Attachments.Batch{uploads: [%{id: upload.id, name: original}]}
    {:ok, %{added: [row]}} = Forge.Attachments.claim(pool, user, batch, :note, :added)
    row
  end

  describe "a row that expands in place" do
    # A text file's row is a control, not a link: a tap opens its version under it, with Raw at
    # the foot and a second tap folding it. Nothing was read before the tap.
    test "a log's row opens its text under it, with Raw, and folds again", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      blob!(ticket, "build.log", "compiled\nfailed: scores\n")
      {:ok, view, _html} = live(conn, "/tickets/#{project.name}/#{ticket.number}?tab=docs")

      refute has_element?(view, ~s(section[id="doc-build.log"] a.work-doc-row))
      head = ~s(#{pk("build.log")} > button.peek-head)
      assert has_element?(view, head <> ~s([aria-expanded="false"]))
      refute has_element?(view, "#{pk("build.log")}-body")

      view |> element(head) |> render_click()

      assert has_element?(view, head <> ~s([aria-expanded="true"]))
      assert view |> element("#{pk("build.log")}-body pre") |> render() =~ "failed: scores"

      assert has_element?(
               view,
               ~s(#{pk("build.log")}-body a[href="#{raw(project, ticket, "build.log", 1)}"]),
               "Raw"
             )

      view |> element(head) |> render_click()
      refute has_element?(view, "#{pk("build.log")}-body")
    end

    # Opened, it stays open while the page is patched under it (a new version arriving), and it
    # is the newer version that is then drawn: the row names it.
    test "an open row follows the row to a newer version", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      blob!(ticket, "build.log", "first run\n")
      {:ok, view, _html} = live(conn, "/tickets/#{project.name}/#{ticket.number}?tab=docs")
      view |> element("#{pk("build.log")} > button") |> render_click()
      assert render(view) =~ "first run"

      blob!(ticket, "build.log", "second run\n")
      send(view.pid, {:ticket_changed, ticket.id})

      assert view |> element("#{pk("build.log")}-body") |> render() =~ "second run"
    end

    # The same name and number under another ticket is another text: an open row that is moved to
    # it (the queue comes to the next item) draws that one, and its Raw is that one's.
    test "an open row moved to another ticket's version of the name reads that ticket's", %{
      conn: conn,
      project: project,
      ticket: a,
      user: user,
      where: where_a
    } do
      {:ok, b} = Tickets.admit(project, %{title: "Another"}, {:user, user.id})
      doc!(a, "plan.md", "# ALPHA\n")
      doc!(b, "plan.md", "# BETA\n")

      {:ok, view, _html} = live_isolated(conn, PeekHost, session: %{"where" => where_a})
      view |> element("#row > button") |> render_click()
      assert has_element?(view, "#row-body h1", "ALPHA")

      send(view.pid, {:where, ArtifactRead.ticket(project.name, b)})

      assert has_element?(view, "#row-body h1", "BETA")
      refute has_element?(view, "#row-body", "ALPHA")
      assert has_element?(view, ~s(#row-body a[href="#{raw(project, b, "plan.md", 1)}"]), "Raw")
    end

    test "a file that is not text stays a link to its bytes", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      blob!(ticket, "package/app.apk", "PK\x03\x04")
      {:ok, view, _html} = live(conn, "/tickets/#{project.name}/#{ticket.number}?tab=docs")

      assert has_element?(
               view,
               ~s(section[id="doc-package/app.apk"] a.work-doc-row[href="#{raw(project, ticket, "package/app.apk", 1)}"])
             )

      refute has_element?(view, ~s(section[id="doc-package/app.apk"] button.peek-head))
    end

    # An earlier version opens where it is too, as that version and not the latest.
    test "an earlier version opens as itself", %{conn: conn, project: project, ticket: ticket} do
      doc!(ticket, "plan.md", "# Plan one\n")
      doc!(ticket, "plan.md", "# Plan two\n")
      {:ok, view, _html} = live(conn, "/tickets/#{project.name}/#{ticket.number}?tab=docs")

      view |> element("#{pk("plan.md", 1)} > button") |> render_click()

      body = view |> element("#{pk("plan.md", 1)}-body") |> render()
      assert body =~ "<h1>Plan one</h1>"
      refute body =~ "Plan two"
      assert body =~ ~s(href="#{raw(project, ticket, "plan.md", 1)}")
    end

    # A withdrawn file's bytes are gone: the body says so and offers no Raw to a 410.
    test "a withdrawn file says so and has no Raw", %{
      conn: conn,
      project: project,
      ticket: ticket,
      user: user
    } do
      attach!(project, {:ticket, ticket.id}, user, "notes.txt", "one")
      attach!(project, {:ticket, ticket.id}, user, "notes.txt", "two")

      {:ok, _} =
        Forge.Attachments.withdraw({:ticket, ticket.id}, user, "attachments/notes.txt", 1, "no")

      {:ok, view, _html} = live(conn, "/tickets/#{project.name}/#{ticket.number}?tab=docs")
      view |> element("#{pk("attachments/notes.txt", 1)} > button") |> render_click()

      body = view |> element("#{pk("attachments/notes.txt", 1)}-body") |> render()
      assert body =~ "withdrawn"
      refute body =~ "Raw"
    end
  end

  describe "a file the archive took" do
    defp taken!(ticket, state) do
      version = blob!(ticket, "build.log", "step one\n")
      {:ok, key} = Storage.key_from_uri(version.blob_uri)
      Forge.ArchivedFixtures.take!(ticket, key, state)
    end

    # Docs does not unfold such a row (`ForgeWeb.ArchiveViews`); the same words are what a reader
    # that does meets: a peek from another page, and the version's own page below.
    test "is read as packed or removed, with the archive's words and no Raw to a 409 or a 410",
         ctx do
      %{ticket: ticket, where: where} = ctx
      taken!(ticket, :packed)

      read = ArtifactRead.read(where, "build.log", 1)
      assert {:error, {:packed, _at}} = read
      assert ArtifactRead.why(read) =~ "was packed when its ticket was archived on 2026-12-01"
      refute ArtifactRead.raw?(read)

      assert ArtifactRead.raw?({:error, :not_found})
      refute ArtifactRead.raw?({:error, :withdrawn})
      refute ArtifactRead.raw?({:error, {:removed, DateTime.utc_now()}})
    end

    test "says so on the version's own page, and a removed file says it is not kept", ctx do
      %{conn: conn, project: project, ticket: ticket} = ctx
      taken!(ticket, :removed)

      {:ok, view, _html} = live(conn, raw(project, ticket, "build.log", 1) <> "/read")

      assert has_element?(view, "#artifact-read", "removed when its ticket was archived")
      assert has_element?(view, "#artifact-read", "not kept")
      refute has_element?(view, "#artifact-raw")
    end
  end

  describe "the version's page" do
    test "draws the version under its name, with Raw in its head", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      doc!(ticket, "plan.md", "# The plan\n")
      doc!(ticket, "plan.md", "# The better plan\n")

      {:ok, view, _html} = live(conn, raw(project, ticket, "plan.md", 1) <> "/read")

      assert has_element?(view, "#artifact-read h1", "The plan")
      refute render(view) =~ "better"
      assert has_element?(view, ~s(#artifact-raw[href="#{raw(project, ticket, "plan.md", 1)}"]))
      assert has_element?(view, "#artifact-read .artifact-read-version", "v1")
    end

    test "a version that is not there, or not a version, is a miss", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      doc!(ticket, "plan.md", "# P\n")

      for version <- ["2", "0", "x"] do
        assert_raise Ecto.NoResultsError, fn ->
          live(
            conn,
            "/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/#{version}/read"
          )
        end
      end

      assert_raise Ecto.NoResultsError, fn ->
        live(conn, "/tickets/#{project.name}/#{ticket.number}/artifacts/other.md/1/read")
      end
    end

    # Guarded as the ticket is: a person outside the project is told nothing, not shown the text.
    test "is not shown outside the project", %{project: project, ticket: ticket} do
      doc!(ticket, "plan.md", "# Secret plan\n")
      stranger = Forge.AccountsFixtures.user_fixture()
      conn = log_in_user(build_conn(), stranger)

      assert_raise Ecto.NoResultsError, fn ->
        live(conn, "/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/1/read")
      end
    end

    # The same guard on the conversation's page: it is the chat's project that is checked.
    test "a conversation's version is not shown outside the project", %{project: project} do
      {:ok, chat} = Forge.Conversations.open(project, "notes")

      {:ok, _} =
        Artifacts.record_version({:job, chat.id}, "n.md", :document, {:job, chat.id}, %{
          content: "# Secret notes\n"
        })

      conn = log_in_user(build_conn(), Forge.AccountsFixtures.user_fixture())

      assert_raise Ecto.NoResultsError, fn ->
        live(conn, "/chats/#{chat.id}/artifacts/n.md/1/read")
      end
    end

    # A withdrawn file's bytes are gone, so its page offers no Raw to a 410 either.
    test "a withdrawn file says so and has no Raw", %{
      conn: conn,
      project: project,
      ticket: ticket,
      user: user
    } do
      attach!(project, {:ticket, ticket.id}, user, "notes.txt", "one")

      {:ok, _} =
        Forge.Attachments.withdraw({:ticket, ticket.id}, user, "attachments/notes.txt", 1, "no")

      {:ok, view, _html} = live(conn, raw(project, ticket, "attachments/notes.txt", 1) <> "/read")

      assert has_element?(view, "#artifact-read", "withdrawn")
      refute has_element?(view, "#artifact-raw")
    end

    test "a conversation's own version is read under the conversation", %{
      conn: conn,
      project: project
    } do
      {:ok, chat} = Forge.Conversations.open(project, "notes")

      {:ok, _} =
        Artifacts.record_version({:job, chat.id}, "n.md", :document, {:job, chat.id}, %{
          content: "# Notes\n"
        })

      {:ok, view, _html} = live(conn, "/chats/#{chat.id}/artifacts/n.md/1/read")

      assert has_element?(view, "#artifact-read h1", "Notes")
      assert has_element?(view, ~s(#artifact-raw[href="/chats/#{chat.id}/artifacts/n.md/1"]))
    end
  end
end
