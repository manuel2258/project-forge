defmodule Forge.Artifacts.SearchTest do
  @moduledoc """
  `search_documents`' query (`docs/design/api-and-ui.md` § MCP): a case-insensitive substring over
  the inline text of documents, scoped by what the caller passes and by nothing else.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.Artifacts
  alias Forge.Artifacts.Search

  setup do
    project = project_fixture()
    %{project: project, ticket: ticket_fixture(%{project: project, number: 1})}
  end

  defp document!(ticket, name, content) do
    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :document, {:user, Ecto.UUID.generate()}, %{
        content: content,
        parse: false
      })

    version
  end

  test "finds a line case-insensitively, with where it is and its first line only",
       %{project: project, ticket: ticket} do
    document!(ticket, "plan.md", "# Plan\nnothing\n  The Needle is here  \nanother needle")

    assert %{truncated: false, matches: [match]} = Search.run([project.id], "NEEDLE")

    assert match == %{
             project: project.name,
             number: 1,
             document: "plan.md",
             version: 1,
             line: 3,
             text: "The Needle is here"
           }
  end

  test "cuts a long line and marks the cut", %{project: project, ticket: ticket} do
    document!(ticket, "plan.md", "needle " <> String.duplicate("x", 400))

    assert %{matches: [%{text: text}]} = Search.run([project.id], "needle")
    assert String.length(text) == 301 and String.ends_with?(text, "…")
  end

  test "looks at a document's latest version unless every version is asked for",
       %{project: project, ticket: ticket} do
    document!(ticket, "plan.md", "needle old")
    document!(ticket, "plan.md", "nothing here")

    assert %{matches: []} = Search.run([project.id], "needle")

    assert %{matches: [%{version: 1}]} =
             Search.run([project.id], "needle", all_versions: true)
  end

  test "is only the projects passed, and a ticket number or tickets when named",
       %{project: project, ticket: ticket} do
    second = ticket_fixture(%{project: project, number: 2})
    other = ticket_fixture(%{project: project_fixture(), number: 1})
    document!(ticket, "a.md", "needle")
    document!(second, "b.md", "needle")
    document!(other, "c.md", "needle")

    assert %{matches: matches} = Search.run([project.id], "needle")
    # Newest ticket first; the other project's never.
    assert Enum.map(matches, &{&1.number, &1.document}) == [{2, "b.md"}, {1, "a.md"}]

    assert %{matches: [%{number: 1}]} = Search.run([project.id], "needle", number: 1)

    assert %{matches: [%{number: 2}]} =
             Search.run([project.id], "needle", ticket_ids: [second.id])

    assert %{matches: []} = Search.run([], "needle")
  end

  test "leaves out the changeset, proposals, transcripts and files in the store",
       %{project: project, ticket: ticket} do
    for name <- ["changeset", "proposal-x.md", "transcript-1.md"] do
      version_fixture(%{
        artifact: artifact_fixture(%{ticket: ticket, name: name}),
        content: "needle"
      })
    end

    blob = artifact_fixture(%{ticket: ticket, name: "log.txt", kind: :blob})
    version_fixture(%{artifact: blob, content: nil, blob_uri: "store:search-test/log"})

    assert %{matches: []} = Search.run([project.id], "needle")
  end

  test "returns at most the limit, and says there were more",
       %{project: project, ticket: ticket} do
    for n <- 1..3, do: document!(ticket, "doc-#{n}.md", "needle")

    assert %{matches: [_, _], truncated: true} = Search.run([project.id], "needle", limit: 2)
    assert %{matches: [_], truncated: true} = Search.run([project.id], "needle", limit: 0)
    assert %{matches: [_, _, _], truncated: false} = Search.run([project.id], "needle")
    assert Search.limits() == %{default: 50, max: 200}
  end
end
