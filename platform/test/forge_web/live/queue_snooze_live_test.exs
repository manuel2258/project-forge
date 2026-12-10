defmodule ForgeWeb.QueueSnoozeLiveTest do
  @moduledoc """
  Snoozing on the queue page (`docs/design/ui.md` § Snoozing, ticket 106): Later's menu, the move
  on in place, the Snoozed group and its Bring back, the empty end that says what is snoozed, the
  refusals said where they were pressed, and a snooze made on another device appearing here.

  The time a row means is worked out by the device's script, which the suite does not run; these
  send what it would — an ISO moment — and the browser test checks the script itself.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Phoenix.LiveViewTest

  alias Forge.{Operator, Queue}

  setup :register_and_log_in_user

  setup %{user: user} do
    project = project_fixture()
    join!(project, user, :admin)
    ticket = ticket_fixture(%{project: project, title: "Ship the <b>thing</b>"})

    ticket
    |> Ecto.Changeset.change(state: "review_ready", status: :active)
    |> Forge.Repo.update!()

    [item] = Queue.items(user)
    %{project: project, ticket: ticket, item: item}
  end

  defp in_an_hour, do: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

  # What a person reads of one element: its text, the markup and the line breaks gone.
  defp words(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp open_menu(view), do: view |> element("#queue-later") |> render_click()

  defp choose(view, ref, choice, until \\ ""),
    do:
      view
      |> element("#queue-later-form")
      |> render_submit(%{"choice" => choice, "until" => until, "item" => ref})

  describe "Later's menu" do
    test "opens above the button with skip, the times and Pick a time, and folds on a tap outside",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#queue-later-menu")
      # As tall as the dock's other buttons (`ui.md` § Snoozing): a shorter Later beside them
      # read as a different, lesser control.
      assert has_element?(view, "#queue-later.ui-btn--lg")

      open_menu(view)
      assert has_element?(view, "#queue-later", "Later ▴")
      assert has_element?(view, "#queue-later-menu button[value=skip]", "Skip for this pass")
      assert render(view) =~ "back at the end of this pass"
      assert has_element?(view, "#queue-later-menu .snooze-head", "Snooze until")

      for choice <- ~w(hour four_hours evening tomorrow forever) do
        assert has_element?(view, "#queue-later-menu button[data-choice=#{choice}]")
      end

      assert has_element?(view, "#queue-later-menu", "Pick a time…")

      # A tap outside, or Escape, folds it and changes nothing.
      render_click(view, "snooze:close", %{})
      refute has_element?(view, "#queue-later-menu")
      assert has_element?(view, "#queue-item")
    end

    test "Pick a time opens a date and time field and keeps what was typed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)
      refute has_element?(view, "#queue-later-menu input[type=datetime-local]")

      view |> element("#queue-later-menu button[phx-click=\"snooze:pick\"]") |> render_click()
      assert has_element?(view, "#queue-later-menu input[type=datetime-local]")

      view
      |> element("#queue-later-form")
      |> render_change(%{"at" => "2031-01-02T03:04", "picking" => "true"})

      assert view |> element("#queue-later-at") |> render() =~ "2031-01-02T03:04"
    end

    test "a rejoined form comes back open on its item with what it held", %{
      conn: conn,
      item: item
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#queue-later-menu")

      # What the browser replays after a dropped socket, into a page that mounted with it folded.
      render_change(view, "snooze:change", %{
        "item" => item.ref,
        "at" => "2031-01-02T03:04",
        "picking" => "true"
      })

      assert has_element?(view, "#queue-later-menu input[type=datetime-local]")
      assert view |> element("#queue-later-at") |> render() =~ "2031-01-02T03:04"
      assert has_element?(view, "#queue-item")
    end

    test "Skip for this pass is today's Later: to the end of the pass, nothing saved",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)
      view |> element("#queue-later-form") |> render_submit(%{"choice" => "skip"})

      assert has_element?(view, "#queue-end")
      assert has_element?(view, "#queue-left")
      assert Forge.Repo.aggregate(Forge.Queue.Snooze, :count) == 0
      assert Queue.count(user) == 1
    end
  end

  describe "snoozing" do
    test "moves the pass on in place, and the item is listed under Snoozed",
         %{conn: conn, user: user, item: item, ticket: ticket} do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)
      choose(view, item.ref, "hour", in_an_hour())

      refute has_element?(view, "#queue-item")
      assert Queue.count(user) == 0
      assert has_element?(view, "#queue-end .ui-eyebrow--success", "End of queue")

      line = words(view, "#queue-end-snoozed-line")
      assert line =~ "Nothing needs you now. 1 snoozed, the first back at "
      # The sentence ends where its time does: the component that draws the time leaves no space
      # between it and the full stop.
      assert String.ends_with?(line, ".")
      refute line =~ " ."

      assert has_element?(view, "#queue-end-snoozed .ui-eyebrow", "Snoozed")

      assert render(view) =~
               "1 snoozed. Each comes back on its own; nothing counts them until then."

      # The title is text, never markup, and the ticket and step are the row's meta.
      assert has_element?(
               view,
               "#end-snoozed-review-#{ticket.id} .ui-row-title",
               "Ship the <b>thing</b>"
             )

      refute render(view) =~ "<b>thing</b>"
      assert has_element?(view, "#end-bring-back-review-#{ticket.id}", "Bring back")
    end

    test "until I bring it back says so in the end's sentence", %{conn: conn, item: item} do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)
      choose(view, item.ref, "forever")

      assert words(view, "#queue-end-snoozed-line") ==
               "Nothing needs you now. 1 snoozed until you bring it back."

      assert render(view) =~ "until you bring it back"
    end

    test "a time that is not in the future is said in the menu and nothing moves",
         %{conn: conn, user: user, item: item} do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      choose(view, item.ref, "picked", past)

      assert has_element?(view, "#queue-later-refusal", "Pick a date and time in the future.")
      assert has_element?(view, "#queue-item")
      assert Queue.count(user) == 1
      assert Forge.Repo.aggregate(Forge.Queue.Snooze, :count) == 0
    end

    test "an item decided elsewhere meanwhile is refused in words", %{
      conn: conn,
      ticket: ticket,
      item: item
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)

      Forge.Repo.reload!(ticket)
      |> Ecto.Changeset.change(state: "refining")
      |> Forge.Repo.update!()

      choose(view, item.ref, "forever")
      assert has_element?(view, "#queue-later-refusal", "It is no longer waiting on you.")
      assert Forge.Repo.aggregate(Forge.Queue.Snooze, :count) == 0
    end

    test "the last choice for the item is first among the times, tagged", %{
      conn: conn,
      user: user,
      item: item
    } do
      {:ok, 1} = Operator.snooze(user, item.ref, "four_hours", in_an_hour())
      {:ok, 1} = Operator.bring_back(user, item.ref)

      {:ok, view, _html} = live(conn, ~p"/")
      open_menu(view)

      assert view |> element("#queue-later-menu .snooze-last") |> render() =~ "last time"
      html = view |> element("#queue-later-menu") |> render()
      {hour, _} = :binary.match(html, "data-choice=\"hour\"")
      {four, _} = :binary.match(html, "data-choice=\"four_hours\"")
      assert four < hour
    end
  end

  describe "bringing back and the snooze's other doors" do
    test "Bring back puts the item at the end of the pass at once", %{
      conn: conn,
      user: user,
      item: item,
      ticket: ticket
    } do
      {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#queue-item")

      view |> element("#end-bring-back-review-#{ticket.id}") |> render_click()
      assert has_element?(view, "#queue-item[data-key=review-#{ticket.id}]")
      refute has_element?(view, "#queue-snoozed")
      assert Queue.count(user) == 1
    end

    test "opening a snoozed row shows the item with a neutral band and no place in the pass",
         %{conn: conn, user: user, item: item, ticket: ticket} do
      {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#end-snoozed-review-#{ticket.id}") |> render_click()
      assert has_element?(view, "#queue-item[data-key=review-#{ticket.id}]")
      assert has_element?(view, "#queue-snoozed-band", "Snoozed in your queue")

      assert has_element?(
               view,
               "#queue-snoozed-band",
               "Only you: the others still see it waiting."
             )

      assert render(view) =~ "snoozed · 0 decisions"
    end

    test "Bring back of one already brought back elsewhere moves nothing and does not fail",
         %{conn: conn, user: user, item: item, ticket: ticket} do
      {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
      {:ok, view, _html} = live(conn, ~p"/")

      {:ok, 1} = Operator.bring_back(user, item.ref)
      render_click(view, "snooze:bring-back", %{"ref" => item.ref})

      assert has_element?(view, "#queue-item[data-key=review-#{ticket.id}]")
      assert Queue.count(user) == 1
    end

    test "a snooze made on another device keeps the item drawn, under the neutral band, and uncounts it",
         %{conn: conn, user: user, item: item} do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#queue-snoozed-band")

      {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)
      _ = render(view)

      assert has_element?(view, "#queue-item")
      assert has_element?(view, "#queue-snoozed-band", "Snoozed in your queue")
      assert Queue.count(user) == 0
    end

    test "another member's queue is untouched by it", %{
      conn: conn,
      user: user,
      item: item,
      project: project
    } do
      other = member_fixture(project, :member)
      {:ok, 1} = Operator.snooze(user, item.ref, "forever", nil)

      assert [%{kind: :review}] = Queue.items(other)

      {:ok, view, _html} = live(log_in_user(conn, other), ~p"/")
      assert has_element?(view, "#queue-item")
      refute has_element?(view, "#queue-snoozed")
    end
  end
end
