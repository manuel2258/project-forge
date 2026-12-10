defmodule Forge.Queue.WordsTest do
  @moduledoc "What a snooze says in Activity (`Forge.Queue.Words`, `docs/design/ui.md` § Activity)."

  use ForgeTest.Case, tier: :unit

  alias Forge.Queue.Words

  @at ~U[2026-12-09 12:00:00Z]

  defp event(type, payload, actor \\ %{"kind" => "user", "id" => "u1"}),
    do: %{type: type, payload: payload, actor: actor, inserted_at: @at}

  test "each kind of item is named" do
    for {item, words} <- [
          {%{"item" => "approval"}, "the approval"},
          {%{"item" => "review"}, "the review"},
          {%{"item" => "stuck"}, "the stuck ticket"},
          {%{"item" => "conversation"}, "the conversation"},
          {%{"item" => "questions", "document" => "plan.md", "version" => 2},
           "the questions on plan.md v2"}
        ] do
      assert Words.sentence("queue.brought_back", item, @at, :they) == "brought back " <> words
    end
  end

  test "the time is UTC, with the weekday within six days and the date beyond" do
    soon = %{"item" => "approval", "until" => "2026-12-10T17:00:00Z"}
    far = %{"item" => "approval", "until" => "2026-12-25T08:30:00Z"}

    assert Words.sentence("queue.snoozed", soon, @at, :they) ==
             "snoozed the approval in their queue until Thu 17:00 UTC"

    assert Words.sentence("queue.snoozed", far, @at, :they) ==
             "snoozed the approval in their queue until 2026-12-25 08:30 UTC"
  end

  test "until they bring it back, and you for the viewer" do
    forever = %{"item" => "approval", "until" => nil}

    assert Words.sentence("queue.snoozed", forever, @at, :they) ==
             "snoozed the approval in their queue until they bring it back"

    assert Words.line(event("queue.snoozed", forever), "u1", %{}) ==
             "you snoozed the approval in your queue until you bring it back"
  end

  test "someone else is named by address, or as someone" do
    brought = event("queue.brought_back", %{"item" => "review"})

    assert Words.line(brought, "u2", %{"u1" => "ana@example.com"}) ==
             "ana@example.com brought back the review"

    assert Words.line(brought, "u2", %{}) == "someone brought back the review"
  end

  test "markup in an address is only text to the caller, and the item words carry none" do
    brought = event("queue.brought_back", %{"item" => "<script>"})
    assert Words.line(brought, "u2", %{}) == "someone brought back an item"
  end
end
