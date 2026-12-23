defmodule Forge.EventsTest do
  use Forge.DataCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.ForgeFixtures

  alias Ecto.Multi
  alias Forge.Events
  alias Forge.Events.Event

  test "append/3 writes an ordered, typed event" do
    ticket = ticket_fixture()

    {:ok, first} =
      Events.append("ticket.admitted", :system, %{
        ticket_id: ticket.id,
        payload: %{"state" => "refining"}
      })

    {:ok, second} =
      Events.append("ticket.noted", {:user, Ecto.UUID.generate()}, %{ticket_id: ticket.id})

    assert first.seq < second.seq
    assert first.actor == %{"kind" => "system", "id" => nil}

    assert [%Event{type: "ticket.admitted"}, %Event{type: "ticket.noted"}] =
             Events.for_ticket(ticket.id)
  end

  test "log/5 inserts inside a multi and may read earlier changes" do
    ticket = ticket_fixture()

    {:ok, %{job: job, event: event}} =
      Multi.new()
      |> Multi.insert(
        :job,
        Forge.Jobs.Job.create_changeset(%Forge.Jobs.Job{}, %{
          ticket_id: ticket.id,
          project_id: ticket.project_id,
          state: "refining",
          attempt: 1,
          spec: %{},
          memory_max: Forge.Jobs.default_resources().memory,
          cores: Forge.Jobs.default_resources().cores
        })
      )
      |> Events.log(:event, "job.created", :system, fn %{job: job} ->
        %{ticket_id: ticket.id, job_id: job.id}
      end)
      |> Repo.transaction()

    assert event.job_id == job.id
    assert [%Event{type: "job.created"}] = Events.for_job(job.id)
  end

  test "rejects malformed types and actors" do
    assert {:error, changeset} = Events.append("nodots", :system)
    assert %{type: [_]} = errors_on(changeset)

    assert %{type: [_]} = errors_on(Event.changeset(%Event{}, %{type: "ticket.admitted\n"}))

    assert %{actor: [_]} =
             errors_on(Event.changeset(%Event{}, %{type: "a.b", actor: %{"kind" => "ghost"}}))
  end

  # `summary/1` is a bounded line for lists and the CLI's log; `detail/1` is the same rendering
  # whole, for the job's stream, which clips it itself (`docs/design/ui.md` § Activity).
  describe "detail/1" do
    test "is the whole of what summary/1 cuts short" do
      long = String.duplicate("word ", 2000)

      text = %Event{type: "job.harness.text", payload: %{"text" => long}}
      assert Events.detail(text) == long
      assert Events.summary(text) == String.slice(long, 0, 200)

      message = %Event{type: "chat.message", payload: %{"text" => long}}
      assert Events.detail(message) == long
      assert Events.summary(message) == String.slice(long, 0, 200)

      other = %Event{type: "job.harness.retry", payload: %{"error" => long}}
      assert Events.detail(other) == ~s(error=#{inspect(long)})
      assert Events.summary(other) == String.slice(~s(error=#{inspect(long)}), 0, 160)
    end

    test "is summary/1 where summary/1 already says all of it" do
      event = %Event{type: "chat.turn", payload: %{"turn" => 3}}
      assert Events.detail(event) == Events.summary(event)
    end
  end

  # A machine stopping for an update says so in the words a person on the ticket reads, and never
  # names the machine, which is its owner's (`docs/design/worker-tier.md` § Updating a permanent
  # machine).
  test "a job or conversation stopped for an update says why and that it carries on" do
    hibernated = %Event{
      type: "job.hibernated",
      payload: %{"reason" => "update", "commit" => "abc"}
    }

    interrupted = %Event{type: "job.interrupted", payload: %{"reason" => "worker_updating"}}
    ended = %Event{type: "chat.ended", payload: %{"reason" => "update"}}

    assert Events.summary(hibernated) ==
             "its machine stopped to update; it resumes where it left off"

    assert Events.summary(interrupted) ==
             "its machine stopped to update; it resumes, a command from the start"

    assert Events.summary(ended) == "its machine stopped to update; a message carries it on"
    assert Events.detail(ended) == Events.summary(ended)

    # Any other reason keeps the line it always had.
    refute Events.summary(%{hibernated | payload: %{"reason" => "cancelled"}}) =~ "update"
  end

  # What the ticket's own workflow adds to a ticket's story (`docs/design/own-workflow.md` § Events).
  test "the events of a ticket's own workflow are said in words" do
    on = %Event{type: "ticket.workflow_edits", payload: %{"on" => true, "via" => "page"}}
    off = %Event{type: "ticket.workflow_edits", payload: %{"on" => false, "via" => "page"}}

    assert Events.summary(on) =~ "switched on"
    assert Events.summary(off) =~ "switched off"

    sha = String.duplicate("a", 40)
    other = String.duplicate("b", 40)

    from_branch = %Event{
      type: "ticket.repinned",
      actor: %{"kind" => "system"},
      payload: %{"from" => sha, "to" => other, "branch" => "ticket/7"}
    }

    assert Events.summary(from_branch) =~ "read from ticket/7"

    plain = %Event{
      type: "ticket.repinned",
      actor: %{"kind" => "user"},
      payload: %{"from" => sha, "to" => other}
    }

    refute Events.summary(plain) =~ "read from"

    merged = %Event{
      type: "chat.merged_into_ticket",
      payload: %{"from" => sha, "to" => other, "kind" => "merged"}
    }

    assert Events.summary(merged) =~ "merged into the ticket's branch (merged)"

    paths = for i <- 1..30, do: ".forge/commands/c#{i}.sh"
    refused = %Event{type: "job.push_refused", payload: %{"paths" => paths, "count" => 35}}

    assert Events.summary(refused) =~ "changed 35 path(s) under .forge/"
    assert Events.summary(refused) =~ "and 32 more"
    assert Events.summary(refused) =~ "c3.sh"
    refute Events.summary(refused) =~ "c4.sh"

    three = %Event{
      type: "job.push_refused",
      payload: %{"paths" => Enum.take(paths, 3), "count" => 3}
    }

    refute Events.summary(three) =~ "more"

    # Each path is cut at 120 characters.
    long = ".forge/" <> String.duplicate("x", 200)
    cut = %Event{type: "job.push_refused", payload: %{"paths" => [long], "count" => 1}}

    assert Events.summary(cut) =~ String.slice(long, 0, 120)
    refute Events.summary(cut) =~ String.slice(long, 0, 121)
  end

  test "push_refusal/1 is the newest refusal of the job's push, and nil with none" do
    ticket = ticket_fixture()
    job = job_fixture(%{ticket: ticket})
    assert Events.push_refusal(job.id) == nil

    {:ok, _first} =
      Events.append("job.push_refused", {:job, job.id}, %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{"paths" => ["a"], "count" => 1}
      })

    {:ok, _second} =
      Events.append("job.push_refused", {:job, job.id}, %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{"paths" => ["b"], "count" => 1}
      })

    assert %{"paths" => ["b"]} = Events.push_refusal(job.id)
    assert Events.push_refusal(Ecto.UUID.generate()) == nil
  end

  # A usage limit and a swap of credentials (`docs/design/ui.md` § Activity): in words, and naming
  # nobody. The credential's id, name and owner are in the payload and on no member's Activity.
  describe "summary/1 of a usage limit and a swap of credentials" do
    @reset 4_102_444_800

    defp limited(extra),
      do: %Event{
        type: "job.rate_limited",
        payload:
          Map.merge(
            %{"credential_id" => "cred-secret-id", "status" => "rejected", "resets_at" => @reset},
            extra
          )
      }

    test "a limit says which window and when it resets" do
      assert Events.summary(limited(%{"rate_limit_type" => "five_hour"})) ==
               "five-hour limit, resets 00:00 UTC"

      assert Events.summary(limited(%{"rate_limit_type" => "seven_day"})) ==
               "weekly limit, resets Fri 00:00 UTC"

      assert Events.summary(limited(%{"rate_limit_type" => "something_new"})) ==
               "usage limit, resets 00:00 UTC"

      assert Events.summary(limited(%{"rate_limit_type" => "five_hour", "resets_at" => nil})) ==
               "five-hour limit"
    end

    test "nothing of it names the credential, its owner or the swap's request" do
      limit = limited(%{"rate_limit_type" => "five_hour", "owner" => "someone-else"})

      changed = %Event{
        type: "job.credential_changed",
        payload: %{"from" => "cred-secret-id", "to" => "cred-other-id", "request" => "ref-1"}
      }

      assert Events.summary(changed) == "moved to another credential"

      for event <- [limit, changed], text <- [Events.summary(event), Events.detail(event)] do
        refute text =~ "cred-"
        refute text =~ "someone-else"
        refute text =~ "ref-1"
      end
    end

    test "the three things a worker's ask can come to are each a sentence" do
      words = fn state ->
        Events.summary(%Event{type: "job.harness.switching", payload: %{"state" => state}})
      end

      assert words.("asking") == "limited · switching credential"
      assert words.("none") == "no other credential is free"
      assert words.("no_answer") == "no answer in time"
    end
  end

  # The event carries the harness's own `total_cost_usd`, which for a run that resumed a session is
  # the session's running total and not what the run spent (`docs/measurements.md` § Session
  # resume), so the line says which it is rather than reading as the run's cost.
  test "a finished harness line labels its cost as the session's total" do
    event = %Event{
      type: "job.harness.finished",
      payload: %{"subtype" => "success", "num_turns" => 3, "total_cost_usd" => 9.48}
    }

    assert Events.summary(event) == "success · 3 turns · session total $9.48"
  end

  # A conversation's request that moved nothing is drawn in the job's Activity stream like any
  # other event, through `detail/1` (`work_screen.ex`). Rendered as the reason and not as the
  # payload, or the person reads a JSON blob where a sentence should be
  # (`docs/design/conversations.md` § Taking a transition).
  describe "summary/1 of a refused transition" do
    test "reads as the reason, not the request" do
      event = %Event{
        type: "chat.transition_refused",
        payload: %{
          "request" => %{"to" => "planning"},
          "reason" => "`refinement.md` has no version yet, so nothing can approve it"
        }
      }

      assert Events.summary(event) ==
               "`refinement.md` has no version yet, so nothing can approve it"
    end

    test "is cut short in a list and whole in the stream" do
      long = String.duplicate("word ", 200)
      event = %Event{type: "chat.transition_refused", payload: %{"reason" => long}}

      assert Events.summary(event) == String.slice(long, 0, 160)
      assert Events.detail(event) == long
    end
  end

  describe "summary/1 of commands" do
    test "reads as what ran and how it ended" do
      sha = String.duplicate("a", 40)

      assert Events.summary(%Event{
               type: "command.invoked",
               payload: %{"command" => "build", "args" => ["--release", "a b"], "commit" => sha}
             }) == ~s($ build ["--release","a b"] at aaaaaaaaaaaa)

      assert Events.summary(%Event{
               type: "command.finished",
               payload: %{
                 "command" => "test",
                 "args" => [],
                 "exit_status" => 2,
                 "outcome" => "converged"
               }
             }) == "test: exit 2"

      assert Events.summary(%Event{
               type: "command.finished",
               payload: %{"command" => "test", "exit_status" => nil, "outcome" => "error"}
             }) == "test: error"

      assert Events.summary(%Event{
               type: "job.parked",
               payload: %{"invocations" => [%{"job_id" => "x"}, %{"refused" => "no"}]}
             }) == "parked on 1 command, 1 refused"

      assert Events.summary(%Event{
               type: "commands.started",
               payload: %{"jobs" => ["a", "b"], "at" => sha}
             }) == "2 commands at aaaaaaaaaaaa"

      assert Events.summary(%Event{
               type: "commands.decided",
               payload: %{"statuses" => [0, nil], "outcome" => "checks_failed"}
             }) == "statuses 0, none → checks_failed"
    end
  end

  # `docs/design/claude-code-events.md` § Memory: the worker's readings as sentences, the words
  # `Forge.Jobs.Memory` gives the header and the now line.
  # The rail's last four events say what a conflict means beside its type (`ui.md` § Decide and
  # Timeline): the first path, how many more, and the state that would have merged.
  describe "summary/1 of a merge conflict" do
    test "names the first path, how many more, and where it was going" do
      conflicted = fn paths ->
        Events.summary(%Event{
          type: "ticket.merge_conflicted",
          payload: %{"state" => "merged", "paths" => paths}
        })
      end

      assert conflicted.(["README.md"]) == "README.md conflicted on the way into merged"

      assert conflicted.(["AppState.kt", "Store.kt", "ui/HomeScreen.kt"]) ==
               "AppState.kt and 2 more conflicted on the way into merged"

      assert conflicted.([]) == "conflicted on the way into merged"
    end
  end

  describe "summary/1 of memory" do
    test "a memory event is its sentence" do
      assert Events.summary(%Event{
               type: "job.harness.memory",
               payload: %{
                 "what" => "oom_kill",
                 "oom_kills" => 2,
                 "peak" => 1024 ** 3,
                 "ceiling" => 2 * 1024 ** 3
               }
             }) == "a process was killed for memory (2 OOM kills · peak 1.0 GiB of 2 GiB)"
    end

    # 2026-09-29's first chat said nothing but the time; the second said what systemd-run did.
    test "a harness not started says how long, its last line of stderr, and its memory" do
      assert Events.summary(%Event{
               type: "job.harness.starting",
               payload: %{
                 "waited_s" => 120,
                 "gave_up" => false,
                 "stderr" => "",
                 "memory" => %{"current" => 0, "ceiling" => 2, "pressure" => 100.0}
               }
             }) == "not started after 120s · memory 0.0 GiB of 2 B · full pressure 100.0%"

      assert Events.summary(%Event{
               type: "job.harness.starting",
               payload: %{
                 "waited_s" => 1800,
                 "gave_up" => true,
                 "stderr" =>
                   "Running as unit: x\nFailed to start transient service unit: Connection timed out\n",
                 "memory" => nil
               }
             }) ==
               "not started after 1800s, gave up · stderr: Failed to start transient service " <>
                 "unit: Connection timed out"
    end
  end

  describe "summary/1" do
    # The clause order is the whole design of this function: the typed clauses render the events
    # a reader actually follows, the empty-payload clause keeps a bare event from rendering as
    # `%{}`, and the general clause is the fallback that inspects whatever is left. Its readers
    # are `Forge.CLI`'s event log, the job page's stream, and the wait reason the ticket and
    # conversation pages draw, and in each a wrong clause reads as an event that says nothing,
    # or says it as data, rather than as an error.

    test "an event with nothing to say says nothing" do
      assert Events.summary(%Event{type: "ticket.noted", payload: %{}}) == ""
    end

    # The agent wrote the call, and a name in the wrong type stays in the log for ever: the
    # line leaves it out rather than raising on it wherever the log is listed.
    test "summarises a call as its name and its input, bounded" do
      call = fn name, input ->
        Events.summary(%Event{
          type: "job.harness.tool_use",
          payload: %{"name" => name, "input" => input}
        })
      end

      assert call.("Bash", %{"command" => "mix test"}) == ~s(Bash {"command":"mix test"})
      assert call.(%{"not" => "a name"}, %{}) == " {}"
      assert call.("Write", %{"content" => String.duplicate("x", 500)}) |> String.length() == 166
    end

    test "an event with a payload says what is in it" do
      summary =
        Events.summary(%Event{type: "job.interrupted", payload: %{"reason" => "worker_lost"}})

      assert summary =~ "reason="
      assert summary =~ "worker_lost"
    end

    # A conversation's own words. Without the `chat.message` clause they would reach the log as
    # an inspected map — the line a person typed, rendered as data. See
    # `docs/design/conversations.md`.
    test "a chat message is the text, and a chat turn is its number" do
      assert Events.summary(%Event{type: "chat.message", payload: %{"text" => "are you there?"}}) ==
               "are you there?"

      assert Events.summary(%Event{type: "chat.turn", payload: %{"turn" => 3}}) == "turn 3"
    end

    # A version written is its name and number; the id beside them is a machine's, and wrapped
    # over three lines of a phone it was the row (UX pass, B10).
    test "a version written is its name and number, never its id" do
      event = %Event{
        type: "artifact.version_written",
        payload: %{
          "artifact" => "commit-message",
          "version" => 1,
          "version_id" => "a6c09c8b-3311"
        }
      }

      assert Events.summary(event) == "wrote commit-message v1"
      assert Events.detail(event) == "wrote commit-message v1"
    end

    # Logged against the job that proposed, so a chat's Activity draws them: in words, never a
    # `version_id`, a ticket's id or a payload's keys (review fixes 7, L3).
    test "a proposal's fate is a sentence, never its ids" do
      ids = %{"version_id" => "a6c09c8b-3311", "ticket_id" => "b6c0aa11-0001"}

      sentences =
        for {type, payload} <- [
              {"proposal.accepted",
               Map.merge(ids, %{"artifact" => "proposal-1", "number" => 44})},
              {"proposal.declined",
               Map.merge(ids, %{"artifact" => "proposal-2", "number" => nil})},
              {"proposal.reopened",
               %{"artifact" => "proposal-3", "version_id" => "c1", "declined_version_id" => "d1"}},
              {"proposal.refused", %{"files" => ["six.md", "seven.md"], "cap" => 5}},
              {"proposal.unreadable", %{"reasons" => %{"odd.md" => "no title"}}}
            ] do
          Events.detail(%Event{type: type, payload: payload})
        end

      assert sentences == [
               "proposal-1 admitted as #44",
               "proposal-2 declined",
               "proposal-3 reopened",
               "2 proposals refused, past 5 a job: six.md, seven.md",
               "odd.md cannot be read: no title"
             ]

      for sentence <- sentences, do: refute(sentence =~ ~r/_id|=/)
    end

    # The scheduler's sentence, which the ticket and conversation pages draw under a waiting
    # job. The reason code beside it is for comparing passes, and the general clause would put
    # both on the page as data.
    test "a wait is the sentence the scheduler wrote, not its reason code" do
      event = %Event{
        type: "job.waiting",
        payload: %{"reason" => "at_capacity", "text" => "Waiting for room."}
      }

      assert Events.summary(event) == "Waiting for room."
    end

    # What the archive says in Activity (`docs/design/storage.md` § Retention and archiving):
    # counts in words, never the payload's keys, with an empty count left out.
    test "the archive says what it packed, removed and kept, and an unpack until when" do
      archived = fn type, payload -> Events.summary(%Event{type: type, payload: payload}) end

      assert archived.("ticket.archived", %{"packed" => 1, "removed" => 3, "kept" => 0}) ==
               "archived: 1 file packed, 3 files removed"

      assert archived.("chat.archived", %{"packed" => 2, "removed" => 0, "kept" => 5}) ==
               "archived: 2 files packed, 5 files kept"

      assert archived.("ticket.archived", %{"packed" => 0, "removed" => 0, "kept" => 0}) ==
               "archived: no file to pack or remove"

      until = "2027-01-27T09:00:00Z"

      assert archived.("ticket.unpacked", %{"restored" => 1, "until" => until}) ==
               "unpacked 1 file until 27 Jan"

      assert archived.("chat.unpacked", %{"restored" => 4, "until" => until}) ==
               "unpacked 4 files until 27 Jan"
    end

    # Ticket 120's restate weighs by model and may take usage down; ticket 122's, with no `rule`, only
    # added and keeps its own words.
    test "a restate says which rule and which way it moved usage" do
      restated = fn payload ->
        Events.summary(%Event{type: "usage.restated", payload: payload})
      end

      assert restated.(%{"runs" => 3, "usage" => -2_500_000, "rule" => "model"}) ==
               "usage of 3 past runs restated by model, 2.5M weighted tokens fewer"

      assert restated.(%{"runs" => 1, "usage" => 4_000, "rule" => "model"}) ==
               "usage of 1 past run restated by model, 4k weighted tokens more"

      assert restated.(%{"runs" => 2, "usage" => 1_000, "output_tokens" => 7}) ==
               "usage of 2 past runs restated from their results, 1k weighted tokens more"
    end

    test "a stream swept when the ticket was archived says so, not '30 days'" do
      event = %Event{type: "job.swept", payload: %{"removed" => 12, "archived" => true}}

      assert Events.summary(event) == "12 harness events removed when it was archived"

      sweep = %Event{type: "job.swept", payload: %{"removed" => 12, "days" => 30}}
      assert Events.summary(sweep) == "12 harness events removed 30 days after the job ended"
    end

    test "a long message is bounded rather than filling the line" do
      text = String.duplicate("x", 500)

      assert Events.summary(%Event{type: "chat.message", payload: %{"text" => text}}) ==
               String.duplicate("x", 200)
    end
  end

  describe "reads that ask Postgres for the part they draw" do
    defp note(ticket, type, payload \\ %{}) do
      {:ok, event} = Events.append(type, :system, %{ticket_id: ticket.id, payload: payload})
      event
    end

    test "newest_for_ticket is the newest few, newest first, without the unlisted" do
      ticket = ticket_fixture()
      events = for n <- 1..15, do: note(ticket, "ticket.noted", %{"n" => n})
      note(ticket, "job.archive_read")

      assert Enum.map(Events.newest_for_ticket(ticket.id, 10), & &1.seq) ==
               events |> Enum.map(& &1.seq) |> Enum.reverse() |> Enum.take(10)
    end

    test "for_ticket and for_job page: the newest `limit` below `before`, oldest first" do
      ticket = ticket_fixture()
      events = for n <- 1..10, do: note(ticket, "ticket.noted", %{"n" => n})
      seqs = Enum.map(events, & &1.seq)

      assert Enum.map(Events.for_ticket(ticket.id), & &1.seq) == seqs
      assert Enum.map(Events.for_ticket(ticket.id, limit: 3), & &1.seq) == Enum.take(seqs, -3)

      assert Enum.map(Events.for_ticket(ticket.id, before: Enum.at(seqs, 4)), & &1.seq) ==
               Enum.take(seqs, 4)

      assert Enum.map(
               Events.for_ticket(ticket.id, limit: 2, before: Enum.at(seqs, 4)),
               & &1.seq
             ) == Enum.slice(seqs, 2, 2)

      job = job_fixture(%{ticket: ticket})
      {:ok, a} = Events.append("job.harness.text", {:job, job.id}, %{job_id: job.id})
      {:ok, b} = Events.append("job.harness.text", {:job, job.id}, %{job_id: job.id})
      assert Enum.map(Events.for_job(job.id, limit: 1), & &1.seq) == [b.seq]
      assert Enum.map(Events.for_job(job.id, before: b.seq), & &1.seq) == [a.seq]
    end

    test "merge_queue_for_ticket is the queue's story and the merge, and nothing for a ticket it never held" do
      ticket = ticket_fixture()
      note(ticket, "ticket.merged")
      assert Events.merge_queue_for_ticket(ticket.id) == []

      queued = note(ticket, "merge_queue.queued")
      note(ticket, "ticket.noted")
      merged = note(ticket, "ticket.merged")
      # `_` is a wildcard in LIKE: a type that only looks like the queue's is not its.
      note(ticket, "mergexqueue.queued")

      assert Enum.map(Events.merge_queue_for_ticket(ticket.id), & &1.seq) == [
               hd(Events.of_type_for_ticket(ticket.id, "ticket.merged")).seq,
               queued.seq,
               merged.seq
             ]
    end

    test "said_for_ticket counts an admission only when a schedule made it" do
      ticket = ticket_fixture()
      note(ticket, "ticket.admitted", %{"state" => "refining"})
      scheduled = note(ticket, "ticket.admitted", %{"schedule" => %{"name" => "weekly"}})
      other = note(ticket, "transition.taken")
      note(ticket, "ticket.admitted", %{"schedule" => "not an object"})
      note(ticket, "job.created")

      types = ["ticket.admitted", "transition.taken"]

      assert Enum.map(Events.said_for_ticket(ticket.id, types, 10), & &1.seq) ==
               [other.seq, scheduled.seq]

      assert Enum.map(Events.said_for_ticket(ticket.id, types, 1), & &1.seq) == [other.seq]
    end

    test "answered_with_files is the answers that have an attachment row, and no other" do
      ticket = ticket_fixture()
      plain = note(ticket, "question.answered")
      with_file = note(ticket, "question.answered")

      # A row for a file whose upload did not arrive has no name, size or version: still a row.
      Repo.insert!(%Forge.Attachments.Attachment{
        original_name: "shot.png",
        to_kind: :answer,
        to_event_seq: with_file.seq,
        author: %{"kind" => "user", "id" => nil},
        user_id: Forge.AccountsFixtures.user_fixture().id,
        ticket_id: ticket.id
      })

      assert Enum.map(Events.answered_with_files(ticket.id), & &1.seq) == [with_file.seq]
      assert plain.seq != with_file.seq
    end
  end

  describe "entered_state_at/1" do
    # An event with the time it is said to have happened at: events are append-only, so a time is
    # chosen by inserting the event with it, in the order the log should hold them.
    defp enter(ticket, type, payload, minutes_ago) do
      Repo.insert!(%Event{
        actor: %{"kind" => "system", "id" => nil},
        type: type,
        payload: payload,
        ticket_id: ticket.id,
        project_id: ticket.project_id,
        inserted_at: DateTime.add(DateTime.utc_now(:second), -minutes_ago * 60, :second)
      })
    end

    test "is the time of the latest event that put the ticket in its state, a jump's included" do
      ticket = ticket_fixture()
      assert Events.entered_state_at(ticket.id) == nil

      admitted = enter(ticket, "ticket.admitted", %{"state" => "refining"}, 60)
      assert Events.entered_state_at(ticket.id) == admitted.inserted_at

      declared =
        enter(ticket, "transition.taken", %{"from" => "refining", "to" => "planning"}, 40)

      assert Events.entered_state_at(ticket.id) == declared.inserted_at

      jump =
        enter(
          ticket,
          "transition.taken",
          %{"from" => "planning", "to" => "refining", "jump" => true},
          20
        )

      assert Events.entered_state_at(ticket.id) == jump.inserted_at

      back = enter(ticket, "ticket.handed_back", %{"from" => "refining", "to" => "refining"}, 10)
      assert Events.entered_state_at(ticket.id) == back.inserted_at
    end

    test "is not moved by what begins a wait and leaves the state where it was" do
      ticket = ticket_fixture()
      moved = enter(ticket, "transition.taken", %{"from" => "a", "to" => "refining"}, 30)

      for type <- ~w(ticket.stuck ticket.unstuck ticket.retried approval.requested ticket.held),
          do: enter(ticket, type, %{"state" => "refining"}, 1)

      assert Events.entered_state_at(ticket.id) == moved.inserted_at
    end

    test "is one ticket's and never another's" do
      ticket = ticket_fixture()
      other = ticket_fixture()
      mine = enter(ticket, "ticket.admitted", %{}, 50)
      enter(other, "transition.taken", %{"to" => "refining"}, 5)

      assert Events.entered_state_at(ticket.id) == mine.inserted_at
    end
  end

  describe "latest_text_for_job/1" do
    test "is the agent's newest words, a subagent's report to it left out" do
      job = job_fixture()

      say = fn payload ->
        {:ok, event} =
          Events.append("job.harness.text", :system, %{job_id: job.id, payload: payload})

        event
      end

      assert Events.latest_text_for_job(job.id) == nil
      first = say.(%{"text" => "Reading the lexer."})
      say.(%{"text" => "A subagent's report.", "parent_tool_use_id" => "toolu_1"})

      assert Events.latest_text_for_job(job.id).seq == first.seq
      newest = say.(%{"text" => "Now writing the test."})
      assert Events.latest_text_for_job(job.id).seq == newest.seq
    end
  end

  test "events can never be updated or deleted" do
    {:ok, event} = Events.append("ticket.noted", :system)

    assert_raise Postgrex.Error, ~r/events is append-only/, fn ->
      Repo.update!(Ecto.Changeset.change(event, type: "tampered.type"))
    end

    assert_raise Postgrex.Error, ~r/events is append-only/, fn -> Repo.delete!(event) end
  end

  describe "the credentials topic (ticket 116)" do
    # Everything announced to this process on the topic, for the one credential asked about: other
    # tests on the node announce theirs on the same topic.
    defp heard(id, acc \\ 0) do
      receive do
        {:credentials_changed, ids} -> heard(id, acc + Enum.count(ids, &(&1 == id)))
      after
        0 -> acc
      end
    end

    setup do
      :ok = Events.subscribe_credentials()
    end

    test "notify_credentials/1 sends the ids once each, and nothing for nothing or for nils" do
      id = Ecto.UUID.generate()

      assert :ok = Events.notify_credentials([nil, id, id, nil])
      assert heard(id) == 1

      assert :ok = Events.notify_credentials([nil])
      assert :ok = Events.notify_credentials([])
      refute_received {:credentials_changed, []}
      refute_received {:credentials_changed, [nil]}
      assert heard(id) == 0
    end

    # Other tests announce on the topic too, so what is looked for is this owner's.
    defp heard_owner(user_id, acc \\ 0) do
      receive do
        {:credentials_owner, ^user_id} -> heard_owner(user_id, acc + 1)
        {:credentials_owner, _other} -> heard_owner(user_id, acc)
      after
        0 -> acc
      end
    end

    # (Adding one is announced by `Credentials.create/2`, which asks a provider: its test is the
    # settings page's, where the provider is stubbed.)
    test "revoking a credential announces its owner, and re-planning its id" do
      user = Forge.AccountsFixtures.user_fixture()
      credential = credential_fixture(user)
      assert heard_owner(user.id) == 0

      {:ok, _} = Forge.Credentials.set_plan(user, credential.id, %{"weight_plan" => "max"})
      assert heard(credential.id) == 1
      assert heard_owner(user.id) == 0

      # Nothing changed, nothing announced.
      {:ok, _} = Forge.Credentials.set_plan(user, credential.id, %{"weight_plan" => "max"})
      assert heard(credential.id) == 0

      {:ok, _} = Forge.Credentials.revoke(user, credential.id)
      assert heard_owner(user.id) == 1

      # A second revoke finds nothing to revoke and says nothing.
      {:error, :not_found} = Forge.Credentials.revoke(user, credential.id)
      assert heard_owner(user.id) == 0
    end

    test "a job's change is announced on its credential, and a job with none on nobody's" do
      user = Forge.AccountsFixtures.user_fixture()
      credential = credential_fixture(user)
      project = project_fixture()
      chat = chat_fixture(%{project: project})

      Repo.update_all(from(j in Forge.Jobs.Job, where: j.id == ^chat.id),
        set: [credential_id: credential.id]
      )

      :ok = Events.notify_changed(Forge.Jobs.get!(chat.id))
      assert heard(credential.id) == 1

      :ok = Events.notify_changed(chat_fixture(%{project: project}))
      assert heard(credential.id) == 0
    end
  end
end
