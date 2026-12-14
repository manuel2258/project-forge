defmodule ForgeWeb.ArchiveViewsTest do
  @moduledoc """
  What a screen says of an archive (`docs/design/storage.md` § Retention and archiving,
  `docs/design/ui.md` § The details): the `storage` fact in its three forms, the sentences of the
  Unpack dialog in the order the refinement fixes, the notice and its button, and a document's
  references to a file the archive took. Pure: the pages that draw them are in
  `ForgeWeb.ArchiveLiveTest`.
  """

  use ForgeTest.Case, tier: :unit

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ForgeWeb.{ArchiveViews, Markdown}

  @mib 1_048_576
  @now ~U[2026-12-13 12:00:00Z]
  @archived_at ~U[2026-12-01 03:00:00Z]
  @none %{count: 0, bytes: 0}

  defp summary(attrs \\ %{}) do
    Map.merge(
      %{
        state: :packed,
        archived_at: @archived_at,
        packed: %{count: 12, bytes: 670 * @mib},
        removed: %{count: 4, bytes: 210 * @mib},
        kept: @none,
        pack_bytes: 3 * @mib,
        restored_bytes: 0,
        unpacked_until: nil,
        unpacked_at: nil,
        unpacked_by: nil,
        generation: 1
      },
      attrs
    )
  end

  defp unpacked do
    summary(%{
      state: :unpacked,
      unpacked_at: ~U[2026-12-12 09:00:00Z],
      unpacked_until: ~U[2027-01-27 09:00:00Z]
    })
  end

  defp notice(summary, opts \\ []) do
    defaults = [
      id: "ticket-archive",
      summary: summary,
      can_unpack: true,
      values: %{"ticket" => "t-1"},
      now: @now
    ]

    render_component(&ArchiveViews.archive_notice/1, Keyword.merge(defaults, opts))
  end

  defp words(html), do: html |> Floki.parse_fragment!() |> Floki.text(sep: " ") |> squash()

  defp squash(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  defp row(archived), do: render_component(&ArchiveViews.row_words/1, archived: archived)

  describe "the storage fact" do
    test "is nothing until the counter has been counted, and never a zero in its place" do
      assert ArchiveViews.storage(nil, nil) == nil
      assert ArchiveViews.storage(nil, summary()) == nil
    end

    test "is the size of the blobs while the ticket is not archived" do
      assert ArchiveViews.storage(670 * @mib, nil) == "670 MB"
      assert ArchiveViews.storage(0, nil) == "0 B"
    end

    test "is archived and what remains once it is, and until when while it is unpacked" do
      assert ArchiveViews.storage(3_250_000, summary()) == "archived · 3.1 MB"

      assert ArchiveViews.storage(248 * @mib, unpacked()) ==
               "archived · unpacked until 27 Jan · 248 MB"
    end
  end

  describe "what an unpack says" do
    test "four sentences, in the order of the refinement" do
      assert ArchiveViews.unpack_facts(summary(), :ticket, @now) == [
               "Unpacking puts 670 MB back on the disk.",
               "It is readable by the ticket's pages, its jobs and the API until 20 Dec.",
               "Then it is removed again and the pack stays.",
               "The 4 removed files do not come back."
             ]
    end

    test "the date is seven days on, from now" do
      later = ~U[2026-12-28 12:00:00Z]
      [_size, readable | _rest] = ArchiveViews.unpack_facts(summary(), :ticket, later)
      assert readable =~ "until 4 Jan."
    end

    test "a chat has no API, so it is not said to be readable by it" do
      [_size, readable | _rest] = ArchiveViews.unpack_facts(summary(), :chat, @now)
      assert readable =~ "the conversation's pages and its jobs"
      refute readable =~ "API"
    end

    test "says plainly when nothing was packed or nothing removed" do
      nothing = summary(%{packed: @none, removed: @none})
      [size, _readable, _then, none] = ArchiveViews.unpack_facts(nothing, :ticket, @now)

      assert size == "No file was packed, so nothing goes back on the disk."
      assert none == "No file was removed when it was archived, so none is missing."

      one = summary(%{removed: %{count: 1, bytes: 5}})
      [_size, _readable, _then, last] = ArchiveViews.unpack_facts(one, :ticket, @now)
      assert last == "The 1 removed file does not come back."
    end

    test "a restore and a jump say it with the same facts" do
      sentence = ArchiveViews.restore_sentence("Restore this ticket?", summary(), @now)

      assert sentence =~
               "Restore this ticket? It was archived on 1 Dec 2026, so this unpacks it first."

      for fact <- ArchiveViews.unpack_facts(summary(), :ticket, @now),
          do: assert(sentence =~ fact)
    end
  end

  describe "what the archive did" do
    test "one sentence for each kind it did, and none for the kinds it did not" do
      assert ArchiveViews.did(summary()) == [
               "12 files packed, 670 MB → 3 MB",
               "4 files removed, 210 MB"
             ]

      kept = summary(%{removed: @none, kept: %{count: 1, bytes: 2 * @mib}})

      assert ArchiveViews.did(kept) == ["12 files packed, 670 MB → 3 MB", "1 file kept, 2 MB"]
    end
  end

  describe "the notice" do
    test "says when, and what was packed and removed, and offers Unpack…" do
      html = notice(summary())
      said = words(html)

      assert said =~ "Archived on 1 Dec 2026"
      assert said =~ "12 files packed, 670 MB → 3 MB."
      assert said =~ "4 files removed, 210 MB."
      assert html =~ ~s(id="ticket-archive-unpack")
      assert said =~ "Unpack…"
      refute said =~ "Unpack again"
      refute said =~ "unpacked until"
    end

    test "the button opens the dialog and does nothing else" do
      {:ok, doc} = Floki.parse_document(notice(summary()))
      [button] = Floki.find(doc, "#ticket-archive-unpack")
      click = button |> Floki.attribute("phx-click") |> hd()

      assert click =~ "forge:dialog-open"
      assert click =~ "#ticket-archive-dialog"
      refute click =~ "push"
    end

    test "after an unpack says until when and by whom, and offers Unpack again…" do
      said = unpacked() |> notice(by: "ada@example.com") |> words()

      assert said =~ "Archived on 1 Dec 2026, unpacked until 27 Jan"
      assert said =~ "Unpacked 12 Dec 2026 by ada@example.com."
      assert said =~ "Unpack again…"
    end

    test "draws no button, and no dialog, where the viewer may not restore the ticket" do
      html = notice(summary(), can_unpack: false)

      assert words(html) =~ "Archived on 1 Dec 2026"
      refute html =~ "ticket-archive-unpack"
      refute html =~ "<dialog"
    end

    test "draws a refusal of its own event in place, in the server's words, and no other's" do
      refusal = %{at: "unpack", text: "Failed: you may not do that on this project"}
      html = notice(summary(), refusal: refusal)
      assert html =~ ~s(id="ticket-archive-refusal")
      assert html =~ "you may not do that on this project"

      other = notice(summary(), refusal: %{at: "repin", text: "nope"})
      refute other =~ "ticket-archive-refusal"
    end
  end

  describe "the dialog" do
    test "is forge's own, a modal the page's hook opens, and never the browser's" do
      html = notice(summary())

      assert html =~ "<dialog"
      assert html =~ ~s(id="ticket-archive-dialog")
      assert html =~ ~s(aria-labelledby="ticket-archive-dialog-title")
      assert html =~ "phx-hook="
      # LiveView must not close it on a patch: the server never renders `open`.
      assert html =~ "ignore_attrs"
      refute html =~ "data-confirm"
      refute html =~ "confirm("
    end

    test "says its four sentences in order, then Keep it packed and Unpack" do
      {:ok, doc} = Floki.parse_document(notice(summary()))

      title = doc |> Floki.find("#ticket-archive-dialog-title") |> Floki.text()
      assert title == "Unpack this ticket?"

      paragraphs = Floki.find(doc, "#ticket-archive-dialog .ui-dialog-body p")
      facts = ArchiveViews.unpack_facts(summary(), :ticket, @now)
      assert Enum.map(paragraphs, &Floki.text/1) == facts

      assert doc |> Floki.find("#ticket-archive-dialog-keep") |> Floki.text() =~ "Keep it packed"
      assert doc |> Floki.find("#ticket-archive-dialog-go") |> Floki.text() =~ "Unpack"
    end

    test "Keep it packed only closes it; Unpack sends the event and its values, then closes it" do
      {:ok, doc} = Floki.parse_document(notice(summary()))

      [keep] = Floki.find(doc, "#ticket-archive-dialog-keep")
      keep_click = keep |> Floki.attribute("phx-click") |> hd()
      assert keep_click =~ "forge:dialog-close"
      refute keep_click =~ "push"

      [go] = Floki.find(doc, "#ticket-archive-dialog-go")
      go_click = go |> Floki.attribute("phx-click") |> hd()
      assert go_click =~ ~s("push")
      assert go_click =~ ~s("event":"unpack")
      assert go_click =~ "t-1"
      assert go_click =~ "forge:dialog-close"
    end

    test "titles an unpacked one Unpack again?" do
      {:ok, doc} = Floki.parse_document(notice(unpacked()))
      assert doc |> Floki.find("#ticket-archive-dialog-title") |> Floki.text() == "Unpack again?"
    end

    test "a chat's is about the chat, and sends its own event" do
      html = notice(summary(), id: "chat-archive", subject: :chat, event: "unpack", values: %{})
      {:ok, doc} = Floki.parse_document(html)

      title = doc |> Floki.find("#chat-archive-dialog-title") |> Floki.text()
      assert title == "Unpack this chat?"
      assert html =~ "the conversation&#39;s pages and its jobs"
    end
  end

  describe "a file's row" do
    test "packed says so and leads to the notice that has the button" do
      href = "/tickets/p/1?tab=docs&details=archive"
      html = row(%{state: :packed, at: @archived_at, href: href, noun: "ticket"})

      assert words(html) =~ "packed · unpack the ticket to read it"
      assert html =~ ~s(href="/tickets/p/1?tab=docs&amp;details=archive")
    end

    test "removed says when, and is no link" do
      html = row(%{state: :removed, at: @archived_at, href: "/x", noun: "ticket"})

      assert words(html) =~ "removed when the ticket was archived on 1 Dec 2026"
      refute html =~ "href"
    end

    test "a chat's rows say the chat" do
      html = row(%{state: :removed, at: @archived_at, href: "/x", noun: "chat"})
      assert words(html) =~ "removed when the chat was archived on 1 Dec 2026"
    end
  end

  describe "a key from an address" do
    test "is the store key of a stored blob, and nothing for a document, a commit or a bad key" do
      assert ArchiveViews.key_of(%{blob_uri: "store:job/abc/log.txt"}) == "job/abc/log.txt"
      assert ArchiveViews.key_of(%{blob_uri: nil}) == nil
      assert ArchiveViews.key_of(%{blob_uri: "git:" <> String.duplicate("a", 40)}) == nil
      assert ArchiveViews.key_of(%{blob_uri: "store:../etc/passwd"}) == nil
      assert ArchiveViews.key_of(%{content: "# Plan"}) == nil
    end
  end

  describe "a document that names a file the archive took" do
    defp found(attrs) do
      Map.merge(
        %{
          where: {:ticket, "p", 1},
          name: "shot.png",
          version: 1,
          raster?: true,
          withdrawn?: false,
          archived: nil
        },
        attrs
      )
    end

    defp resolved(name, attrs), do: %{name => {:ok, found(Map.put(attrs, :name, name))}}

    defp drawn(markdown, resolved),
      do: markdown |> Markdown.to_html(resolved) |> Phoenix.HTML.safe_to_string()

    test "a removed image is the words, where the image was, and never an <img>" do
      resolved = resolved("shot.png", %{archived: {:removed, @archived_at}})
      out = drawn("![the queue](shot.png)", resolved)

      refute out =~ "<img"
      assert out =~ ~s(<span class="ref-note">the queue — <code>shot.png</code>)
      assert out =~ "removed when the ticket was archived on 1 Dec 2026"
    end

    test "a packed file named as an image says it is packed" do
      archived = %{raster?: false, archived: {:packed, @archived_at}}
      out = drawn("![](a.svg)", resolved("a.svg", archived))

      refute out =~ "<img"
      assert out =~ "packed · unpack the ticket to read it"
    end

    test "a link to one keeps its words and loses its address, with the note after" do
      archived = %{raster?: false, archived: {:removed, @archived_at}}
      out = drawn("Get [the build](out.zip) now", resolved("out.zip", archived))

      refute out =~ "href"
      assert out =~ "the build"

      note = "(removed when the ticket was archived on 1 Dec 2026)"
      assert out =~ ~s(<span class="ref-note"> #{note}</span>)

      assert out =~ "now"
    end

    test "a file in a chat is said to be the chat's" do
      archived = %{where: {:chat, "c-1"}, archived: {:removed, @archived_at}}
      out = drawn("![](s.png)", resolved("s.png", archived))
      assert out =~ "removed when the chat was archived"
    end

    test "a file that was not touched is an image as ever" do
      assert drawn("![](shot.png)", resolved("shot.png", %{})) =~ "<img"
    end
  end

  describe "what a refused unpack says where it was pressed" do
    alias ForgeWeb.Operator.Actions

    test "each refusal is a sentence a person can act on, never the reason's name" do
      for reason <- [:unpack_forbidden, :not_archived, :packed, :not_a_project_chat] do
        words = Actions.describe(reason)
        assert is_binary(words)
        refute words =~ "_"
      end

      assert Actions.describe(:not_archived) =~ "nothing to unpack"
      assert Actions.describe(:not_a_project_chat) =~ "unpacked with its ticket"
      assert Actions.describe({:unreadable_pack, :enoent}) =~ "files stay packed"
    end
  end
end
