defmodule Forge.PushTest do
  use Forge.DataCase, tier: :integration

  import ExUnit.CaptureLog
  import Forge.AccountsFixtures
  import Forge.ForgeFixtures

  alias Forge.Push
  alias Forge.Push.TestSender
  alias Forge.Queue

  setup do
    TestSender.watch()
    %{user: user_fixture()}
  end

  defp key(bytes), do: Base.url_encode64(:crypto.strong_rand_bytes(bytes), padding: false)

  defp browser_subscription(endpoint, keys \\ %{}) do
    %{
      "endpoint" => endpoint,
      "keys" => Map.merge(%{"p256dh" => key(65), "auth" => key(16)}, keys)
    }
  end

  defp item(kind, ticket, fields \\ %{}) do
    Map.merge(
      %{
        kind: kind,
        ticket: ticket,
        project: Forge.Projects.get!(ticket.project_id),
        since: DateTime.utc_now(),
        question: nil,
        detail: %{}
      },
      fields
    )
  end

  defp question(ticket, key, text),
    do: item(:question, ticket, %{question: %{key: key, text: text}, detail: %{key: key}})

  defp stuck!(ticket) do
    {:ok, ticket} =
      Repo.update(
        Forge.Tickets.Ticket.progress_changeset(ticket, %{
          state: ticket.state,
          status: :stuck,
          usage: ticket.usage
        })
      )

    ticket
  end

  test "is enabled in test through the configured keys" do
    assert Push.enabled?()
    assert Push.public_key() == "test-public"
  end

  test "subscribe stores or replaces by endpoint; unsubscribe removes", %{user: user} do
    assert {:ok, s1} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    assert {:ok, s2} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    assert s1.id == s2.id
    assert [%{p256dh: p256dh}] = Push.subscriptions()
    assert p256dh == s2.p256dh
    refute p256dh == s1.p256dh

    assert :ok = Push.unsubscribe(user, "https://push.example/a")
    assert Push.subscriptions() == []
  end

  test "subscribe rejects what would crash the push encryption", %{user: user} do
    assert {:error, changeset} = Push.subscribe(user, browser_subscription("http://insecure"))
    assert %{endpoint: [_]} = errors_on(changeset)

    assert {:error, changeset} =
             Push.subscribe(
               user,
               browser_subscription("https://push.example/a", %{"p256dh" => "p"})
             )

    assert %{p256dh: [_]} = errors_on(changeset)

    assert {:error, changeset} =
             Push.subscribe(
               user,
               browser_subscription("https://push.example/a", %{"auth" => key(15)})
             )

    assert %{auth: [_]} = errors_on(changeset)

    assert {:error, :malformed} = Push.subscribe(user, %{"endpoint" => "https://push.example/a"})
    assert {:error, :malformed} = Push.subscribe(user, %{"nope" => true})
    assert Push.subscriptions() == []
  end

  test "a blocking question is pushed to every subscription; expired ones are dropped", %{
    user: user
  } do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/expired"))
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/broken"))
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/raises"))
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/b"))
    ticket = ticket_fixture() |> join_ticket!(user)

    log =
      capture_log(fn ->
        assert :ok = Push.waiting(question(ticket, "backend", "Which backend?"))
        Push.flush()
      end)

    assert log =~ "push.example/broken failed"
    assert log =~ "push.example/raises raised"

    assert_receive {:push, "https://push.example/a",
                    %{"title" => title, "body" => "Which backend?", "url" => url, "tag" => tag},
                    opts}

    assert title =~ "Question on"
    assert url =~ "/tickets/"
    assert tag == "question-#{ticket.id}-backend"
    assert opts[:ttl] == 86_400
    assert opts[:urgency] == :high
    assert String.length(opts[:topic]) == 32

    # the one that raised did not stop the ones after it
    assert_receive {:push, "https://push.example/b", _, _}
    # to be converted: a refute_receive window, which the test does not drive
    refute_receive {:push, "https://push.example/expired", _, _}

    endpoints = Push.subscriptions() |> Enum.map(& &1.endpoint) |> Enum.sort()

    assert endpoints == [
             "https://push.example/a",
             "https://push.example/b",
             "https://push.example/broken",
             "https://push.example/raises"
           ]

    assert [%{last_sent_at: %DateTime{}}] =
             Enum.filter(Push.subscriptions(), &(&1.endpoint == "https://push.example/a"))

    assert [%{last_sent_at: nil}] =
             Enum.filter(Push.subscriptions(), &(&1.endpoint == "https://push.example/broken"))
  end

  describe "what waits" do
    setup %{user: user} do
      {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
      %{ticket: ticket_fixture() |> join_ticket!(user)}
    end

    # Every kind the queue says is waiting pushes, and each links to the ticket itself, which
    # opens on the view holding what waits (`docs/design/ui.md` § The ticket): a link naming a
    # view would hold it there after what waits had moved.
    test "pushes every waiting kind, linked to the ticket", %{ticket: ticket} do
      # Each tagged per thing waiting, so a later push about the same thing replaces this one
      # on the phone and one about another thing does not.
      for {item, title, body, tag} <- [
            {question(ticket, "backend", "Which backend?"), "Question on", "Which backend?",
             "question-#{ticket.id}-backend"},
            {item(:approval, ticket, %{detail: %{"to" => "planning"}}), "Approval on",
             "#{ticket.title} — to planning", "approval-#{ticket.id}"},
            {item(:stuck, ticket), "Stuck:", ticket.title, "stuck-#{ticket.id}"},
            {item(:stuck, ticket, %{detail: %{reason: "approval rejected"}}), "Stuck:",
             "#{ticket.title} — approval rejected", "stuck-#{ticket.id}"},
            {item(:review, ticket), "Waiting on you:", "#{ticket.title} — in #{ticket.state}",
             "review-#{ticket.id}"}
          ] do
        assert :ok = Push.waiting(item)
        Push.flush()

        assert_receive {:push, "https://push.example/a", payload, _opts}
        assert payload["title"] =~ title
        assert payload["body"] == body
        assert payload["tag"] == tag
        assert payload["url"] == "/tickets/#{item.project.name}/#{ticket.number}"
      end
    end

    # A conversation's reply is linked to Talk, and tagged per conversation: its next reply
    # replaces this one.
    test "pushes a conversation's reply, linked to Talk", %{ticket: ticket} do
      project = Forge.Projects.get!(ticket.project_id)

      reply = %{
        kind: :chat,
        ticket: nil,
        project: project,
        since: DateTime.utc_now(),
        question: nil,
        detail: %{chat_id: "c-1", text: "Done — the parser is fixed."}
      }

      assert :ok = Push.waiting(reply)
      Push.flush()

      assert_receive {:push, "https://push.example/a", payload, _opts}
      assert payload["title"] == "Reply on #{project.name}"
      assert payload["body"] == "Done — the parser is fixed."
      assert payload["tag"] == "chat-c-1"
      assert payload["url"] == "/chats/c-1?tab=talk"
    end

    # An assumption is in the queue and waits on nobody: the queue's own rule says so, and the
    # push reads that rule rather than a list of its own.
    test "does not push an assumption", %{ticket: ticket} do
      assumption =
        item(:assumption, ticket, %{
          question: %{key: "naming", text: "Which naming?"},
          detail: %{key: "naming"}
        })

      assert :ok = Push.waiting(assumption)
      Push.flush()

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end
  end

  describe "the badge and the tags" do
    setup %{user: user} do
      {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
      %{ticket: ticket_fixture() |> join_ticket!(user)}
    end

    # Each recipient's own figure, at the moment of sending (`docs/design/ui.md` § The installed
    # app): two members of one project, one of whom is also in a second project with a stuck
    # ticket of its own, are sent different numbers for the same push.
    test "each recipient gets their own count, not the project's", %{user: user, ticket: ticket} do
      other = user_fixture()
      join!(Forge.Projects.get!(ticket.project_id), other)
      {:ok, _} = Push.subscribe(other, browser_subscription("https://push.example/b"))

      elsewhere = ticket_fixture() |> join_ticket!(user)
      stuck!(elsewhere)
      stuck = stuck!(ticket)

      assert Queue.count(user) == 2
      assert Queue.count(other) == 1

      assert :ok = Push.waiting(item(:stuck, stuck))
      Push.flush()

      assert_receive {:push, "https://push.example/a", %{"badge" => 2}, _}
      assert_receive {:push, "https://push.example/b", %{"badge" => 1}, _}
    end

    test "a node admin's figure includes the accounts waiting", %{ticket: ticket} do
      admin = node_admin_fixture()
      join!(Forge.Projects.get!(ticket.project_id), admin)
      {:ok, _} = Push.subscribe(admin, browser_subscription("https://push.example/admin"))
      _pending = pending_user_fixture()

      assert :ok = Push.waiting(item(:stuck, stuck!(ticket)))
      Push.flush()

      assert_receive {:push, "https://push.example/admin", %{"badge" => 2}, _}
      assert_receive {:push, "https://push.example/a", %{"badge" => 1}, _}
    end

    test "an item push is marked an item; the digest has a badge and no mark", %{
      user: user,
      ticket: ticket
    } do
      stuck = stuck!(ticket)
      assert :ok = Push.waiting(item(:stuck, stuck))
      Push.flush()

      assert_receive {:push, _, %{"item" => true, "badge" => 1, "tag" => tag}, _}
      assert tag == Push.tag(item(:stuck, stuck))

      assert :ok = Push.digest()
      Push.flush()

      assert_receive {:push, _, %{"tag" => "digest"} = digest, _}
      assert digest["badge"] == Queue.count(user)
      refute Map.has_key?(digest, "item")
    end

    test "a count that raises logs nothing and the push still shows, without a badge", %{
      user: user,
      ticket: ticket
    } do
      other = user_fixture()
      join!(Forge.Projects.get!(ticket.project_id), other)
      {:ok, _} = Push.subscribe(other, browser_subscription("https://push.example/b"))

      config = ForgeTest.Config.get_env(:forge, Push)

      counter = fn
        %{id: id} when id == user.id -> raise "no count"
        person -> Queue.count(person)
      end

      ForgeTest.Config.put(:forge, Push, Keyword.put(config, :counter, counter))
      on_exit(fn -> ForgeTest.Config.put(:forge, Push, config) end)

      log =
        capture_log(fn ->
          assert :ok = Push.waiting(item(:stuck, stuck!(ticket)))
          Push.flush()
        end)

      # No log line of its own: the change logs nothing new (criterion 26).
      refute log =~ "raised"
      assert_receive {:push, "https://push.example/a", %{"title" => "Stuck:" <> _} = bare, _}
      refute Map.has_key?(bare, "badge")
      assert_receive {:push, "https://push.example/b", %{"badge" => 1}, _}
    end
  end

  describe "state/1" do
    setup %{user: user} do
      %{ticket: ticket_fixture() |> join_ticket!(user)}
    end

    # A stuck ticket and an approval: the tag in what is pushed is the tag the read lists, because
    # it is one function that builds both.
    test "lists the tag each kind of push carries", %{user: user, ticket: ticket} do
      {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))

      stuck = stuck!(ticket)
      approving = ticket_fixture(%{project: Forge.Projects.get!(ticket.project_id)})

      {:ok, _} =
        Repo.update(
          Ecto.Changeset.change(Forge.Tickets.get!(approving.id),
            pending_transition: %{
              "from" => "refining",
              "to" => "planning",
              "outcome" => nil,
              "approve" => ["refinement.md"]
            }
          )
        )

      for item <- Enum.filter(Queue.items(user), &Queue.waiting?/1) do
        Push.waiting(item)
        Push.flush()

        assert_receive {:push, _, %{"tag" => tag, "item" => true}, _}
        assert tag in Push.state(user).tags
      end

      assert %{count: 2, tags: tags} = Push.state(user)
      assert Enum.sort(tags) == Enum.sort(["stuck-#{stuck.id}", "approval-#{approving.id}"])
    end

    test "an answered or cancelled item's tag is gone", %{user: user, ticket: ticket} do
      stuck!(ticket)
      assert %{count: 1, tags: ["stuck-" <> _]} = Push.state(user)

      {:ok, _} =
        Repo.update(Ecto.Changeset.change(Forge.Tickets.get!(ticket.id), status: :active))

      assert Push.state(user) == %{count: 0, tags: []}
    end

    test "an assumption's tag is never listed", %{user: user, ticket: ticket} do
      job = job_fixture(%{ticket: ticket})

      {:ok, _version} =
        Forge.Artifacts.record_version(ticket.id, "refinement.md", :document, {:job, job.id}, %{
          content:
            "---\noutcome: done\n---\n\n```question\nkey: naming\ntext: Which?\n" <>
              "options: [{label: a, detail: About a}, {label: b, detail: About b}]\n" <>
              "blocking: false\nassumption: a\n```\n"
        })

      assert Enum.any?(Queue.items(user), &(&1.kind == :assumption))
      assert Push.state(user) == %{count: 0, tags: []}
    end

    test "two members of a project with different queues are told different things", %{
      user: user,
      ticket: ticket
    } do
      other = user_fixture()
      join!(Forge.Projects.get!(ticket.project_id), other)

      mine = ticket_fixture() |> join_ticket!(user)
      stuck!(mine)

      assert %{count: 1, tags: [tag]} = Push.state(user)
      assert tag == "stuck-#{mine.id}"
      assert Push.state(other) == %{count: 0, tags: []}
    end

    test "a node admin's count includes the accounts waiting, and no tag for them", %{
      ticket: ticket
    } do
      admin = node_admin_fixture()
      join!(Forge.Projects.get!(ticket.project_id), admin)
      _pending = pending_user_fixture()
      stuck!(ticket)

      assert %{count: 2, tags: [_one]} = Push.state(admin)
    end

    # 300 tickets, each read by its own queries: a loaded machine took more than ExUnit's 60 s.
    @tag timeout: 300_000
    test "several hundred waiting items are all listed", %{user: user, ticket: ticket} do
      project = Forge.Projects.get!(ticket.project_id)
      for _ <- 1..300, do: stuck!(ticket_fixture(%{project: project}))

      assert %{count: 300, tags: tags} = Push.state(user)
      assert length(tags) == 300
      assert tags == Enum.uniq(tags)
    end
  end

  describe "the watch" do
    setup %{user: user} do
      {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
      %{ticket: ticket_fixture() |> join_ticket!(user)}
    end

    # Once when it starts waiting — not again every time the ticket's row changes while it
    # waits — and again if it stops and starts again.
    test "pushes a ticket once each time it starts waiting", %{ticket: ticket} do
      seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}

      stuck!(ticket)
      seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}

      # Its row moving while it waits — what it has spent, say — is not it starting to wait.
      {:ok, _ticket} =
        Repo.update(
          Ecto.Changeset.change(Forge.Tickets.get!(ticket.id),
            usage: 300_000,
            updated_at: DateTime.add(DateTime.utc_now(:second), 60)
          )
        )

      seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}

      {:ok, active} =
        Repo.update(Ecto.Changeset.change(Forge.Tickets.get!(ticket.id), status: :active))

      seen = Push.Watch.changed(seen, active.id)
      stuck!(active)
      _seen = Push.Watch.changed(seen, active.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}
    end

    # What was waiting when the node started is not news: a restart does not push the queue.
    test "takes what already waits as seen when it starts", %{ticket: ticket} do
      stuck!(ticket)
      start_server!(Push.Watch)
      # Read the queue before anything changes: what waits when it starts is seen.
      Push.Watch.sync()

      Forge.Events.notify(ticket.id)
      Push.Watch.sync()
      Push.flush()

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end

    # A question's key is unique only within its document: two documents asking with the same
    # key are two questions, and each is pushed.
    test "pushes the same key asked by two documents as two questions", %{ticket: ticket} do
      job = job_fixture(%{ticket: ticket})

      ask = fn doc ->
        {:ok, _version} =
          Forge.Artifacts.record_version(ticket.id, doc, :document, {:job, job.id}, %{
            content:
              "---\noutcome: done\n---\n\n```question\nkey: backend\ntext: Which one?\n" <>
                "options: [{label: a, detail: About a}, {label: b, detail: About b}]\nblocking: true\n```\n"
          })
      end

      ask.("refinement.md")
      seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Question on " <> _}, _opts}

      ask.("plan.md")
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Question on " <> _}, _opts}
    end

    # A wait is its kind and what it waits at, so the same kind waiting at something else is
    # a new wait: stuck in the next state, another question in the same document, another
    # transition held for approval.
    test "pushes a ticket stuck again in another state", %{ticket: ticket} do
      stuck = stuck!(ticket)
      seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}

      {:ok, _ticket} = Repo.update(Ecto.Changeset.change(stuck, state: "planning"))
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}
    end

    test "pushes a new question in a document it has pushed one from", %{ticket: ticket} do
      job = job_fixture(%{ticket: ticket})

      ask = fn keys ->
        blocks =
          for key <- keys,
              do:
                "```question\nkey: #{key}\ntext: Which #{key}?\noptions: [{label: a, detail: About a}, {label: b, detail: About b}]\n" <>
                  "blocking: true\n```\n"

        {:ok, _version} =
          Forge.Artifacts.record_version(ticket.id, "refinement.md", :document, {:job, job.id}, %{
            content: "---\noutcome: done\n---\n\n" <> Enum.join(blocks, "\n")
          })
      end

      ask.(["backend"])
      seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"body" => "Which backend?"}, _opts}

      ask.(["backend", "frontend"])
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"body" => "Which frontend?"}, _opts}
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end

    test "pushes another transition held for approval", %{ticket: ticket} do
      pend = fn to ->
        {:ok, _ticket} =
          Repo.update(
            Ecto.Changeset.change(Forge.Tickets.get!(ticket.id),
              pending_transition: %{
                "from" => "refining",
                "to" => to,
                "outcome" => nil,
                "approve" => ["refinement.md"]
              }
            )
          )
      end

      pend.("planning")
      seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Approval on " <> _}, _opts}

      pend.("done")
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"body" => body}, _opts}
      assert body =~ "to done"
    end

    # A ticket on hold pushes nothing, and neither does its release (`Push.Watch` @moduledoc): the
    # person releasing it knows. Started, so that its decisions are read at all.
    defp started!(ticket) do
      job = job_fixture(%{ticket: ticket})
      Repo.update!(Ecto.Changeset.change(job, started_at: DateTime.utc_now(:second)))
    end

    defp hold!(ticket),
      do: Repo.update!(Ecto.Changeset.change(ticket, held_at: DateTime.utc_now(:second)))

    defp release!(ticket), do: Repo.update!(Ecto.Changeset.change(ticket, held_at: nil))

    test "a decision that arises while held is not pushed, nor at the release", %{ticket: ticket} do
      started!(ticket)
      seen = Push.Watch.changed(%{}, ticket.id)

      hold!(ticket)
      seen = Push.Watch.changed(seen, ticket.id)
      stuck!(Forge.Tickets.get!(ticket.id))
      seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}

      release!(Forge.Tickets.get!(ticket.id))
      seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}

      # Seen, so another read of the same wait is quiet too; and it is not forgotten: a ticket
      # that stops waiting and starts again after the release is pushed.
      seen = Push.Watch.changed(seen, ticket.id)

      {:ok, active} =
        Repo.update(Ecto.Changeset.change(Forge.Tickets.get!(ticket.id), status: :active))

      seen = Push.Watch.changed(seen, ticket.id)
      stuck!(active)
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}
    end

    # The release that itself takes the ticket into a human state — a transition the hold deferred —
    # arrives at one read as the release and the wait together: only the mark `:held` in what was
    # seen says that this read is the first after the hold, and the wait it finds is not news.
    test "a release that is itself the start of a wait pushes nothing", %{ticket: ticket} do
      started!(ticket)
      hold!(ticket)
      seen = Push.Watch.changed(%{}, ticket.id)

      released = release!(Forge.Tickets.get!(ticket.id))
      stuck!(released)
      seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}

      # Seen from then on: another read of the same wait is quiet, and the mark is gone.
      assert seen[ticket.id] == MapSet.new([{:stuck, ticket.state}])
    end

    # The hold and a wait reach the watch in one read, with nothing seen before: no `:held` mark has
    # been planted yet, so only the ticket being held now says this is not news.
    test "a ticket already held when first read pushes nothing", %{ticket: ticket} do
      started!(ticket)
      stuck!(ticket)
      hold!(Forge.Tickets.get!(ticket.id))

      _seen = Push.Watch.changed(%{}, ticket.id)
      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end

    # A restart while it is held seeds it marked, even with nothing waiting: the first read after
    # is the release, and brings a wait the seed did not see.
    test "a watch seeded while a ticket is held takes a wait that comes with the release as seen",
         %{ticket: ticket} do
      started!(ticket)
      hold!(ticket)

      start_server!(Push.Watch)
      Push.Watch.sync()

      released = release!(Forge.Tickets.get!(ticket.id))
      stuck!(released)
      Forge.Events.notify(ticket.id)
      Push.Watch.sync()
      Push.flush()

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end

    # Closed while held, it has nothing to release: its entry is dropped like any ticket's with
    # nothing waiting, and not kept for the length of the node's life.
    test "a ticket cancelled while held is not kept in what is seen", %{ticket: ticket} do
      started!(ticket)
      hold!(ticket)
      seen = Push.Watch.changed(%{}, ticket.id)
      assert Map.has_key?(seen, ticket.id)

      Repo.update!(Ecto.Changeset.change(Forge.Tickets.get!(ticket.id), status: :cancelled))

      refute Map.has_key?(Push.Watch.changed(seen, ticket.id), ticket.id)
    end

    test "something that starts waiting after the release pushes as usual", %{ticket: ticket} do
      started!(ticket)
      hold!(ticket)
      seen = Push.Watch.changed(%{}, ticket.id)
      assert seen[ticket.id] == MapSet.new([:held])

      release!(Forge.Tickets.get!(ticket.id))
      seen = Push.Watch.changed(seen, ticket.id)
      refute Map.has_key?(seen, ticket.id)

      stuck!(Forge.Tickets.get!(ticket.id))
      _seen = Push.Watch.changed(seen, ticket.id)
      Push.flush()
      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}
    end

    test "a watch started while a ticket is held does not push it at the release", %{
      ticket: ticket
    } do
      started!(ticket)
      stuck!(ticket)
      hold!(Forge.Tickets.get!(ticket.id))

      start_server!(Push.Watch)
      Push.Watch.sync()

      release!(Forge.Tickets.get!(ticket.id))
      Forge.Events.notify(ticket.id)
      Push.Watch.sync()
      Push.flush()

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}
    end

    test "a reply of a held step conversation pushes nothing", %{ticket: ticket} do
      chat = chat_fixture(%{ticket_id: ticket.id, state: ticket.state, ticket: ticket})
      hold!(ticket)

      :ok =
        Forge.Jobs.record_harness_event(chat.id, %{
          type: "job.harness.text",
          payload: %{text: "well?"}
        })

      {:ok, _chat} =
        Forge.Conversations.record_turn(chat, %{
          "turn" => 1,
          "harness" => %{
            "turns" => 1,
            "usage" => 2_000,
            "cost_usd" => 0.01,
            "subtype" => "success"
          }
        })

      Push.flush()
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:push, _endpoint, _payload, _opts}, 300
    end

    # A ticket that cannot be read leaves what is seen as it was, so the next change looks again,
    # rather than the watch crashing and starting over with everything taken as seen.
    test "leaves what is seen alone when a ticket cannot be read" do
      seen = %{"elsewhere" => MapSet.new([{:stuck, "refining"}])}

      assert capture_log(fn ->
               assert Push.Watch.changed(seen, "not-a-ticket-id") == seen
             end) =~ "could not read ticket"
    end

    # The watch is on the global topic, where a project conversation's changes are announced
    # under no ticket, and it starts on a node whose queue has project conversations in it.
    test "starts beside a waiting project conversation and ignores changes under no ticket" do
      chat = chat_fixture(%{project: project_fixture()})

      :ok =
        Forge.Jobs.record_harness_event(chat.id, %{
          type: "job.harness.text",
          payload: %{text: "Done."}
        })

      {:ok, _chat} =
        Forge.Conversations.record_turn(chat, %{
          "turn" => 1,
          "harness" => %{
            "turns" => 1,
            "usage" => 2_000,
            "cost_usd" => 0.01,
            "subtype" => "success"
          }
        })

      assert Enum.any?(Forge.Queue.items(), &(&1.kind == :chat and &1.ticket == nil))

      pid = start_server!(Push.Watch)
      Push.Watch.sync()

      # Filtered before any work: not a ticket read that fails and says so in the log.
      refute capture_log(fn ->
               Forge.Events.notify(nil)
               Push.Watch.sync()
             end) =~ "push watch"

      assert Process.alive?(pid)
      assert %{seen: %{}} = :sys.get_state(pid)
    end

    test "hears a ticket change and pushes what started waiting", %{ticket: ticket} do
      start_server!(Push.Watch)
      # Read the queue before anything changes: what waits when it starts is seen.
      Push.Watch.sync()

      stuck!(ticket)
      Forge.Events.notify(ticket.id)
      Push.Watch.sync()
      Push.flush()

      assert_receive {:push, _endpoint, %{"title" => "Stuck: " <> _}, _opts}
    end
  end

  test "the digest summarises the queue and stays silent when it is empty", %{user: user} do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    assert :empty = Push.digest()
    Push.flush()
    # to be converted: a refute_receive window, which the test does not drive
    refute_receive {:push, _, _, _}

    ticket = ticket_fixture() |> join_ticket!(user)

    {:ok, _} =
      Repo.update(
        Forge.Tickets.Ticket.progress_changeset(ticket, %{
          state: ticket.state,
          status: :stuck,
          usage: ticket.usage
        })
      )

    assert :ok = Push.digest()
    Push.flush()

    assert_receive {:push, "https://push.example/a",
                    %{"title" => "forge: 1 waiting on you", "body" => "1 stuck", "url" => "/"},
                    opts}

    assert opts[:topic] == "digest"
    assert opts[:ttl] == 43_200
  end

  test "the digest is sent when one reader has something, even if another has nothing", %{
    user: user
  } do
    # `any?` and not `all?`: two people subscribe, one has a queue and one does not. Answering
    # `:empty` because somebody's queue was empty would silence the person who had work waiting.
    idle = user_fixture()
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/busy"))
    {:ok, _} = Push.subscribe(idle, browser_subscription("https://push.example/idle"))

    ticket = ticket_fixture() |> join_ticket!(user)

    {:ok, _} =
      Repo.update(
        Forge.Tickets.Ticket.progress_changeset(ticket, %{
          state: ticket.state,
          status: :stuck,
          usage: ticket.usage
        })
      )

    assert :ok = Push.digest()
    Push.flush()

    assert_receive {:push, "https://push.example/busy", _payload, _opts}
    # to be converted: a refute_receive window, which the test does not drive
    refute_receive {:push, "https://push.example/idle", _payload, _opts}
  end

  test "a suspended member's device stops receiving", %{user: user} do
    admin = node_admin_fixture()
    ticket = ticket_fixture() |> join_ticket!(user)
    suspended = member_fixture(Forge.Projects.get!(ticket.project_id), :member)

    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/active"))
    {:ok, _} = Push.subscribe(suspended, browser_subscription("https://push.example/suspended"))
    {:ok, _} = Forge.Accounts.suspend_user(suspended, admin)

    assert :ok = Push.waiting(question(ticket, "backend", "Which backend?"))
    Push.flush()

    # Suspension refuses sessions and tokens. A phone that keeps buzzing with questions about a
    # project the account can no longer open is the same access wearing a different hat.
    assert_receive {:push, "https://push.example/active", _payload, _opts}
    # to be converted: a refute_receive window, which the test does not drive
    refute_receive {:push, "https://push.example/suspended", _payload, _opts}
  end

  test "unsubscribing removes your own device and nobody else's" do
    mine = user_fixture()
    theirs = user_fixture()
    endpoint = "https://push.example/shared-endpoint"

    {:ok, _} = Push.subscribe(mine, browser_subscription(endpoint))
    {:ok, _} = Push.subscribe(theirs, browser_subscription(endpoint))

    :ok = Push.unsubscribe(mine, endpoint)

    # Two people can hold the same endpoint string, and the delete matches on user *and*
    # endpoint. Matching on either would let one person unsubscribe another's phone.
    endpoints = Enum.map(Push.subscriptions(), &{&1.user_id, &1.endpoint})
    refute {mine.id, endpoint} in endpoints
    assert {theirs.id, endpoint} in endpoints
  end

  # The fan-out is a read like any other, and it was the one that reached every device on the
  # node. A blocking question goes to the phones that can answer it: a person who is not in the
  # project cannot open the ticket the notification links to.
  test "a blocking question reaches members only", %{user: user} do
    ticket = ticket_fixture() |> join_ticket!(user)

    # A member of *another* project, not a member of nothing. An outsider with no membership at
    # all is excluded by the join itself, so the project filter could be deleted and this test
    # would still pass — which is exactly what a mutation run found.
    outsider = member_fixture(project_fixture(), :admin)

    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/member"))
    {:ok, _} = Push.subscribe(outsider, browser_subscription("https://push.example/outsider"))

    assert :ok = Push.waiting(question(ticket, "backend", "Which backend?"))
    Push.flush()

    assert_receive {:push, "https://push.example/member", _payload, _opts}
    # to be converted: a refute_receive window, which the test does not drive
    refute_receive {:push, "https://push.example/outsider", _payload, _opts}
  end

  # A proposal is not a queue item — it blocks nothing — so this is the one place a person is
  # told about one without opening a project page. Without it a proposal nobody looks at is a
  # proposal nobody decides, and the backlog an agent reads keeps offering it back for ever.
  test "the digest counts open proposals, and says they are not waiting on you", %{user: user} do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))

    # The digest counts a reader's own projects, so the proposal has to be in one of them.
    job = job_fixture()
    join!(Forge.Projects.get!(job.project_id), user)
    version = proposal_fixture(%{job: job})

    assert :ok = Push.digest()
    Push.flush()

    # "proposed", not "waiting on you": the queue's promise is that you can reach the end of it,
    # and a proposal was never in it.
    assert_receive {:push, "https://push.example/a",
                    %{"title" => "forge: 1 proposed", "body" => "1 proposed"}, _opts}

    {:ok, _} = Forge.Proposals.decline(version.id, user.id, nil)

    assert :empty = Push.digest()
  end

  # A non-blocking question an agent carried on from: the digest is how it reaches somebody who
  # has not opened its ticket, and it is not waiting on them — so never in "waiting on you".
  defp assume(ticket) do
    {:ok, _version} =
      Forge.Artifacts.record_version(ticket.id, "plan.md", :document, :system, %{
        content: """
        ---
        outcome: done
        ---
        # Plan

        ```question
        key: naming
        text: What is the table called?
        options: [{label: scores, detail: About scores, recommended: true}, {label: highscores, detail: About highscores}]
        blocking: false
        assumption: scores
        ```
        """
      })
  end

  test "the digest counts open assumptions, and says they are not waiting on you", %{
    user: user
  } do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    ticket = ticket_fixture() |> join_ticket!(user)
    assume(ticket)

    assert :ok = Push.digest()
    Push.flush()

    assert_receive {:push, "https://push.example/a",
                    %{"title" => "forge: 1 assumed", "body" => "1 assumed"}, _opts}

    {:ok, _ticket} = Forge.Operator.answer(ticket, user, "naming", %{choice: "highscores"})

    assert :empty = Push.digest()
  end

  test "what is waiting, what was assumed and what is proposed are counted apart", %{user: user} do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))
    ticket = ticket_fixture() |> join_ticket!(user)

    {:ok, _} =
      Repo.update(
        Forge.Tickets.Ticket.progress_changeset(ticket, %{
          state: ticket.state,
          status: :stuck,
          usage: ticket.usage
        })
      )

    assume(ticket)
    proposal_fixture(%{job: job_fixture(%{ticket: ticket})})

    assert :ok = Push.digest()
    Push.flush()

    assert_receive {:push, "https://push.example/a",
                    %{"title" => "forge: 1 waiting on you", "body" => body}, _opts}

    assert body == "1 stuck, 1 assumed, 1 proposed"
  end

  test "a queue item and a proposal are counted separately in one digest", %{user: user} do
    {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/a"))

    ticket = ticket_fixture() |> join_ticket!(user)

    {:ok, _} =
      Repo.update(
        Forge.Tickets.Ticket.progress_changeset(ticket, %{
          state: ticket.state,
          status: :stuck,
          usage: ticket.usage
        })
      )

    proposal_fixture(%{job: job_fixture(%{ticket: ticket})})

    assert :ok = Push.digest()
    Push.flush()

    assert_receive {:push, "https://push.example/a",
                    %{"title" => "forge: 1 waiting on you", "body" => body}, _opts}

    assert body =~ "1 stuck"
    assert body =~ "1 proposed"
  end

  # A snooze is the person's alone (`docs/design/ui.md` § Snoozing): the badge, the tags the device
  # keeps notifications by and the digest leave the item out for them and for nobody else.
  describe "what a person snoozed" do
    setup %{user: user} do
      ticket = ticket_fixture() |> join_ticket!(user)
      stuck!(ticket)
      other = user_fixture()
      join!(Forge.Projects.get!(ticket.project_id), other)
      [item] = Queue.items(user)
      {:ok, 1} = Forge.Operator.snooze(user, item.ref, "forever", nil)
      %{ticket: ticket, other: other}
    end

    test "is in neither the count nor the tags for them, and is for another member", %{
      user: user,
      other: other,
      ticket: ticket
    } do
      assert Push.state(user) == %{count: 0, tags: []}
      assert %{count: 1, tags: ["stuck-" <> id]} = Push.state(other)
      assert id == ticket.id
    end

    test "is not in the digest of the one who snoozed it, and is in the other's", %{
      user: user,
      other: other
    } do
      {:ok, _} = Push.subscribe(user, browser_subscription("https://push.example/mine"))
      {:ok, _} = Push.subscribe(other, browser_subscription("https://push.example/theirs"))

      assert :ok = Push.digest()
      Push.flush()

      assert_received {:push, "https://push.example/theirs", %{"tag" => "digest"}, _opts}
      refute_received {:push, "https://push.example/mine", _, _}
    end
  end
end
