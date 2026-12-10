defmodule Forge.QueueChatTest do
  @moduledoc """
  A conversation in the queue, and the notification its reply sends.

  The queue's promise is that you can reach the end of it and be done. A conversation is in it
  only while it is actually waiting on you — a chat mid-reply is working, not waiting — and that
  distinction is the whole of what is tested here.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Conversations, Jobs, Projects, Push, Queue, Tickets}
  alias Forge.Push.TestSender

  setup do
    TestSender.watch()

    {:ok, project} =
      register_owned!(%{
        name: "queue-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    {:ok, chat} = Conversations.open(project, "what is this?")
    Forge.ForgeFixtures.chat_started!(chat)
    %{project: project, chat: chat, user: member_fixture(project)}
  end

  defp reply(chat, text) do
    :ok =
      Jobs.record_harness_event(chat.id, %{type: "job.harness.text", payload: %{text: text}})

    {:ok, chat} =
      Conversations.record_turn(chat, %{
        "turn" => System.unique_integer([:positive]),
        "harness" => %{"turns" => 1, "usage" => 2_000, "cost_usd" => 0.01, "subtype" => "success"}
      })

    chat
  end

  defp kinds, do: Queue.items() |> Enum.map(& &1.kind)

  test "a conversation that has not replied yet is not waiting on you", %{chat: chat} do
    refute :chat in kinds()
    assert chat.status == :pending
  end

  # `docs/design/ui.md` § Snoozing: a snooze is of a wait, and a chat's wait is one reply.
  test "a snoozed conversation is back, unsnoozed, when it replies again",
       %{chat: chat, user: user} do
    chat = reply(chat, "It is a game.")
    chat_items = fn -> Enum.filter(Queue.items(user), &(&1.kind == :chat)) end

    [item] = chat_items.()
    assert {:ok, 1} = Forge.Operator.snooze(user, item.ref, "forever", nil)
    assert chat_items.() == []

    reply(chat, "And something more.")
    assert [%{ref: again}] = chat_items.()
    refute again == item.ref
  end

  test "a conversation that replied is waiting on you", %{chat: chat} do
    reply(chat, "It is a game.")

    assert :chat in kinds()
    item = Enum.find(Queue.items(), &(&1.kind == :chat))
    assert item.detail.chat_id == chat.id
    assert item.ticket == nil
    assert item.project.id == chat.project_id
  end

  # Criterion 8: words said in the middle of a turn are the conversation working. It becomes an item
  # when the turn ends, and its age runs from there — not from its first words.
  test "a reply is not waiting until its turn ends, and then it waits since the turn's end", %{
    chat: chat
  } do
    # Said an hour ago, and still going: working, so no item and nothing for a push to say. Events
    # are append-only, so the hour is chosen by inserting one with it.
    Repo.insert!(%Forge.Events.Event{
      actor: %{"kind" => "job", "id" => nil},
      type: "job.harness.text",
      payload: %{"text" => "Let me look at the code."},
      job_id: chat.id,
      project_id: chat.project_id,
      inserted_at: DateTime.add(DateTime.utc_now(:second), -3600, :second)
    })

    refute :chat in kinds()
    assert Queue.for_chat(Jobs.get!(chat.id)) == []

    {:ok, _chat} =
      Conversations.record_turn(chat, %{
        "turn" => 1,
        "harness" => %{"turns" => 1, "usage" => 2_000, "cost_usd" => 0.01, "subtype" => "success"}
      })

    assert [%{kind: :chat, since: since}] = Enum.filter(Queue.items(), &(&1.kind == :chat))
    assert DateTime.diff(DateTime.utc_now(), since) < 60
  end

  # `mix forge.queue` prints every item the queue serves, one line per kind, and had no line for
  # this one: a conversation waiting on anyone took the whole command down with a
  # `FunctionClauseError`, on the one surface a terminal has.
  test "a conversation waiting on you has a line on the terminal", %{chat: chat, project: project} do
    reply(chat, "It is a game.\nAnd a second line.")

    assert Forge.CLI.queue() ==
             "CHAT      #{project.name}  It is a game.; reply with forge.chat say #{chat.id}"
  end

  test "a conversation that asked a question shows the question", %{chat: chat} do
    reply(chat, """
    I can do either.

    ```question
    key: backend
    text: Which backend should it use?
    options: [{label: sqlite, detail: About sqlite}, {label: postgres, detail: About postgres}]
    ```
    """)

    assert Forge.CLI.queue() =~ "  Which backend should it use?; reply with forge.chat say"
  end

  # Said something back, so the ball is yours again — it is working, not waiting.
  test "a conversation you have answered is not waiting on you", %{chat: chat} do
    chat = reply(chat, "Which backend?")
    assert :chat in kinds()

    {:ok, _event} = Conversations.send(chat, "postgres")

    refute :chat in kinds()
  end

  test "a finished conversation leaves the queue", %{chat: chat} do
    chat = reply(chat, "Done.")
    assert :chat in kinds()

    {:ok, _chat} = Conversations.ended(chat, nil, "closed")

    refute :chat in kinds()
  end

  # Every queue item carries a project of its own now, because a project chat cannot reach one
  # through a ticket it does not have. A ticket item must still carry the right one.
  test "every item names its project, ticket or not", %{project: project} do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, :system)
    {:ok, chat} = Conversations.open(project, "about that", ticket: ticket)
    Forge.ForgeFixtures.chat_started!(chat)
    reply(chat, "Looking.")

    for item <- Queue.items() do
      assert item.project.id == project.id
    end
  end

  test "a question in the reply is on the item, so it can be answered from the queue", %{
    chat: chat
  } do
    reply(chat, """
    I need to know.

    ```question
    key: backend
    text: Which backend?
    options: [{label: postgres, detail: About postgres}, {label: sqlite, detail: About sqlite}]
    ```

    ```question
    key: size
    text: How many rows?
    ```
    """)

    item = Enum.find(Queue.items(), &(&1.kind == :chat))

    # Every question the reply asked, not only the first: they are answered as one form.
    assert [backend, size] = item.detail.questions
    assert backend.text == "Which backend?"
    assert Enum.map(backend.options, & &1.label) == ["postgres", "sqlite"]
    assert size.key == "size"

    # And the reply they were asked in, which a form carries so a later reply is not answered.
    assert item.detail.reply == chat.id |> Conversations.messages() |> Conversations.reply_ref()
    assert item.detail.reply != nil
  end

  # One conversation's item is the one the queue would list for it — and the queue lists only a
  # live conversation, whatever its last message says.
  test "a conversation's own item is the queue's", %{chat: chat} do
    chat = reply(chat, "It is a game.")
    assert [%{kind: :chat, detail: %{chat_id: id}}] = Queue.for_chat(chat)
    assert id == chat.id

    {:ok, ended} = Conversations.ended(chat, nil, "idle")
    refute :chat in kinds()
    assert Queue.for_chat(ended) == []
  end

  describe "the notification" do
    setup %{user: user} do
      {:ok, _subscription} =
        Push.subscribe(user, %{
          "endpoint" => "https://push.example/a",
          "keys" => %{
            "p256dh" => Base.url_encode64(:crypto.strong_rand_bytes(65), padding: false),
            "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
          }
        })

      :ok
    end

    # A deliberate widening of "blocking questions push, everything else is digested": a reply to
    # a question you asked is an answer you are owed, and you asked it from a train platform.
    test "a completed reply pushes", %{chat: chat} do
      reply(chat, "It is a game about scores.")

      assert_receive {:push, "https://push.example/a", payload, _opts}, 2_000
      assert payload["body"] == "It is a game about scores."
      # To the conversation's work screen, on the tab that holds the reply.
      assert payload["url"] == "/chats/#{chat.id}?tab=talk"
    end

    # The person who interrupted the turn is the person who would be notified about it.
    test "an interrupted turn does not", %{chat: chat} do
      :ok =
        Jobs.record_harness_event(chat.id, %{
          type: "job.harness.text",
          payload: %{text: "I was say"}
        })

      {:ok, _chat} =
        Conversations.record_turn(chat, %{
          "turn" => 1,
          "interrupted" => true,
          "harness" => %{
            "turns" => 1,
            "usage" => 2_000,
            "cost_usd" => 0.01,
            "subtype" => "error_during_execution"
          }
        })

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}, 300
    end

    # One notification per conversation, replaced: a chat you are having must not stack a
    # notification per exchange.
    test "it is tagged per conversation, not per turn", %{chat: chat} do
      chat = reply(chat, "First.")
      assert_receive {:push, _endpoint, _first, opts_one}, 2_000

      reply(chat, "Second.")
      assert_receive {:push, _endpoint, _second, opts_two}, 2_000

      assert opts_one[:topic] == opts_two[:topic]
    end
  end
end
