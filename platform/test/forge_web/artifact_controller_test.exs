defmodule ForgeWeb.ArtifactControllerTest do
  @moduledoc """
  The bytes behind every artifact name in the product.

  `docs/design/ui.md` § Addressable artifact versions. What is tested here is what the links on
  the ticket and job pages depend on: an exact version, never "latest" standing in for one; a
  changeset going to the ticket's Changes because a commit is not a file; and a `file://` row — the
  milestone 1 form, still on old rows — confined to the platform's own data directory.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.GitFixtures

  alias Forge.{Artifacts, Projects, Storage, Tickets}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "art-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo()
        },
        user
      )

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    %{project: project, data_dir: data_dir}
  end

  defp admitted(project, user) do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    ticket
  end

  defp write(ticket, name, content, user) do
    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :document, {:user, user.id}, %{content: content})

    version
  end

  defp write_blob(ticket, name, uri, user) do
    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :blob, {:user, user.id}, %{blob_uri: uri})

    version
  end

  test "requires a logged-in operator", %{project: project, user: user} do
    ticket = admitted(project, user)

    conn = get(build_conn(), ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/ticket/1")

    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "serves a document as plain text, front matter and all", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)
    write(ticket, "plan.md", "---\noutcome: done\n---\n# Plan\n\nDo the thing.\n", user)

    conn = get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/1")

    assert response(conn, 200) == "---\noutcome: done\n---\n# Plan\n\nDo the thing.\n"
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]

    # Agents wrote this, so it must never be served as something a browser will lay out.
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~s(filename="plan-v1.md")
  end

  test "an exact version is served, not whatever is latest", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)
    write(ticket, "plan.md", "# first\n", user)
    write(ticket, "plan.md", "# second\n", user)

    assert get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/1")
           |> response(200) == "# first\n"

    assert get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/2")
           |> response(200) == "# second\n"

    # There is no versionless form: it would have to mean "latest", and the product never
    # resolves that for you. See docs/design/ui.md § Addressable artifact versions.
    assert get(conn, "/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md").status == 404
  end

  test "a blob comes out of the store", %{conn: conn, project: project, user: user} do
    ticket = admitted(project, user)
    key = "job/#{Ecto.UUID.generate()}/transcript-1.jsonl"
    {:ok, _info} = Storage.put(key, ~s({"type":"result"}\n))

    write_blob(ticket, "transcript-planning-1.jsonl", Storage.uri(key), user)

    conn =
      get(
        conn,
        ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/transcript-planning-1.jsonl/1"
      )

    assert response(conn, 200) == ~s({"type":"result"}\n)
  end

  # `docs/design/storage.md` § Retention and archiving: a file the archive took is neither missing
  # nor a fault. The address answers 409 or 410 in words, plain text, under the policy every
  # response here carries; a file that is merely not in the store is still a 404.
  describe "a file the archive took" do
    setup %{project: project, user: user} do
      ticket = admitted(project, user)
      key = "job/#{Ecto.UUID.generate()}/transcript-1.jsonl"
      {:ok, _info} = Storage.put(key, ~s({"type":"result"}\n))
      write_blob(ticket, "transcript-planning-1.jsonl", Storage.uri(key), user)

      address =
        ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/transcript-planning-1.jsonl/1"

      %{ticket: ticket, key: key, address: address}
    end

    test "packed is a 409 that says when and what to do, and sends none of it", ctx do
      Forge.ArchivedFixtures.take!(ctx.ticket, ctx.key, :packed)
      conn = get(ctx.conn, ctx.address)

      assert response(conn, 409) =~ "packed when its ticket was archived on 2026-12-01"
      assert response(conn, 409) =~ "Unpack the ticket"
      refute response(conn, 409) =~ "result"
      refute response(conn, 409) =~ ctx.key
      assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "removed is a 410 that says it is not kept, and offers no unpack", ctx do
      Forge.ArchivedFixtures.take!(ctx.ticket, ctx.key, :removed)
      conn = get(ctx.conn, ctx.address)

      assert response(conn, 410) =~ "removed when its ticket was archived on 2026-12-01"
      assert response(conn, 410) =~ "not kept"
      refute response(conn, 410) =~ "Unpack"
    end

    test "a file that is only missing from the store is still a 404", ctx do
      :ok = Storage.delete(ctx.key)
      assert get(ctx.conn, ctx.address).status == 404
    end
  end

  # `docs/design/ui.md` § Addressable artifact versions: anything that is not small text is a
  # download, never laid out — and a group's file is addressed by its name, slash and all.
  describe "a blob that is not text" do
    test "is an attachment, bytes as they are", %{conn: conn, project: project, user: user} do
      ticket = admitted(project, user)
      key = "job/#{Ecto.UUID.generate()}/out-a/1"
      png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 1>>
      {:ok, _info} = Storage.put(key, png)
      write_blob(ticket, "shots/home.svg", Storage.uri(key), user)

      # The form every page links with: `~p` encodes the slash inside the one segment.
      name = "shots/home.svg"
      path = ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/#{name}/1"
      assert path =~ "/artifacts/shots%2Fhome.svg/1"
      conn = get(conn, path)

      assert response(conn, 200) == png
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

      assert [~s(attachment; filename="home-v1.svg")] =
               get_resp_header(conn, "content-disposition")

      assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    end

    test "larger than a document is streamed from a file, text or not", %{
      conn: conn,
      project: project,
      user: user
    } do
      ticket = admitted(project, user)
      key = "job/#{Ecto.UUID.generate()}/out-a/1"
      big = String.duplicate("a", ForgeCore.Document.max_bytes() + 1)
      {:ok, _info} = Storage.put(key, big)
      write_blob(ticket, "pkg", Storage.uri(key), user)

      conn = get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/pkg/1")

      assert response(conn, 200) == big
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
      assert [~s(attachment; filename="pkg-v1")] = get_resp_header(conn, "content-disposition")
      assert Path.wildcard(Path.join(Forge.TempFile.dir(), "forge-download-*")) == []
    end

    # `docs/design/ui.md` § Artifact types: an Android app keeps its own type, which a phone's
    # browser hands to the package installer — still an attachment, never laid out, whether it
    # is read into memory or streamed from a file.
    test "an Android app is served as one, small or large", %{
      conn: conn,
      project: project,
      user: user
    } do
      ticket = admitted(project, user)
      small = <<"PK", 3, 4, 0, 0>>
      large = small <> :binary.copy(<<0>>, ForgeCore.Document.max_bytes())

      for {name, bytes} <- [{"package/app.apk", small}, {"package/big.apk", large}] do
        key = "job/#{Ecto.UUID.generate()}/out-a/#{Path.basename(name)}"
        {:ok, _info} = Storage.put(key, bytes)
        write_blob(ticket, name, Storage.uri(key), user)

        conn = get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/#{name}/1")

        assert response(conn, 200) == bytes

        assert get_resp_header(conn, "content-type") == [
                 "application/vnd.android.package-archive"
               ]

        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

        assert [~s(attachment; filename="#{Path.rootname(Path.basename(name))}-v1.apk")] ==
                 get_resp_header(conn, "content-disposition")
      end
    end
  end

  # `docs/design/ui.md` § Addressable artifact versions: a raster image opens in the browser, by
  # its name, whatever its bytes; an SVG, which can carry script, is still a download.
  describe "a raster image" do
    defp blob(ticket, name, bytes, user) do
      key = "job/#{Ecto.UUID.generate()}/out-a/#{String.downcase(Path.basename(name))}"
      {:ok, _info} = Storage.put(key, bytes)
      write_blob(ticket, name, Storage.uri(key), user)
    end

    defp fetch(conn, project, ticket, name),
      do: get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/#{name}/1")

    test "is served inline with its own type, and its versioned filename", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = admitted(project, user)
      png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 1>>

      for {name, type} <- [
            {"a.png", "image/png"},
            {"a.JPG", "image/jpeg"},
            {"a.jpeg", "image/jpeg"},
            {"a.gif", "image/gif"},
            {"a.webp", "image/webp"},
            {"shots/a.avif", "image/avif"}
          ] do
        blob(ticket, name, png, user)
        conn = fetch(conn, project, ticket, name)

        assert response(conn, 200) == png
        assert get_resp_header(conn, "content-type") == [type]
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
        assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
        assert [~s(inline; filename=") <> _] = get_resp_header(conn, "content-disposition")
      end

      conn = fetch(conn, project, ticket, "a.png")
      assert get_resp_header(conn, "content-disposition") == [~s(inline; filename="a-v1.png")]
    end

    # The decision is made on the name before the bytes are read, so what is drawn as an image
    # and what is served as one cannot disagree.
    test "is an image whatever its bytes are, text and large included", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = admitted(project, user)
      html = "<html><script>alert(1)</script></html>"
      big = String.duplicate("a", ForgeCore.Document.max_bytes() + 1)
      blob(ticket, "page.png", html, user)
      blob(ticket, "big.png", big, user)

      conn1 = fetch(conn, project, ticket, "page.png")
      assert response(conn1, 200) == html
      assert get_resp_header(conn1, "content-type") == ["image/png"]
      assert get_resp_header(conn1, "x-content-type-options") == ["nosniff"]

      conn2 = fetch(conn, project, ticket, "big.png")
      assert response(conn2, 200) == big
      assert get_resp_header(conn2, "content-type") == ["image/png"]
      assert get_resp_header(conn2, "content-disposition") == [~s(inline; filename="big-v1.png")]
      assert Path.wildcard(Path.join(Forge.TempFile.dir(), "forge-download-*")) == []
    end

    # An SVG is not an image to this route: it can carry script, so it is a download whatever it
    # holds — the same bytes as a `.png`, and markup that is plain text alike.
    test "an SVG is a download, text included, and never an image", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = admitted(project, user)
      blob(ticket, "a.svg", "<svg onload=alert(1)/>", user)
      blob(ticket, "b.svg", <<137, 80, 78, 71, 0, 1, 2>>, user)

      conn1 = fetch(conn, project, ticket, "b.svg")
      assert get_resp_header(conn1, "content-type") == ["application/octet-stream"]
      assert [~s(attachment; ) <> _] = get_resp_header(conn1, "content-disposition")

      conn2 = fetch(conn, project, ticket, "a.svg")
      assert response(conn2, 200) == "<svg onload=alert(1)/>"
      assert get_resp_header(conn2, "content-type") == ["application/octet-stream"]
      assert [~s(attachment; ) <> _] = get_resp_header(conn2, "content-disposition")
      assert get_resp_header(conn2, "x-content-type-options") == ["nosniff"]

      # A document with the name is text, as every document is.
      write(ticket, "notes.svg", "# words\n", user)
      conn3 = fetch(conn, project, ticket, "notes.svg")
      assert get_resp_header(conn3, "content-type") == ["text/plain; charset=utf-8"]
    end

    test "a document with such a name is text, and the changeset is not an image", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = admitted(project, user)
      write(ticket, "notes.png", "# not a picture\n", user)

      conn1 = fetch(conn, project, ticket, "notes.png")
      assert response(conn1, 200) == "# not a picture\n"
      assert get_resp_header(conn1, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(conn1, "content-security-policy") == ["default-src 'none'; sandbox"]
    end

    test "every response a version has carries the policy, a conversation's included", ctx do
      %{conn: conn, project: project, user: user} = ctx
      ticket = admitted(project, user)
      write(ticket, "plan.md", "# plan\n", user)
      {:ok, chat} = Forge.Conversations.open(project, "notes")

      {:ok, _} =
        Artifacts.record_version({:job, chat.id}, "n.md", :document, {:job, chat.id}, %{
          content: "x"
        })

      for path <- [
            ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/1",
            ~p"/chats/#{chat.id}/artifacts/n.md/1"
          ] do
        conn = get(conn, path)
        assert conn.status == 200
        assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
      end
    end
  end

  test "a changeset is a commit, so it goes to the ticket's Changes instead", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)

    write_blob(ticket, "changeset", "git:" <> String.duplicate("a", 40), user)

    conn = get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/changeset/1")

    assert redirected_to(conn) == ~p"/tickets/#{project.name}/#{ticket.number}?tab=changes"
  end

  test "a milestone 1 file:// row is served from inside the data directory", %{
    conn: conn,
    project: project,
    user: user,
    data_dir: data_dir
  } do
    ticket = admitted(project, user)
    path = Path.join(data_dir, "old-transcript.jsonl")
    File.write!(path, "from before the store existed\n")

    write_blob(ticket, "transcript-old.jsonl", "file://" <> path, user)

    conn =
      get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/transcript-old.jsonl/1")

    assert response(conn, 200) == "from before the store existed\n"
  end

  test "a file:// row pointing outside the data directory is refused", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)
    outside = Path.join(tmp_dir("elsewhere"), "secrets.env")
    File.write!(outside, "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-nope\n")

    write_blob(ticket, "sneaky.txt", "file://" <> outside, user)

    conn = get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/sneaky.txt/1")

    assert conn.status == 404
    refute conn.resp_body =~ "sk-ant-nope"
  end

  test "a crafted artifact name cannot shape the Content-Disposition header", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)
    write(ticket, ~s(plan";filename="evil.html), "# crafted\n", user)

    conn =
      get(
        conn,
        "/tickets/#{project.name}/#{ticket.number}/artifacts/" <>
          URI.encode(~s(plan";filename="evil.html), &URI.char_unreserved?/1) <> "/1"
      )

    assert [disposition] = get_resp_header(conn, "content-disposition")
    refute disposition =~ "evil.html"
    refute disposition =~ ~s(";filename=)
  end

  test "an artifact name with a newline does not take the route down", %{
    conn: conn,
    project: project,
    user: user
  } do
    ticket = admitted(project, user)
    write(ticket, "plan\nX-Injected: 1", "# crafted\n", user)

    conn =
      get(
        conn,
        "/tickets/#{project.name}/#{ticket.number}/artifacts/" <>
          URI.encode("plan\nX-Injected: 1", &URI.char_unreserved?/1) <> "/1"
      )

    assert conn.status == 200
    assert get_resp_header(conn, "x-injected") == []
  end

  test "an unknown artifact or version is a 404", %{conn: conn, project: project, user: user} do
    ticket = admitted(project, user)
    write(ticket, "plan.md", "# only one\n", user)

    assert get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/ghost.md/1").status ==
             404

    assert get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/9").status ==
             404

    assert get(conn, ~p"/tickets/#{project.name}/#{ticket.number}/artifacts/plan.md/nope").status ==
             404
  end

  # A conversation's own artifacts had no address at all: the route is under a ticket and the
  # controller resolved names within a ticket only, so the chat page listed them by bare name.
  # `docs/design/ui.md` § Addressable artifact versions.
  describe "a conversation's own artifacts" do
    setup %{project: project} do
      {:ok, chat} = Forge.Conversations.open(project, "write it down")
      %{chat: chat}
    end

    defp chat_write(chat, name, content) do
      {:ok, version} =
        Artifacts.record_version({:job, chat.id}, name, :document, {:job, chat.id}, %{
          content: content
        })

      version
    end

    test "an exact version is served from the conversation's address", %{
      conn: conn,
      chat: chat
    } do
      chat_write(chat, "notes.md", "# first\n")
      chat_write(chat, "notes.md", "# second\n")

      conn1 = get(conn, ~p"/chats/#{chat.id}/artifacts/notes.md/1")
      assert response(conn1, 200) == "# first\n"
      assert get_resp_header(conn1, "x-content-type-options") == ["nosniff"]
      assert [disposition] = get_resp_header(conn1, "content-disposition")
      assert disposition =~ ~s(filename="notes-v1.md")

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/notes.md/2") |> response(200) ==
               "# second\n"

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/notes.md/3").status == 404
    end

    # The address names its scope, and nothing else answers to it: a ticket's `plan.md` is not
    # a conversation's, and another conversation's is not this one's.
    test "a name is resolved in the conversation's scope and no other", %{
      conn: conn,
      project: project,
      user: user,
      chat: chat
    } do
      ticket = admitted(project, user)
      write(ticket, "plan.md", "# the ticket's\n", user)
      {:ok, other} = Forge.Conversations.open(project, "another")
      chat_write(other, "plan.md", "# the other conversation's\n")

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/plan.md/1").status == 404

      assert get(conn, ~p"/chats/#{other.id}/artifacts/plan.md/1") |> response(200) ==
               "# the other conversation's\n"
    end

    # A workflow job has artifacts of its own scope too — its proposals — and its id is a job's id
    # like a conversation's. `Conversations.get!/1` refusing a job that is not a chat is the only
    # thing making this address a conversation's; without it, any job's proposals were served
    # here to anyone who could see the project, under an address that says "chat".
    test "a workflow job's id is not a conversation's address, even for a member", %{
      conn: conn,
      project: project,
      user: user
    } do
      ticket = admitted(project, user)
      [job] = Forge.Jobs.for_ticket(ticket.id)

      {:ok, _proposal} =
        Artifacts.record_version(
          {:job, job.id},
          "proposal-later.md",
          :document,
          {:job, job.id},
          %{
            content: "# Later\n"
          }
        )

      assert_error_sent 404, fn ->
        get(conn, ~p"/chats/#{job.id}/artifacts/proposal-later.md/1")
      end
    end

    # `docs/design/storage.md` § Retention and archiving: the line a swept conversation draws links its
    # transcripts, and none was recorded until a process's ending did.
    test "a process's transcript is recorded as a version when it ends, one a process", %{
      conn: conn,
      chat: chat
    } do
      for text <- ["first\n", "second\n"] do
        key = "job/#{chat.id}/transcript-#{System.unique_integer([:positive])}.jsonl"
        {:ok, _info} = Storage.put(key, text)

        {:ok, _chat} =
          Forge.Conversations.ended(chat, nil, "idle", result: %{"transcript" => key})
      end

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/transcript-chat.jsonl/1") |> response(200) ==
               "first\n"

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/transcript-chat.jsonl/2") |> response(200) ==
               "second\n"
    end

    test "a transcript key that is not the conversation's own is not recorded", %{
      conn: conn,
      chat: chat
    } do
      key = "job/#{Ecto.UUID.generate()}/transcript-1.jsonl"
      {:ok, _info} = Storage.put(key, "somebody else's\n")
      {:ok, _chat} = Forge.Conversations.ended(chat, nil, "idle", result: %{"transcript" => key})

      assert get(conn, ~p"/chats/#{chat.id}/artifacts/transcript-chat.jsonl/1").status == 404
    end

    test "a transcript is not served to a stranger", %{chat: chat} do
      key = "job/#{chat.id}/transcript-9.jsonl"
      {:ok, _info} = Storage.put(key, "mine\n")
      {:ok, _chat} = Forge.Conversations.ended(chat, nil, "idle", result: %{"transcript" => key})

      stranger = Forge.AccountsFixtures.user_fixture()

      assert_error_sent 404, fn ->
        build_conn()
        |> log_in_user(stranger)
        |> get(~p"/chats/#{chat.id}/artifacts/transcript-chat.jsonl/1")
      end
    end

    test "requires a logged-in operator", %{chat: chat} do
      conn = get(build_conn(), ~p"/chats/#{chat.id}/artifacts/notes.md/1")

      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  # `docs/design/attachments.md` § Withdrawing: a person's file whose bytes were deleted answers 410,
  # saying by whom and when, from both doors, ahead of the store.
  describe "a person's file" do
    setup %{project: project, user: user} do
      %{ticket: admitted(project, user)}
    end

    defp attach!(project, pool, user, original, bytes) do
      path =
        Path.join(
          ForgeTest.Case.tmp_dir(),
          "#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      File.write!(path, bytes)
      {:ok, upload} = Forge.Attachments.stage(project, user, {:file, path}, original)
      File.rm!(path)
      batch = %Forge.Attachments.Batch{uploads: [%{id: upload.id, name: original}]}
      {:ok, %{added: [row]}} = Forge.Attachments.claim(pool, user, batch, :note, :added)
      row
    end

    test "is served as any blob is, and a withdrawn version answers 410 with who and when",
         %{conn: conn, project: project, user: user, ticket: ticket} do
      pool = {:ticket, ticket.id}
      attach!(project, pool, user, "shot.png", "one")
      attach!(project, pool, user, "shot.png", "two")

      address =
        &"/tickets/#{project.name}/#{ticket.number}/artifacts/attachments%2Fshot.png/#{&1}"

      assert get(conn, address.(1)) |> response(200) == "one"

      {:ok, _} =
        Forge.Attachments.withdraw(pool, user, "attachments/shot.png", 1, "wrong picture")

      gone = get(conn, address.(1))
      assert response(gone, 410) =~ "withdrawn by #{user.email}"
      assert response(gone, 410) =~ "wrong picture"
      assert get_resp_header(gone, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(gone, "content-security-policy") == ["default-src 'none'; sandbox"]
      refute get_resp_header(gone, "content-disposition") != []
      # The other version is as it was.
      assert get(conn, address.(2)) |> response(200) == "two"
    end

    test "a project chat's is gone the same way at the chat's address",
         %{conn: conn, project: project, user: user} do
      {:ok, chat} = Forge.Conversations.open(project, "look")
      pool = {:job, chat.id}
      attach!(project, pool, user, "shot.png", "pixels")
      address = "/chats/#{chat.id}/artifacts/attachments%2Fshot.png/1"

      assert get(conn, address) |> response(200) == "pixels"
      {:ok, _} = Forge.Attachments.withdraw(pool, user, "attachments/shot.png", :all, nil)
      assert get(conn, address) |> response(410) =~ "withdrawn by #{user.email}"
    end

    test "the API's door answers in its own error shape", %{
      project: project,
      user: user,
      ticket: ticket
    } do
      pool = {:ticket, ticket.id}
      row = attach!(project, pool, user, "shot.png", "one")
      {:ok, _} = Forge.Attachments.withdraw(pool, user, "attachments/shot.png", :all, "oops")
      version = Forge.Repo.get!(Forge.Artifacts.Version, row.artifact_version_id)

      conn =
        build_conn()
        |> Phoenix.Controller.put_format("json")
        |> ForgeWeb.ArtifactBytes.send_version("attachments/shot.png", version)

      assert %{"error" => %{"reason" => "withdrawn", "detail" => detail, "withdrawn_by" => by}} =
               json_response(conn, 410)

      assert detail =~ "oops"
      assert by == user.email
    end
  end
end
