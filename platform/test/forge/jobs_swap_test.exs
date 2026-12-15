defmodule Forge.Jobs.SwapTest do
  @moduledoc """
  `Forge.Jobs.Swap`: moving a running job to another credential of its project's pool in place
  (`docs/design/credentials.md` § Swapping a credential in place), against a real database. The
  question each test asks is what is recorded and what is answered, for a request a worker's word
  alone could not make true.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Conversations, Credentials, Events, FakeWorker, Jobs, Tickets}
  alias Forge.Jobs.{Job, Run, Swap}

  setup do
    repo = seeded_repo()

    {:ok, project} =
      register_owned!(%{name: "game-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)

    # Two credentials in the pool, so that one can be left and one moved to.
    first = pool!(project, credential_fixture(user))
    second = pool!(project, credential_fixture(user))

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))
    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    worker = FakeWorker.connect()
    {:ok, ticket} = Tickets.admit(project, %{title: "x"}, {:user, user.id})
    job = hd(Jobs.for_ticket(ticket.id))
    assignment = FakeWorker.assign(job, worker)
    job = Jobs.get!(job.id)

    %{
      project: project,
      user: user,
      worker: worker,
      ticket: ticket,
      job: job,
      assignment: assignment,
      on: job.credential_id,
      other: Enum.find([first.id, second.id], &(&1 != job.credential_id))
    }
  end

  defp blocking(extra \\ %{}) do
    Map.merge(
      %{
        "status" => "rejected",
        "resets_at" => System.os_time(:second) + 3600,
        "rate_limit_type" => "five_hour"
      },
      extra
    )
  end

  defp request(ref, extra \\ %{}) do
    Map.merge(
      %{
        "ref" => ref,
        "rate_limit" => blocking(),
        "harness" => %{"usage" => 5000, "turns" => 3, "session_id" => "sess-42"}
      },
      extra
    )
  end

  defp runs(job),
    do:
      Repo.all(
        from r in Run,
          where: r.job_id == ^job.id,
          order_by: [asc: r.started_at, asc: r.inserted_at]
      )

  defp events(job, type), do: job.id |> Events.for_job() |> Enum.filter(&(&1.type == type))

  defp nothing_recorded?(job) do
    events(job, "job.credential_changed") == [] and events(job, "job.rate_limited") == [] and
      length(runs(job)) == 1
  end

  test "a limited job moves to the free credential of its pool, and everything is recorded once",
       %{job: job, worker: worker, on: on, other: other, ticket: ticket} do
    assert %{"harness" => "claude_code", "kind" => "oauth", "sealed" => sealed} =
             Swap.answer(job.id, worker.id, request("ref-1"))

    assert {:ok, _secret} =
             ForgeCore.Job.Credential.open(
               sealed,
               worker.token_hash,
               job.id
             )

    moved = Jobs.get!(job.id)
    assert moved.credential_id == other
    assert moved.status == :running

    # What the stopped part used is on the job and the ticket at the swap, once.
    assert {moved.usage, moved.turns} == {5000, 3}
    assert Tickets.get!(ticket.id).usage == 5000

    # One run per credential: the old one closed with its own spend, the new one live, same machine.
    assert [old, new] = runs(job)
    assert {old.credential_id, old.usage} == {on, 5000}
    assert %DateTime{} = old.finished_at
    assert {new.credential_id, new.worker_id, new.finished_at} == {other, worker.id, nil}

    # Strictly after: runs are ordered by their start, kept to the second, and the swap here comes in
    # the second the first run began.
    assert DateTime.compare(new.started_at, old.started_at) == :gt
    assert new.usage == 0

    # The report that blocked is on the credential that blocked, naming the run it ended.
    assert [%{payload: %{"credential_id" => ^on, "run_id" => run_id}}] =
             events(job, "job.rate_limited")

    assert run_id == old.id

    assert [%{payload: %{"from" => ^on, "to" => ^other, "request" => "ref-1"}}] =
             events(job, "job.credential_changed")
  end

  # A conversation has no ticket gate (`Forge.Jobs.pending/2` has none): it is moved as a job is.
  test "a conversation is moved too, its ticket's hold being no matter to it", %{
    job: job,
    worker: worker,
    other: other
  } do
    kind!(job, :chat)
    assert %{"sealed" => _} = Swap.answer(job.id, worker.id, request("ref-1"))
    assert Jobs.get!(job.id).credential_id == other
    assert [%{payload: %{"request" => "ref-1"}}] = events(job, "job.credential_changed")
  end

  # The new process numbers its turns from one and its figure from nothing, so what it reports lands
  # on the run it was moved to: a turn recorded against the old run would be a repeat of the first
  # part's (`Forge.Conversations.record_turn/2` is idempotent on job, run and turn).
  test "a conversation's turn after the swap is recorded on the run it moved to", %{
    job: job,
    worker: worker
  } do
    kind!(job, :chat)

    turn = fn usage ->
      %{
        "turn" => 1,
        "commit" => String.duplicate("a", 40),
        "documents" => %{},
        "harness" => %{
          "turns" => 1,
          "usage" => usage,
          "session_id" => "s",
          "subtype" => "success"
        }
      }
    end

    {:ok, _} = Conversations.record_turn(Jobs.get!(job.id), turn.(5000))
    assert Swap.answer(job.id, worker.id, request("ref-1", %{"harness" => %{}}))
    {:ok, _} = Conversations.record_turn(Jobs.get!(job.id), turn.(700))

    assert [old, new] = runs(job)
    assert {old.usage, new.usage} == {5000, 700}
    assert Jobs.get!(job.id).usage == 5700

    assert [first, second] = events(job, "chat.turn")
    assert {first.payload["run_id"], second.payload["run_id"]} == {old.id, new.id}
  end

  # A command is shaped as a workflow job is; a conversation has no state and no spec
  # (`jobs_kind_shape`).
  # A rule of its own on a credential: the lower the number, the better.
  defp prioritise!(user, credential_id, priority) do
    name = "priority-#{priority}-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      Forge.Credentials.Rules.create_rule(user, %{
        "name" => name,
        "kind" => "always",
        "effect" => "priority",
        "priority" => to_string(priority)
      })

    {:ok, set} =
      Forge.Credentials.Rules.create_ruleset(user, %{"name" => name, "rules" => [rule.id]})

    {:ok, _} = Forge.Credentials.Rules.follow(user, credential_id, set.id)
  end

  defp kind!(job, :chat),
    do:
      Repo.update_all(from(j in Job, where: j.id == ^job.id),
        set: [kind: :chat, state: nil, spec: nil]
      )

  defp kind!(job, kind),
    do: Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [kind: kind])

  # The report is the credential's it was made on, which the platform knows: a worker that names
  # another one in its request is not believed.
  test "a credential the worker names in its request is not the one the report is stamped with",
       %{
         job: job,
         worker: worker,
         on: on,
         other: other
       } do
    assert Swap.answer(job.id, worker.id, request("ref-1", %{"credential_id" => other}))

    assert [%{payload: %{"credential_id" => ^on}}] = events(job, "job.rate_limited")
  end

  test "the same request is answered again with the same credential and records nothing twice", %{
    job: job,
    worker: worker,
    other: other
  } do
    first = Swap.answer(job.id, worker.id, request("ref-1"))
    again = Swap.answer(job.id, worker.id, request("ref-1"))

    assert first["harness"] == again["harness"]
    assert {:ok, _} = ForgeCore.Job.Credential.open(again["sealed"], worker.token_hash, job.id)
    assert Jobs.get!(job.id).credential_id == other
    assert length(runs(job)) == 2
    assert length(events(job, "job.credential_changed")) == 1
    assert length(events(job, "job.rate_limited")) == 1
    assert Jobs.get!(job.id).usage == 5000
  end

  test "a request for an older swap is not answered once the job has moved on", %{
    job: job,
    worker: worker,
    project: project,
    user: user,
    on: on,
    other: other
  } do
    # A third credential, so that the job can be moved twice: the one it left first stays limited.
    third = pool!(project, credential_fixture(user))

    # Which of the two free ones the first swap picks is the pick's to say; the second finds the
    # other, the one the job began on and the one it left second being limited.
    assert Swap.answer(job.id, worker.id, request("ref-1"))
    first = Jobs.get!(job.id).credential_id
    assert Swap.answer(job.id, worker.id, request("ref-2"))
    second = Jobs.get!(job.id).credential_id
    assert first != on and second not in [on, first]
    assert second in [third.id, other]

    # The first request, answered again now, is for a credential the job is no longer on, and its
    # run is not the live one: it gets nothing, and nothing is recorded.
    changed = length(events(job, "job.credential_changed"))
    assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
    assert length(events(job, "job.credential_changed")) == changed
    assert length(runs(job)) == 3
  end

  test "a request answered once is answered again while it is the live one", %{
    job: job,
    worker: worker
  } do
    assert Swap.answer(job.id, worker.id, request("ref-1"))

    # The credential it went to is limited too and nothing else is free: the job has not moved on.
    assert Swap.answer(job.id, worker.id, request("ref-2")) == nil
    assert length(events(job, "job.credential_changed")) == 1
    assert Swap.answer(job.id, worker.id, request("ref-1"))
  end

  describe "no credential" do
    test "a report that does not block is not a limit, whatever the worker believes", %{
      job: job,
      worker: worker
    } do
      for report <- [
            blocking(%{"status" => "allowed"}),
            blocking(%{"resets_at" => System.os_time(:second) - 10}),
            blocking(%{"resets_at" => nil}),
            nil
          ] do
        assert Swap.answer(job.id, worker.id, request("ref-x", %{"rate_limit" => report})) ==
                 nil
      end

      assert nothing_recorded?(job)
    end

    # Moving up to a better credential is the pick's, at a start. A swap is not a start: only a
    # report that blocks moves a running job, however good the other credential is.
    test "a report that does not block moves nothing, though a better credential is free", %{
      job: job,
      worker: worker,
      user: user,
      on: on,
      other: other
    } do
      prioritise!(user, on, 5)
      prioritise!(user, other, 0)

      allowed = request("ref-x", %{"rate_limit" => blocking(%{"status" => "allowed"})})
      assert Swap.answer(job.id, worker.id, allowed) == nil

      assert nothing_recorded?(job)
      assert Jobs.get!(job.id).credential_id == on
    end

    test "nothing free in the pool records nothing at all, not even the report", %{
      job: job,
      worker: worker,
      other: other
    } do
      # The other credential is limited too, by a report of its own.
      {:ok, _} =
        Events.append("job.rate_limited", {:job, job.id}, %{
          ticket_id: job.ticket_id,
          job_id: job.id,
          payload: %{
            "credential_id" => other,
            "rate_limit_type" => "five_hour",
            "status" => "rejected",
            "resets_at" => System.os_time(:second) + 3600
          }
        })

      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert Jobs.get!(job.id).credential_id == job.credential_id
      assert length(runs(job)) == 1
      assert events(job, "job.credential_changed") == []
      # Only the one this test wrote: the request's own report was rolled back with the rest.
      assert length(events(job, "job.rate_limited")) == 1
    end

    test "another machine's job is not moved by a machine that is not running it", %{
      job: job,
      project: project
    } do
      stranger = FakeWorker.connect(project: project)
      assert Swap.answer(job.id, stranger.id, request("ref-1")) == nil
      assert nothing_recorded?(job)
    end

    test "a worker below protocol 19 is not asked for, whatever it sends", %{
      job: job,
      worker: worker
    } do
      {:ok, _} = Forge.Workers.update(worker, %{protocol: 18})
      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert nothing_recorded?(job)
    end

    test "a job that has finished is not moved", %{job: job, worker: worker, assignment: a} do
      {:ok, _} = FakeWorker.finish(a, "success", doc: "refinement.md")
      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert events(Jobs.get!(job.id), "job.credential_changed") == []
    end

    test "a job whose ticket is on hold is not moved", %{
      job: job,
      worker: worker,
      ticket: ticket,
      user: user
    } do
      {:ok, _} = Forge.Engine.hold(Tickets.get!(ticket.id), {:user, user.id})
      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert nothing_recorded?(job)
    end

    test "a command has no credential to swap", %{job: job, worker: worker} do
      kind!(job, :command)
      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert nothing_recorded?(job)
    end

    test "a credential taken out of the pool is not moved to", %{
      job: job,
      worker: worker,
      project: project,
      other: other
    } do
      Repo.delete_all(
        from pc in Forge.Credentials.ProjectCredential,
          where: pc.project_id == ^project.id and pc.credential_id == ^other
      )

      assert Swap.answer(job.id, worker.id, request("ref-1")) == nil
      assert nothing_recorded?(job)
    end

    test "a request with no ref, an unknown job or a machine that is not one is not answered", %{
      job: job,
      worker: worker
    } do
      assert Swap.answer(job.id, worker.id, %{"rate_limit" => blocking()}) == nil
      assert Swap.answer(job.id, worker.id, request(String.duplicate("a", 200))) == nil
      assert Swap.answer(Ecto.UUID.generate(), worker.id, request("ref-1")) == nil
      assert Swap.answer("not-a-uuid", worker.id, request("ref-1")) == nil
      assert Swap.answer(job.id, Ecto.UUID.generate(), request("ref-1")) == nil
      assert nothing_recorded?(job)
    end
  end

  describe "what the run that ends after a swap reports" do
    test "its own part only counts, and a result naming a request the platform swapped for counts nothing again",
         %{job: job, worker: worker, assignment: assignment, ticket: ticket, on: on, other: other} do
      assert Swap.answer(job.id, worker.id, request("ref-1"))

      # The worker did not take the answer (its wait ran out): its result is the part it already
      # reported, and carries the ref.
      result =
        FakeWorker.result(assignment, "rate_limited",
          doc: "refinement.md",
          harness: %{"credential_request" => "ref-1", "usage" => 5000, "turns" => 3}
        )

      {:ok, ended} = Jobs.complete(job.id, result)

      assert ended.status == :pending
      assert ended.usage == 5000
      assert Tickets.get!(ticket.id).usage == 5000
      assert [old, new] = runs(job)
      assert {old.credential_id, old.usage} == {on, 5000}
      assert {new.credential_id, new.usage} == {other, 0}
      assert [%DateTime{}, %DateTime{}] = [old.finished_at, new.finished_at]
    end

    test "the run that goes on after a swap adds only what it used, on the new credential", %{
      job: job,
      worker: worker,
      assignment: assignment,
      ticket: ticket,
      on: on,
      other: other
    } do
      assert Swap.answer(job.id, worker.id, request("ref-1"))

      result =
        FakeWorker.result(assignment, "success",
          doc: "refinement.md",
          harness: %{"usage" => 700, "turns" => 2}
        )

      {:ok, ended} = Jobs.complete(job.id, result)

      assert ended.status == :finished
      assert ended.usage == 5700
      assert Tickets.get!(ticket.id).usage == 5700
      assert [old, new] = runs(job)
      assert {old.credential_id, old.usage} == {on, 5000}
      assert {new.credential_id, new.usage} == {other, 700}
    end
  end

  test "the credential left is limited and the one moved to is not, by the pick's own reading", %{
    job: job,
    worker: worker,
    on: on,
    other: other
  } do
    assert Swap.answer(job.id, worker.id, request("ref-1"))
    limited = Credentials.limited([on, other])
    assert Map.has_key?(limited, on)
    refute Map.has_key?(limited, other)
    assert %Job{credential_id: ^other} = Jobs.get!(job.id)
  end

  describe "the credentials topic (ticket 116)" do
    defp announced(acc \\ []) do
      receive do
        {:credentials_changed, ids} -> announced(acc ++ ids)
      after
        0 -> acc
      end
    end

    # `/usage` shows what runs on each credential, so a swap announces both: the one it left and
    # the one it moved to.
    test "a swap announces the credential it left and the one it moved to", %{
      job: job,
      worker: worker,
      on: on,
      other: other
    } do
      :ok = Events.subscribe_credentials()
      announced()

      assert %{"sealed" => _} = Swap.answer(job.id, worker.id, request("ref-1"))

      ids = announced()
      assert on in ids
      assert other in ids
    end

    # A window report arrives as a harness event and changes the credential's windows and, when it
    # blocks, its state.
    test "a rate-limit report announces the credential of the job that sent it", %{
      job: job,
      on: on
    } do
      :ok = Events.subscribe_credentials()
      announced()

      :ok =
        Jobs.record_harness_event(job.id, %{
          type: "job.harness.rate_limit",
          payload: %{
            status: "allowed",
            rate_limit_type: "five_hour",
            utilization: 0.4,
            resets_at: System.os_time(:second) + 3600
          }
        })

      assert on in announced()
    end
  end
end
