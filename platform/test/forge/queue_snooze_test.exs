defmodule Forge.QueueSnoozeTest do
  @moduledoc """
  A person's snooze of an item of their own queue (`docs/design/ui.md` § Snoozing, ticket 106):
  that it is the snoozer's alone, that it belongs to one wait and not to the ticket, that it ends
  when it should and not otherwise, what it hides and leaves alone, and who may do it.

  The mutations these are aimed at are the guards: resolving the item against the node-wide queue
  instead of the person's own, reading a snooze without the person, dropping the mark from an
  item's reference, and `>` for `>=` in the time check.
  """

  use Forge.DataCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures
  import Forge.ForgeFixtures

  alias Ecto.Multi
  alias Forge.{Events, Operator, Projects, Queue}
  alias Forge.Queue.{Snooze, Snoozes}

  setup do
    project = project_fixture()
    ticket = ticket_fixture(%{project: project})
    ana = member_fixture(project, :admin)
    ben = member_fixture(project, :member)
    %{project: project, ticket: ticket, ana: ana, ben: ben}
  end

  # What a ticket's own events say: a wait begins with one of these, which is what the reference of
  # an approval, a stuck flag or a review is made of.
  defp mark!(ticket, type \\ "transition.taken") do
    Repo.insert!(%Events.Event{
      type: type,
      actor: %{"kind" => "system", "id" => nil},
      ticket_id: ticket.id,
      project_id: ticket.project_id,
      payload: %{}
    })
  end

  defp approving!(ticket) do
    ticket
    |> Ecto.Changeset.change(
      pending_transition: %{"from" => ticket.state, "to" => "planning", "approve" => []}
    )
    |> Repo.update!()
  end

  defp item(user, kind), do: Enum.find(Queue.items(user), &(&1.kind == kind))

  defp in_an_hour, do: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

  defp snoozed_kinds(user), do: Enum.map(Queue.read(user).snoozed, & &1.kind)

  describe "whose it is" do
    test "the snoozer's queue and count lose the item, another member's do not", ctx do
      approving!(ctx.ticket)
      assert Queue.count(ctx.ana) == 1

      ref = item(ctx.ana, :approval).ref
      assert {:ok, 1} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())

      assert Queue.items(ctx.ana) == []
      assert Queue.count(ctx.ana) == 0
      assert [:approval] = snoozed_kinds(ctx.ana)

      # Every other member's read is exactly what it was.
      assert [%{kind: :approval}] = Queue.items(ctx.ben)
      assert Queue.count(ctx.ben) == 1
      assert Queue.read(ctx.ben).snoozed == []

      # Not the node-wide read, nor the ones a snooze must not change.
      assert [%{kind: :approval}] = Queue.items()
      assert [%{kind: :approval}] = Queue.waiting_on(ctx.ana)
    end

    test "it ends at its time, and the item is back with its own age", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      since = item(ctx.ana, :approval).since
      assert {:ok, 1} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())

      later = DateTime.add(DateTime.utc_now(), 7200)
      assert Queue.read(ctx.ana, now: later).snoozed == []
      assert [%{kind: :approval, since: ^since}] = Queue.read(ctx.ana, now: later).items
    end

    test "until I bring it back lasts, and bringing back ends it at once", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      assert {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      far = DateTime.add(DateTime.utc_now(), 400 * 86_400)
      assert [:approval] = Enum.map(Queue.read(ctx.ana, now: far).snoozed, & &1.kind)

      assert {:ok, 1} = Operator.bring_back(ctx.ana, ref)
      assert [%{kind: :approval}] = Queue.items(ctx.ana)
      assert {:error, :not_snoozed} = Operator.bring_back(ctx.ana, ref)
    end

    test "the choice a ticket's menu offers first is the person's own last, not another's", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())
      {:ok, 1} = Operator.snooze(ctx.ben, ref, "four_hours", in_an_hour())

      # Ben's was made after Ana's, whatever the second the two writes landed in.
      now = DateTime.utc_now(:second)

      Repo.update_all(from(s in Snooze, where: s.user_id == ^ctx.ana.id),
        set: [updated_at: DateTime.add(now, -600)]
      )

      Repo.update_all(from(s in Snooze, where: s.user_id == ^ctx.ben.id), set: [updated_at: now])

      assert Snoozes.last_of(ctx.ana, [ref]) == :hour
      assert Snoozes.last_of(ctx.ben, [ref]) == :four_hours
    end

    test "the choice last made for the item is kept", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "four_hours", in_an_hour())
      {:ok, 1} = Operator.bring_back(ctx.ana, ref)

      assert %{^ref => :four_hours} = Snoozes.last_choices(ctx.ana, [ref])
      assert Snoozes.last_choices(ctx.ben, [ref]) == %{}
    end
  end

  describe "one wait, one reference" do
    test "an approval asked again is a new item and is not snoozed", ctx do
      mark!(ctx.ticket, "approval.requested")
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      assert Queue.items(ctx.ana) == []

      # Decided, then asked for again: the ticket's latest beginning of a wait moved.
      mark!(ctx.ticket, "approval.requested")
      assert [%{kind: :approval, ref: new}] = Queue.items(ctx.ana)
      assert new != ref
    end

    test "a hold, a release and a retitle leave the reference alone", ctx do
      mark!(ctx.ticket)
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref

      ticket = Repo.reload!(ctx.ticket)
      held = ticket |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second)) |> Repo.update!()
      assert Queue.items(ctx.ana) == []

      held |> Ecto.Changeset.change(held_at: nil, title: "Another title") |> Repo.update!()
      assert [%{ref: ^ref}] = Queue.items(ctx.ana)
    end

    test "a hold outranks a snooze: the snooze's time keeps running through it", ctx do
      mark!(ctx.ticket)
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      ticket = Repo.reload!(ctx.ticket)
      held = ticket |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second)) |> Repo.update!()

      # Held: not an item, and not snoozable either, as the hold's group lists it.
      assert Queue.items(ctx.ana) == []
      assert {:error, :not_waiting} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())

      held |> Ecto.Changeset.change(held_at: nil) |> Repo.update!()
      assert [:approval] = snoozed_kinds(ctx.ana)
    end

    test "a newer version of a document with questions is a new item", ctx do
      job = job_fixture(%{ticket: ctx.ticket})

      ask = fn ->
        {:ok, version} =
          Forge.Artifacts.record_version(
            ctx.ticket.id,
            "refinement.md",
            :document,
            {:job, job.id},
            %{
              content: """
              ---
              outcome: done
              ---
              # R

              ```question
              key: backend#{System.unique_integer([:positive])}
              text: Which?
              options: [{label: a, detail: A, recommended: true}, {label: b, detail: B}]
              blocking: true
              ```
              """
            }
          )

        version
      end

      ask.()
      ref = item(ctx.ana, :question).ref
      assert ref =~ "questions:"
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      assert Queue.items(ctx.ana) == []

      Repo.delete_all(Forge.Artifacts.Question)
      ask.()
      assert [%{kind: :question, ref: new}] = Queue.items(ctx.ana)
      assert new != ref
    end

    test "an assumption is never snoozed, and never rides along with its document's question",
         ctx do
      job = job_fixture(%{ticket: ctx.ticket})

      record = fn body ->
        {:ok, version} =
          Forge.Artifacts.record_version(
            ctx.ticket.id,
            "refinement.md",
            :document,
            {:job, job.id},
            %{content: "---\noutcome: done\n---\n# R\n\n" <> body}
          )

        version
      end

      assumed = """
      ```question
      key: naming
      text: Which naming?
      options: [{label: a, detail: A, recommended: true}, {label: b, detail: B}]
      blocking: false
      assumption: went with a
      ```
      """

      blocking = """
      ```question
      key: backend
      text: Which?
      options: [{label: a, detail: A, recommended: true}, {label: b, detail: B}]
      blocking: true
      ```
      """

      # A document with only an assumption has nothing to snooze.
      record.(assumed)
      ref = item(ctx.ana, :assumption).ref
      assert {:error, :not_waiting} = Operator.snooze(ctx.ana, ref, "forever", nil)
      assert Repo.aggregate(Snooze, :count) == 0

      # With a blocking question in the same document, snoozing the document leaves the assumption
      # where it was: awake, and still not waiting on anyone.
      Repo.delete_all(Forge.Artifacts.Question)
      record.(blocking <> "\n" <> assumed)
      {:ok, 1} = Operator.snooze(ctx.ana, item(ctx.ana, :question).ref, "forever", nil)

      assert [:question] = snoozed_kinds(ctx.ana)
      assert [:assumption] = Enum.map(Queue.read(ctx.ana).items, & &1.kind)
    end

    test "a reference that names nothing is refused", ctx do
      assert {:error, :not_waiting} = Operator.snooze(ctx.ana, "questions:nope", "forever", nil)
    end
  end

  describe "who may" do
    test "an item of a project the person does not reach is refused like one not waiting", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      outsider = member_fixture(project_fixture(), :admin)

      assert {:error, :not_waiting} = Operator.snooze(outsider, ref, "forever", nil)
      assert Queue.read(ctx.ana).snoozed == []
      assert [%{kind: :approval}] = Queue.items(ctx.ana)
    end

    test "an item decided between drawing and choosing is refused, and nothing is saved", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      Repo.reload!(ctx.ticket) |> Ecto.Changeset.change(pending_transition: nil) |> Repo.update!()

      assert {:error, :not_waiting} = Operator.snooze(ctx.ana, ref, "forever", nil)
      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "a time that is not in the future is refused, and nothing is saved", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      past = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.to_iso8601()

      assert {:error, :bad_time} = Operator.snooze(ctx.ana, ref, "picked", past)
      assert {:error, :bad_time} = Operator.snooze(ctx.ana, ref, "picked", "nonsense")
      assert {:error, :bad_time} = Operator.snooze(ctx.ana, ref, "picked", nil)
      assert {:error, :bad_choice} = Operator.snooze(ctx.ana, ref, "next-week", in_an_hour())
      assert {:error, :not_waiting} = Operator.snooze(ctx.ana, 42, "forever", nil)
      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "an unapproved or suspended person is refused", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      pending = pending_user_fixture()
      assert {:error, :forbidden} = Operator.snooze(pending, ref, "forever", nil)
    end

    test "bringing back ends the caller's own snooze and not another member's of the same item",
         ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      {:ok, 1} = Operator.snooze(ctx.ben, ref, "forever", nil)

      assert {:ok, 1} = Operator.bring_back(ctx.ana, ref)

      assert [%{kind: :approval}] = Queue.items(ctx.ana)
      assert Queue.items(ctx.ben) == []
      assert [:approval] = snoozed_kinds(ctx.ben)
    end

    # `Operator.bring_back/2` reads what is snoozed before it writes, so the window is the one
    # between the two; the write refuses, and with it the transaction that would log the line.
    test "a bringing back that ended nothing fails its transaction", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      # Another device ended it after the read that offered Bring back.
      Repo.update_all(Snooze, set: [until: DateTime.add(DateTime.utc_now(), -60)])

      assert {:error, :ended, :not_snoozed, _so_far} =
               Multi.new()
               |> Snoozes.put_bring_back(:ended, ctx.ana, ref, DateTime.utc_now())
               |> Repo.transaction()
    end

    test "nobody brings back for someone else", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      assert {:error, :not_snoozed} = Operator.bring_back(ctx.ben, ref)
      assert [:approval] = snoozed_kinds(ctx.ana)
    end
  end

  describe "the ticket's own snooze" do
    test "covers every item of the ticket, resetting one already snoozed, one event each", ctx do
      approving!(ctx.ticket)
      stuck = ticket_fixture(%{project: ctx.project})
      job_fixture(%{ticket: stuck})
      {:ok, _} = Forge.Engine.stick(stuck, "it ran out", :placement)

      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())

      assert {:ok, 1} = Operator.snooze_ticket(ctx.ana, Repo.reload!(ctx.ticket), "forever", nil)
      assert [%{until: nil, choice: :forever}] = Repo.all(from s in Snooze, where: s.ref == ^ref)

      assert {:ok, 1} = Operator.snooze_ticket(ctx.ana, Repo.reload!(stuck), "forever", nil)

      snoozes =
        Events.for_ticket(ctx.ticket.id) |> Enum.filter(&(&1.type == "queue.snoozed"))

      assert length(snoozes) == 2
      assert {:ok, 1} = Operator.bring_back_ticket(ctx.ana, Repo.reload!(ctx.ticket))

      assert {:error, :not_snoozed} =
               Operator.bring_back_ticket(ctx.ana, Repo.reload!(ctx.ticket))
    end

    test "a ticket of a project the person does not reach has nothing to snooze", ctx do
      approving!(ctx.ticket)
      outsider = member_fixture(project_fixture(), :admin)

      assert {:error, :not_waiting} =
               Operator.snooze_ticket(outsider, Repo.reload!(ctx.ticket), "forever", nil)
    end
  end

  describe "what is recorded" do
    test "a snooze and a bringing back are Activity lines of the ticket, in words", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      {:ok, 1} = Operator.bring_back(ctx.ana, ref)

      [snoozed, brought] =
        Events.for_ticket(ctx.ticket.id)
        |> Enum.filter(&(&1.type in ["queue.snoozed", "queue.brought_back"]))

      assert snoozed.actor == %{"kind" => "user", "id" => ctx.ana.id}

      assert Events.summary(snoozed) ==
               "snoozed the approval in their queue until they bring it back"

      assert Events.summary(brought) == "brought back the approval"

      me = ctx.ana.id

      assert Forge.Queue.Words.line(snoozed, me, %{}) ==
               "you snoozed the approval in your queue until you bring it back"

      assert Forge.Queue.Words.line(snoozed, ctx.ben.id, %{me => "ana@example.com"}) ==
               "ana@example.com snoozed the approval in their queue until they bring it back"
    end

    test "nothing is recorded when a snooze runs out or the item stops waiting", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "hour", in_an_hour())
      before = Repo.aggregate(Events.Event, :count)

      Repo.reload!(ctx.ticket) |> Ecto.Changeset.change(pending_transition: nil) |> Repo.update!()
      assert Queue.read(ctx.ana, now: DateTime.add(DateTime.utc_now(), 7200)).snoozed == []
      assert Repo.aggregate(Events.Event, :count) == before
    end

    test "a snooze is never in Since you last looked", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      refute Enum.any?(
               Forge.Tickets.Views.events_since(ctx.ticket.id, nil, 50),
               &(&1.type in ["queue.snoozed", "queue.brought_back"])
             )
    end
  end

  describe "what a snooze hides" do
    test "the badge's count and tags and the digest, for the snoozer only", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      assert %{count: 1, tags: [_]} = Forge.Push.state(ctx.ana)

      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      assert %{count: 0, tags: []} = Forge.Push.state(ctx.ana)
      assert %{count: 1, tags: [_]} = Forge.Push.state(ctx.ben)
    end

    test "the projects page's count and first waiting", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      [mine] = Projects.summaries(ctx.ana) |> Enum.filter(&(&1.project.id == ctx.project.id))
      [theirs] = Projects.summaries(ctx.ben) |> Enum.filter(&(&1.project.id == ctx.project.id))
      assert mine.waiting == 0
      assert theirs.waiting == 1
    end
  end

  describe "the accounts item" do
    test "it grows and stays snoozed, ends with the last account, and a new one is new" do
      admin = node_admin_fixture()
      pending = pending_user_fixture()

      assert Queue.count(admin) == 1
      assert {:ok, 1} = Operator.snooze(admin, Queue.accounts_ref(), "forever", nil)
      assert Queue.count(admin) == 0
      assert %{accounts: %{count: 1, snooze: %Snooze{}}} = Queue.read(admin)

      # Another account starts waiting: the same item, still snoozed.
      other = pending_user_fixture()
      assert %{accounts: %{count: 2, snooze: %Snooze{}}} = Queue.read(admin)
      assert Queue.count(admin) == 0

      # The last one decided ends it, so the next to arrive is not snoozed.
      {:ok, _} = Forge.Accounts.approve_user(pending, admin)
      assert %{accounts: %{snooze: %Snooze{}}} = Queue.read(admin)
      {:ok, _} = Forge.Accounts.approve_user(other, admin)
      assert Repo.aggregate(Snooze, :count) == 0

      _third = pending_user_fixture()
      assert Queue.count(admin) == 1
    end

    test "a page left open after a demotion cannot write the accounts snooze" do
      one = node_admin_fixture()
      two = node_admin_fixture()
      pending_user_fixture()
      # The struct a page mounted with, from before the demotion.
      stale = two

      {:ok, _} = Forge.Accounts.set_node_admin(two, one, false)

      assert {:error, :not_waiting} =
               Operator.snooze(stale, Queue.accounts_ref(), "forever", nil)

      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "someone who is not a node admin has no such item", ctx do
      pending_user_fixture()

      assert {:error, :not_waiting} =
               Operator.snooze(ctx.ana, Queue.accounts_ref(), "forever", nil)
    end
  end

  describe "losing access ends it" do
    test "removing the member forgets their snoozes, and adding them back revives nothing", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ben, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ben, ref, "forever", nil)
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      :ok = Projects.remove_member(ctx.project, ctx.ben, ctx.ana)
      assert Repo.all(from s in Snooze, select: s.user_id) == [ctx.ana.id]

      join!(ctx.project, ctx.ben, :member)
      assert [%{kind: :approval}] = Queue.items(ctx.ben)
    end

    test "losing one project forgets that project's snoozes and not another's", ctx do
      other = project_fixture()
      join!(other, ctx.ben, :member)
      other_ticket = ticket_fixture(%{project: other})
      approving!(ctx.ticket)
      approving!(other_ticket)

      for kept <- Queue.items(ctx.ben) do
        {:ok, 1} = Operator.snooze(ctx.ben, kept.ref, "forever", nil)
      end

      assert Repo.aggregate(Snooze, :count) == 2

      :ok = Projects.remove_member(ctx.project, ctx.ben, ctx.ana)

      assert [%Snooze{project_id: kept_in}] = Repo.all(Snooze)
      assert kept_in == other.id
    end

    test "suspending the person forgets every snooze they have", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ben, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ben, ref, "forever", nil)
      admin = node_admin_fixture()

      {:ok, _} = Forge.Accounts.suspend_user(ctx.ben, admin)
      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "revoking node admin forgets the accounts snooze only" do
      one = node_admin_fixture()
      two = node_admin_fixture()
      pending_user_fixture()
      {:ok, 1} = Operator.snooze(two, Queue.accounts_ref(), "forever", nil)

      {:ok, _} = Forge.Accounts.set_node_admin(two, one, false)
      assert Repo.aggregate(Snooze, :count) == 0
    end
  end

  describe "the sweep" do
    test "deletes snoozes of items that stopped waiting and keeps the rest", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      assert Snoozes.sweep() == 0

      Repo.reload!(ctx.ticket) |> Ecto.Changeset.change(pending_transition: nil) |> Repo.update!()
      assert Snoozes.sweep() == 1
      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "keeps the rows of a held ticket", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      Repo.reload!(ctx.ticket)
      |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert Snoozes.sweep() == 0
      assert Repo.aggregate(Snooze, :count) == 1
    end

    test "deletes the rows of a held ticket that was then cancelled, which keeps its hold", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)

      Repo.reload!(ctx.ticket)
      |> Ecto.Changeset.change(held_at: DateTime.utc_now(:second), status: :cancelled)
      |> Repo.update!()

      assert Snoozes.sweep() == 1
      assert Repo.aggregate(Snooze, :count) == 0
    end

    test "the daily process sweeps and schedules the next", ctx do
      approving!(ctx.ticket)
      ref = item(ctx.ana, :approval).ref
      {:ok, 1} = Operator.snooze(ctx.ana, ref, "forever", nil)
      Repo.reload!(ctx.ticket) |> Ecto.Changeset.change(pending_transition: nil) |> Repo.update!()

      # Called as the process would, in the test's own: it registers a name, which no test may.
      assert {:noreply, nil} = Forge.Queue.Snoozes.Sweeper.handle_info(:sweep, nil)
      assert Repo.aggregate(Snooze, :count) == 0
    end
  end
end
