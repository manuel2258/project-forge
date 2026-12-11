defmodule ForgeWeb.TicketSnoozeLiveTest do
  @moduledoc """
  Snoozing from the ticket page (`docs/design/ui.md` § Snoozing, *The details*): *Snooze in my
  queue* offered while something on the ticket waits on the viewer and is not snoozed, the neutral
  band once it is, Bring back, what is refused in words in the menu, and that a snooze is the
  viewer's alone and a hold outranks it.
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

  defp page(conn, project, ticket), do: live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

  defp in_an_hour, do: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

  defp choose(view, choice, until \\ ""),
    do:
      view
      |> element("#ticket-snooze-form")
      |> render_submit(%{"choice" => choice, "until" => until, "ticket" => ""})

  test "is offered in the details' row of actions while something waits on the viewer",
       %{conn: conn, project: project, ticket: ticket} do
    {:ok, view, _html} = page(conn, project, ticket)

    # The row at the head of the details: Put on hold, Take over, Snooze ▴, in that order, one size.
    assert has_element?(view, "#details-actions #ticket-snooze", "Snooze")
    refute has_element?(view, "#ticket-snooze", "Snooze in my queue")
    assert has_element?(view, "#details-actions #hold-ticket.ui-btn--md")
    assert has_element?(view, "#details-actions #ticket-snooze.ui-btn--md")
    refute has_element?(view, "#ticket-snooze-anchor.snooze-anchor--fill")

    html = render(view)
    assert :binary.match(html, ~s(id="hold-ticket")) < :binary.match(html, ~s(id="take-over"))
    assert :binary.match(html, ~s(id="take-over")) < :binary.match(html, ~s(id="ticket-snooze"))
    refute has_element?(view, "#snooze-band")
    refute has_element?(view, "#ticket-snooze-menu")

    view |> element("#ticket-snooze") |> render_click()
    assert has_element?(view, "#ticket-snooze-menu .snooze-head", "Snooze until")
    # Skip for this pass is the queue's; the ticket page has no pass.
    refute has_element?(view, "#ticket-snooze-menu", "Skip for this pass")
  end

  test "snoozing says so in a neutral band, takes the button away and uncounts the item",
       %{conn: conn, user: user, project: project, ticket: ticket} do
    {:ok, view, _html} = page(conn, project, ticket)
    assert Queue.count(user) == 1

    view |> element("#ticket-snooze") |> render_click()
    choose(view, "hour", in_an_hour())

    assert has_element?(view, "#snooze-band", "Snoozed in your queue")
    # The same one-line band as a hold's, with Bring back as its one button at the right.
    assert has_element?(view, "#snooze-band.ui-band .ui-band-text .ui-band-title")

    assert has_element?(
             view,
             "#snooze-band .ui-band-actions #snooze-band-bring-back",
             "Bring back"
           )

    refute has_element?(view, "#ticket-snooze")
    refute has_element?(view, "#ticket-snooze-menu")
    assert Queue.count(user) == 0
  end

  test "Bring back on the band wakes it again", %{
    conn: conn,
    user: user,
    project: project,
    ticket: ticket
  } do
    {:ok, view, _html} = page(conn, project, ticket)
    view |> element("#ticket-snooze") |> render_click()
    choose(view, "forever")

    view |> element("#snooze-band-bring-back") |> render_click()
    refute has_element?(view, "#snooze-band")
    assert has_element?(view, "#ticket-snooze")
    assert Queue.count(user) == 1
  end

  test "another member sees no band and still has the entry", %{
    conn: conn,
    user: user,
    project: project,
    ticket: ticket
  } do
    other = member_fixture(project, :member)
    [item] = Queue.items(user)
    {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)

    {:ok, view, _html} = page(log_in_user(conn, other), project, ticket)
    refute has_element?(view, "#snooze-band")
    assert has_element?(view, "#ticket-snooze")
  end

  test "is not offered when nothing waits on the viewer", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    ticket |> Ecto.Changeset.change(state: "implementing") |> Forge.Repo.update!()
    {:ok, view, _html} = page(conn, project, ticket)
    refute has_element?(view, "#ticket-snooze")
  end

  test "a held ticket has neither the entry nor the band", %{
    conn: conn,
    user: user,
    project: project,
    ticket: ticket
  } do
    [item] = Queue.items(user)
    {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)

    ticket
    |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second))
    |> Forge.Repo.update!()

    {:ok, view, _html} = page(conn, project, ticket)
    refute has_element?(view, "#snooze-band")
    refute has_element?(view, "#ticket-snooze")
  end

  # A conversation about the ticket stays an item while the ticket is held, so a snooze of it is
  # still on the ticket's read; the band is the hold's to draw, never both (`ui.md` § The ticket).
  test "a held ticket draws no snooze band, even with a snoozed conversation about it",
       %{conn: conn, user: user} do
    # A conversation about a ticket needs the ticket's branch to exist, so a real repository.
    {:ok, project} =
      register_owned!(%{
        name: "held-#{System.unique_integer([:positive])}",
        repo_path: Forge.GitFixtures.seeded_repo()
      })

    join!(project, user, :admin)
    {:ok, ticket} = Forge.Tickets.admit(project, %{title: "Ship it"}, {:user, user.id})
    {:ok, chat} = Forge.Conversations.open(project, "what is this?", ticket: ticket)
    chat_started!(chat)

    :ok =
      Forge.Jobs.record_harness_event(chat.id, %{
        type: "job.harness.text",
        payload: %{text: "It is a game."}
      })

    {:ok, _chat} =
      Forge.Conversations.record_turn(chat, %{
        "turn" => 1,
        "harness" => %{"turns" => 1, "usage" => 2_000, "cost_usd" => 0.01, "subtype" => "success"}
      })

    item = Enum.find(Queue.items(user), &(&1.kind == :chat))
    {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)

    {:ok, view, _html} = page(conn, project, ticket)
    assert has_element?(view, "#snooze-band")

    Forge.Repo.reload!(ticket)
    |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second))
    |> Forge.Repo.update!()

    Forge.Events.notify(ticket.id)
    _ = render(view)

    refute has_element?(view, "#snooze-band")
  end

  test "a time in the past is said in the menu and nothing is saved",
       %{conn: conn, project: project, ticket: ticket} do
    {:ok, view, _html} = page(conn, project, ticket)
    view |> element("#ticket-snooze") |> render_click()
    choose(view, "picked", DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601())

    assert has_element?(view, "#ticket-snooze-refusal", "Pick a date and time in the future.")
    assert Forge.Repo.aggregate(Forge.Queue.Snooze, :count) == 0
  end

  test "a rejoined form comes back open with what was typed", %{
    conn: conn,
    project: project,
    ticket: ticket
  } do
    {:ok, view, _html} = page(conn, project, ticket)
    refute has_element?(view, "#ticket-snooze-menu")

    render_change(view, "snooze:change", %{"at" => "2031-01-02T03:04", "picking" => "true"})

    assert has_element?(view, "#ticket-snooze-menu input[type=datetime-local]")
    assert view |> element("#ticket-snooze-at") |> render() =~ "2031-01-02T03:04"
  end

  test "Activity says it with who first, and a member's by their address",
       %{conn: conn, user: user, project: project, ticket: ticket} do
    other = member_fixture(project, :member)
    [mine] = Queue.items(user)
    {:ok, 1} = Operator.snooze(user, mine.ref, "forever", nil)
    {:ok, 1} = Operator.snooze(other, mine.ref, "forever", nil)
    {:ok, 1} = Operator.bring_back(user, mine.ref)

    {:ok, view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}?tab=activity")

    lines =
      view
      |> element("#ticket-events")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")

    assert lines =~ "you snoozed the review in your queue until you bring it back"
    assert lines =~ "you brought back the review"
    assert lines =~ "#{other.email} snoozed the review in their queue until they bring it back"
  end
end
