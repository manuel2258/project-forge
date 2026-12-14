defmodule Forge.Look.Setups.Archive do
  @moduledoc """
  What the screens say of an archived ticket and chat (ticket 114, `docs/design/storage.md` §
  Retention and archiving, `docs/design/ui.md` § The details): a done ticket the archive took (12
  files packed, 4 removed, a transcript and a page packed, a build removed, a document left alone),
  one whose archive is unpacked until a date, a cancelled one that is packed (its Restore asks), a
  ticket nobody archived, and a project chat the archive took. Rows made directly, as
  `Forge.ArchivedFixtures` makes them; the bytes are made-up text, never a secret. Users: `member`
  (a project admin). Paths: `ticket` (the details open at the notice), `docs` (Docs, details
  open), `closed` (the same ticket with its details shut), `unpacked`, `cancelled`, `plain`,
  `chat` and `page` (the packed page's screen).
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ArchivedFixtures, only: [archived_at: 0, take!: 4]
  import Forge.ForgeFixtures
  import ForgeWeb.PageDoorFixtures

  alias Forge.Archiving.Archive
  alias Forge.{Artifacts, Repo, Storage}

  @mib 1_048_576

  @impl true
  def build do
    member = user_fixture()
    project = project_fixture(%{name: Forge.Look.Setups.name("look-archive")}) |> join!(member)

    packed = done!(project, "Persist the high score table", :done)
    archive!(packed, 248 * @mib)
    document!(packed)
    take!(packed, blob!(packed, "transcript-refining-1.jsonl", "a line\n"), :packed, [])
    take!(packed, blob!(packed, "screenshot-of-the-title-screen.png", "png"), :removed, [])
    take!(packed, blob!(packed, "build.zip", "zip"), :removed, [])
    {_page, version} = published!({:ticket, packed.id}, "form", %{"index.html" => "<p>hi</p>"})
    take!(packed, key_of(version.files["index.html"]), :packed, [])

    unpacked = done!(project, "Show the scores on the title screen", :done)
    archive = archive!(unpacked, 248 * @mib)
    take!(unpacked, blob!(unpacked, "transcript-refining-1.jsonl", "a line\n"), :packed, [])
    take!(unpacked, blob!(unpacked, "build.zip", "zip"), :removed, [])

    archive
    |> Ecto.Changeset.change(
      state: :unpacked,
      unpacked_at: DateTime.add(archived_at(), 10 * 86_400),
      unpacked_until: DateTime.add(archived_at(), 57 * 86_400),
      unpacked_by: %{"kind" => "user", "id" => member.id}
    )
    |> Repo.update!()

    cancelled = done!(project, "Try a second board", :cancelled)
    archive!(cancelled, 36 * @mib)

    plain = ticket_fixture(%{project: project, title: "Keep the best score per player"})
    set_bytes!(plain, 14 * @mib)

    chat = chat_fixture(%{project: project, status: :finished})

    Repo.insert!(%Archive{
      job_id: chat.id,
      project_id: project.id,
      archived_at: archived_at(),
      state: :packed,
      settled: true,
      packed_count: 1,
      packed_bytes: 3 * @mib,
      pack_bytes: 400_000
    })

    %{
      users: %{"member" => member},
      paths: %{
        "ticket" => ticket_path(project, packed) <> "?details=archive",
        "docs" => ticket_path(project, packed) <> "?tab=docs&details=archive",
        "closed" => ticket_path(project, packed),
        "unpacked" => ticket_path(project, unpacked) <> "?tab=docs&details=archive",
        "cancelled" => ticket_path(project, cancelled),
        "plain" => ticket_path(project, plain) <> "?details=1",
        "chat" => "/chats/#{chat.id}",
        "page" => ticket_path(project, packed) <> "/pages/form"
      }
    }
  end

  defp ticket_path(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  defp done!(project, title, status) do
    %{project: project, title: title}
    |> ticket_fixture()
    |> Ecto.Changeset.change(status: status, closed_at: DateTime.add(archived_at(), -86_400))
    |> Repo.update!()
  end

  defp set_bytes!(ticket, bytes) do
    ticket |> Ecto.Changeset.change(blob_bytes: bytes) |> Repo.update!()
  end

  defp archive!(ticket, bytes) do
    set_bytes!(ticket, bytes)

    Repo.insert!(%Archive{
      ticket_id: ticket.id,
      project_id: ticket.project_id,
      archived_at: archived_at(),
      state: :packed,
      settled: true,
      packed_count: 12,
      packed_bytes: 670 * @mib,
      pack_bytes: 3 * @mib,
      removed_count: 4,
      removed_bytes: 210 * @mib
    })
  end

  defp document!(ticket) do
    {:ok, _version} =
      Artifacts.record_version(ticket.id, "refinement.md", :document, :system, %{
        content: "---\noutcome: done\n---\n# Refinement\n\nScores should survive a restart.\n"
      })
  end

  defp blob!(ticket, name, bytes) do
    key = "job/#{Ecto.UUID.generate()}/#{name}"
    {:ok, info} = Storage.put(key, bytes)

    version_fixture(%{
      artifact: artifact_fixture(%{ticket: ticket, name: name, kind: :blob}),
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    })

    key
  end

  defp key_of(version_id) do
    version = Repo.get!(Artifacts.Version, version_id)
    {:ok, key} = Storage.key_from_uri(version.blob_uri)
    key
  end
end
