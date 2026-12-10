defmodule ForgeWeb.ProjectSnoozeLiveTest do
  @moduledoc """
  What a snooze changes on the project page (`docs/design/ui.md` § Snoozing): the subline's count
  of what waits on the viewer and nothing else — the ticket keeps its row, its *Waiting on you*
  group and the filter's count — and that it follows a snooze made on another device.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Phoenix.LiveViewTest

  alias Forge.{Operator, Queue}

  setup :register_and_log_in_user

  setup %{user: user} do
    project = project_fixture()
    join!(project, user, :admin)
    ticket = ticket_fixture(%{project: project, title: "Ship it"})

    ticket
    |> Ecto.Changeset.change(state: "review_ready", status: :active)
    |> Forge.Repo.update!()

    %{project: project, ticket: ticket}
  end

  defp subline(view) do
    view
    |> element("#title-row .frame-subline")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  test "a snoozed ticket is not counted in the subline but keeps its row in Waiting on you",
       %{conn: conn, user: user, project: project, ticket: ticket} do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}")
    assert subline(view) == "1 open · 1 waiting on you"
    assert has_element?(view, "#tickets-waiting-#{ticket.number}")

    [item] = Queue.items(user)
    {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
    _ = render(view)

    assert subline(view) == "1 open"
    assert has_element?(view, "#tickets-waiting-#{ticket.number}")
    assert has_element?(view, "#ticket-filter", "Waiting")
  end

  test "another member's snooze changes nothing here", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    other = member_fixture(project, :member)
    [item] = Queue.items(other)
    {:ok, 1} = Operator.snooze(other, item.ref, "forever", nil)

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}")
    assert subline(view) == "1 open · 1 waiting on you"
    assert has_element?(view, "#tickets-waiting-#{ticket.number}")
  end

  test "bringing it back counts it again", %{conn: conn, user: user, project: project} do
    [item] = Queue.items(user)
    {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.name}")
    assert subline(view) == "1 open"

    {:ok, 1} = Operator.bring_back(user, item.ref)
    _ = render(view)
    assert subline(view) == "1 open · 1 waiting on you"
  end
end
