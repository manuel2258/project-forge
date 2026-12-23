defmodule ForgeWeb.TicketRoadLiveTest do
  @moduledoc """
  What the way forward's sheet says of a move whose first step reads nothing but whose road does
  (ticket 91, `docs/design/ui.md` § The way forward): `checking` runs commands and is followed by
  `reviewing`, so a jump or a hand-back there is disabled, naming what `reviewing` will read.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Phoenix.LiveViewTest
  import Forge.GitFixtures
  import Forge.MergeFixtures, only: [road_files: 0]
  import ForgeTest.Way, only: [open!: 1]

  alias Forge.{Artifacts, Jobs, Operator, Projects, Repo, Tickets}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{
          name: "rl-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(road_files())
        },
        user
      )

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})

    for job <- Jobs.for_ticket(ticket.id) do
      job |> Ecto.Changeset.change(status: :finished, outcome: :converged) |> Repo.update!()
    end

    ticket = ticket |> Ecto.Changeset.change(state: "refining", status: :stuck) |> Repo.update!()
    %{project: project, ticket: ticket}
  end

  defp page(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  defp write!(ticket, name) do
    {:ok, _version} =
      Artifacts.record_version(ticket.id, name, :document, :system, %{
        content: "---\noutcome: done\n---\n# #{name}\n"
      })
  end

  test "the fold lists a jump into the command state disabled, naming what comes after it", ctx do
    %{conn: conn, project: project, ticket: ticket} = ctx
    {:ok, view, _html} = live(conn, page(project, ticket))
    open!(view)
    view |> form("#way-sheet-form", %{"other" => "open"}) |> render_change()

    assert has_element?(view, ~s(#way-sheet input[value="jump:checking"][disabled]))
    assert render(view) =~ "refinement.md, implementation.md, triage.md has no version yet"
    # A state that waits for a person reads nothing, so it is still open.
    refute has_element?(view, ~s(#way-sheet input[value="jump:review_ready"][disabled]))
  end

  test "the fold opens the jump once the documents exist", ctx do
    %{conn: conn, project: project, ticket: ticket} = ctx
    for name <- ["refinement.md", "implementation.md", "triage.md"], do: write!(ticket, name)

    {:ok, view, _html} = live(conn, page(project, ticket))
    open!(view)
    view |> form("#way-sheet-form", %{"other" => "open"}) |> render_change()

    assert has_element?(view, ~s(#way-sheet input[value="jump:checking"]))
    refute has_element?(view, ~s(#way-sheet input[value="jump:checking"][disabled]))
  end

  test "the hand-back sheet disables the step with what its road needs", ctx do
    %{conn: conn, project: project, ticket: ticket, user: user} = ctx
    {:ok, _taken} = Operator.take_over(ticket, user)

    {:ok, view, _html} = live(conn, page(project, ticket))
    open!(view)

    assert has_element?(view, ~s(#way-sheet input[value="hand:checking"][disabled]))
    assert render(view) =~ "needs refinement.md, implementation.md, triage.md"
  end
end
