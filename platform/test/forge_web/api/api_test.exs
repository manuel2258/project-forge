defmodule ForgeWeb.ApiTest do
  @moduledoc "Drives the milestone 1 loop through the JSON API with a bearer token."

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.GitFixtures
  import Forge.MergeFixtures

  alias Forge.{Accounts, Jobs, Projects, Tickets}

  setup %{conn: conn} do
    user = user_fixture()
    token = Accounts.create_api_token(user, "test")
    conn = put_req_header(conn, "authorization", "Bearer " <> token)

    {:ok, project} =
      Projects.register(
        %{
          name: "api-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo()
        },
        user
      )

    data_dir = tmp_dir("data")
    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, data_dir))

    store = ForgeTest.Config.get_env(:forge, Forge.Storage, [])
    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(store, :dir, tmp_dir("store")))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Jobs, original)
      ForgeTest.Config.put(:forge, Forge.Storage, store)
    end)

    Process.put(:worker, Forge.FakeWorker.connect())

    %{conn: conn, user: user, project: project}
  end

  # The worker is a machine on the far end of a channel now, and in these tests it is this
  # process: it takes assignments out of its own mailbox and answers them. Its handle and the
  # scenario it is to play live in the process dictionary because they belong to this process
  # in exactly the same way. See Forge.FakeWorker.
  defp scenario(name, doc), do: Process.put(:scenario, {name, doc})

  defp run_pending(ticket_id) do
    [job] = Enum.filter(Jobs.for_ticket(ticket_id), &(&1.status == :pending))
    {name, doc} = Process.get(:scenario, {"success", "plan.md"})
    {:ok, job} = Forge.FakeWorker.run(job, Process.get(:worker), name, doc: doc)
    job
  end

  # The merge decision as data has to carry what the page draws above the approve control, or a
  # client deciding the same thing decides on less (`docs/design/ui.md` § Changes).
  test "the review payload carries the message the merge would commit", %{
    conn: conn,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, :system)
    sha = commit_file_on_branch(project, ticket.branch, "score.ex", "def persist, do: :ok")
    changeset!(ticket, sha)

    assert %{"commit_message" => nil} =
             conn
             |> get(~p"/api/v1/tickets/#{project.name}/#{ticket.number}/review")
             |> json_response(200)

    # With front matter, which the payload does not carry: `text` is the string the commit will
    # say, so a client showing it shows what the page shows and what git will record.
    commit_message!(ticket, "---\noutcome: done\n---\n\nPersist the scores\n")

    # The body as the merge writes it — the blank line the front matter left included, since the
    # shown text and the committed text are the same string and not two readings of one.
    assert %{"commit_message" => %{"version" => 1, "text" => "\nPersist the scores\n"}} =
             conn
             |> get(~p"/api/v1/tickets/#{project.name}/#{ticket.number}/review")
             |> json_response(200)
  end

  # Admitting is a member's work, not an admin's: `Operator.admit/3` asks `:use`. And the
  # admission is the member's in the log, which is what says who asked for the work. Both were
  # held only by tests whose caller owned the project.
  test "a plain member admits a ticket, and the log says it was them", %{
    conn: conn,
    project: project
  } do
    member = Forge.ForgeFixtures.member_fixture(project, :member)
    assert Projects.role(project, member) == :member
    token = Accounts.create_api_token(member, "member")

    conn =
      conn
      |> delete_req_header("authorization")
      |> put_req_header("authorization", "Bearer " <> token)

    assert %{"number" => number} =
             conn
             |> post(~p"/api/v1/projects/#{project.name}/tickets", %{
               title: "Persist scores",
               on_hold: false
             })
             |> json_response(201)

    ticket = Tickets.get_by_number!(project, number)

    assert [%{actor: %{"kind" => "user", "id" => actor}}] =
             ticket.id
             |> Forge.Events.for_ticket()
             |> Enum.filter(&(&1.type == "ticket.admitted"))

    assert actor == member.id
  end

  # The queue serves `retry` on a stuck item; the API is where a client acts on it. A transition
  # with nothing to approve is refused by name, as on the page.
  # Ticket 56: a state the workflow does not have is the client's mistake, and its name comes back
  # as data in a JSON string, never as markup.
  test "a move to a state the workflow lacks is refused with the name as text", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    scenario("invalid_document", "refinement.md")
    run_pending(ticket.id)

    assert %{"error" => %{"reason" => "unknown_state", "detail" => detail}} =
             conn
             |> post(~p"/api/v1/tickets/#{project.name}/1/transition", %{to: "<b>x</b>"})
             |> json_response(422)

    assert detail =~ ~s("<b>x</b>")
  end

  # What a jump lacks is the ticket's to say: the client can write it and ask again.
  test "a jump is refused in words for the input or the merge it lacks", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    scenario("invalid_document", "refinement.md")
    run_pending(ticket.id)

    assert %{"error" => %{"reason" => "missing_input", "detail" => detail}} =
             conn
             |> post(~p"/api/v1/tickets/#{project.name}/1/transition", %{to: "implementing"})
             |> json_response(409)

    assert detail =~ "has no version yet"

    assert %{"error" => %{"reason" => "merge_impossible", "detail" => merge}} =
             conn
             |> post(~p"/api/v1/tickets/#{project.name}/1/transition", %{to: "merged"})
             |> json_response(409)

    assert merge =~ "no changeset"
    assert Tickets.get!(ticket.id).state == "refining"
  end

  test "a stuck ticket's state is run again, and a transition with nothing to approve says so", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    name = project.name

    assert %{"error" => %{"reason" => "job_live"}} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/retry") |> json_response(409)

    scenario("invalid_document", "refinement.md")
    run_pending(ticket.id)

    assert %{"items" => [%{"kind" => "stuck", "detail" => %{"retry" => true}}]} =
             conn |> get(~p"/api/v1/queue") |> json_response(200)

    assert %{"error" => %{"reason" => "missing_input", "detail" => detail}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/transition", %{to: "planning"})
             |> json_response(409)

    assert detail =~ "refinement.md"

    assert %{"state" => "refining", "status" => "active"} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/retry") |> json_response(200)

    assert [%{attempt: 2}] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
  end

  # The pending-approval guard moved from the ticket page's `:if` into `Engine.choose/4`, which
  # made `:pending_approval` reachable from here for the first time. Every sibling reason has a
  # clause in the fallback controller; without one this answered a client error with 500, which
  # `docs/design/api-and-ui.md`'s contract of 400/401/404/409/422 does not allow.
  test "a transition while a decision is pending is a conflict, not a server fault", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    name = project.name

    scenario("success", "refinement.md")
    run_pending(ticket.id)

    assert Tickets.get!(ticket.id).pending_transition["to"] == "planning"

    assert %{"error" => %{"reason" => "pending_approval", "detail" => detail}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/transition", %{to: "planning"})
             |> json_response(409)

    assert detail =~ "decide that one first"
  end

  test "a ticket is cancelled and restored, and leaves the ticket list meanwhile", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, _ticket} = Tickets.admit(project, %{title: "Never mind"}, {:user, user.id})
    name = project.name

    assert %{"status" => "cancelled"} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/cancel") |> json_response(200)

    assert %{"tickets" => []} =
             conn |> get(~p"/api/v1/tickets?project=#{name}") |> json_response(200)

    assert %{"error" => %{"reason" => "not_cancellable"}} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/cancel") |> json_response(409)

    assert %{"error" => %{"reason" => "cancelled"}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/transition", %{to: "planning"})
             |> json_response(409)

    assert %{"status" => "stuck"} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/restore") |> json_response(200)

    assert %{"error" => %{"reason" => "not_cancelled"}} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/restore") |> json_response(409)
  end

  # A client that reads the queue decides what is waiting from the kind. A non-blocking question
  # served as a `question` would read as a halted job to every client that was not told otherwise.
  test "the queue serves a non-blocking question as an assumption", %{
    conn: conn,
    user: user,
    project: project
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})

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
        options: [{label: scores, detail: About scores}, {label: highscores, detail: About highscores}]
        blocking: false
        assumption: scores
        ```
        """
      })

    assert %{
             "items" => [
               %{
                 "kind" => "assumption",
                 "question" => %{"key" => "naming", "blocking" => false},
                 "detail" => %{"assumption" => "scores"}
               }
             ]
           } = conn |> get(~p"/api/v1/queue") |> json_response(200)
  end

  # A chat's questions are parsed from its reply, not stored, so they are the core's structs —
  # which the JSON encoder refuses, and the whole queue with them. They are served in the shape a
  # stored question is.
  test "a conversation asking questions is served with them", %{conn: conn, project: project} do
    {:ok, chat} = Forge.Conversations.open(project, "which?")
    Forge.ForgeFixtures.chat_started!(chat)

    :ok =
      Jobs.record_harness_event(chat.id, %{
        type: "job.harness.text",
        payload: %{
          text:
            "```question\nkey: backend\ntext: Which backend?\noptions:\n" <>
              "  - {label: Postgres, detail: Where the data is., recommended: true}\n```\n"
        }
      })

    {:ok, _chat} =
      Forge.Conversations.record_turn(chat, %{
        "turn" => 1,
        "harness" => %{"turns" => 1, "usage" => 2_000, "cost_usd" => 0.01, "subtype" => "success"}
      })

    assert %{
             "items" => [
               %{
                 "kind" => "chat",
                 "detail" => %{
                   "questions" => [
                     %{
                       "key" => "backend",
                       "text" => "Which backend?",
                       "options" => [
                         %{
                           "label" => "Postgres",
                           "detail" => "Where the data is.",
                           "recommended" => true
                         }
                       ]
                     }
                   ]
                 }
               }
             ]
           } = conn |> get(~p"/api/v1/queue") |> json_response(200)
  end

  test "rejects missing or bad tokens", %{conn: conn} do
    assert %{"error" => %{"reason" => "unauthorized"}} =
             conn
             |> delete_req_header("authorization")
             |> get(~p"/api/v1/me")
             |> json_response(401)

    assert conn
           |> put_req_header("authorization", "Bearer nope")
           |> get(~p"/api/v1/me")
           |> json_response(401)
  end

  # The same admission call, one branch along: a repository that was pushed but carries no
  # `.forge/workflow.yml` is the client's next step, not a platform fault.
  test "admitting against a repository with no workflow file is a client error", %{
    conn: conn,
    user: user
  } do
    {:ok, %{name: name}} =
      Projects.register(
        %{
          name: "bare-#{System.unique_integer([:positive])}",
          repo_path: seeded_repo(%{".forge/workflow.yml" => nil})
        },
        user
      )

    response =
      conn
      |> post(~p"/api/v1/projects/#{name}/tickets", %{title: "No workflow here", on_hold: false})
      |> json_response(422)

    assert %{"error" => %{"reason" => "no_workflow_file"}} = response
    assert response["error"]["detail"] =~ ".forge/workflow.yml"
  end

  test "editing a document artifact without string content is a client error", %{
    conn: conn,
    project: project,
    user: user
  } do
    {:ok, ticket} = Tickets.admit(project, %{title: "Edit me"}, {:user, user.id})

    for content <- [123, nil, [1, 2, 3]] do
      assert %{"error" => %{"reason" => "document_requires_content"}} =
               conn
               |> post(~p"/api/v1/tickets/#{project.name}/#{ticket.number}/artifacts/notes.md", %{
                 content: content
               })
               |> json_response(422)
    end
  end

  # `repo_path` is derived from the name for API-created projects and is not a field of the
  # request, so an error must not name it.
  test "a project rejected for its name does not report derived fields", %{conn: conn} do
    response = conn |> post(~p"/api/v1/projects", %{}) |> json_response(422)

    assert %{"error" => %{"reason" => "invalid", "detail" => detail}} = response
    assert Map.has_key?(detail, "name")
    refute Map.has_key?(detail, "repo_path")
  end

  # A project registered but not yet pushed to is a client mistake, not a platform fault:
  # docs/design/api-and-ui.md lists 400/401/404/409/422 as the error statuses.
  #
  # It used to fail as `unknown_ref` naming `main`, because a fresh repository's default branch
  # was unborn. Registering now puts an empty commit there — everything starts from that branch
  # and nothing outside the platform may write it — so the ref resolves and the operator is told
  # the thing that is actually wrong: there is no workflow. A git-level ref error was a true
  # statement about the wrong layer.
  test "admitting against a repository with no workflow is a client error", %{
    conn: conn,
    user: user
  } do
    {:ok, %{name: name}} =
      Projects.register(
        %{
          name: "empty-#{System.unique_integer([:positive])}",
          repo_path: Path.join(tmp_dir("empty"), "project.git")
        },
        user
      )

    response =
      conn
      |> post(~p"/api/v1/projects/#{name}/tickets", %{title: "Nowhere to run", on_hold: false})
      |> json_response(422)

    assert %{"error" => %{"reason" => "no_workflow_file"}} = response
    assert response["error"]["detail"] =~ ".forge/workflow.yml"
  end

  test "identifies the user and lists projects", %{conn: conn, user: user, project: project} do
    assert %{"email" => email} = conn |> get(~p"/api/v1/me") |> json_response(200)
    assert email == user.email
    assert %{"projects" => projects} = conn |> get(~p"/api/v1/projects") |> json_response(200)
    assert project.name in Enum.map(projects, & &1["name"])
    # The absolute host path of the repository is never handed to a client.
    refute Enum.any?(projects, &Map.has_key?(&1, "repo_path"))
  end

  test "accepts the bearer scheme in any case", %{conn: conn, user: user} do
    token = Accounts.create_api_token(user, "lowercase")

    assert %{"email" => _} =
             conn
             |> put_req_header("authorization", "bearer " <> token)
             |> get(~p"/api/v1/me")
             |> json_response(200)
  end

  test "registers a project by name under the repos directory; a path is not accepted", %{
    conn: conn
  } do
    name = "new-#{System.unique_integer([:positive])}"

    assert %{"name" => ^name} =
             conn
             |> post(~p"/api/v1/projects", %{name: name, repo_path: "/etc"})
             |> json_response(201)

    project = Projects.by_name(name)
    assert Projects.repo_path(project) == Path.join(Projects.repos_dir(), name <> ".git")
    assert {:ok, [_ | _]} = Forge.Git.branches(Projects.repo_path(project))

    assert %{"error" => %{"reason" => "invalid", "detail" => %{"name" => _}}} =
             conn |> post(~p"/api/v1/projects", %{name: "../escape"}) |> json_response(422)

    refute File.exists?(Path.join(Projects.repos_dir(), "../escape.git"))

    assert %{"error" => %{"reason" => "invalid", "detail" => %{"name" => _}}} =
             conn |> post(~p"/api/v1/projects", %{}) |> json_response(422)
  end

  test "unknown projects, tickets and bad versions are reported, not guessed", %{
    conn: conn,
    project: project
  } do
    assert %{"error" => %{"reason" => "not_found"}} =
             conn |> get(~p"/api/v1/tickets?project=nope") |> json_response(404)

    assert %{"error" => %{"reason" => "not_found"}} =
             conn |> get(~p"/api/v1/tickets/#{project.name}/1") |> json_response(404)

    assert %{"error" => %{"reason" => "not_found"}} =
             conn |> get(~p"/api/v1/tickets/#{project.name}/abc") |> json_response(404)

    {:ok, _ticket} = Tickets.admit(project, %{title: "t", body: "b"}, :system)

    assert %{"error" => %{"reason" => "bad_request"}} =
             conn
             |> get(~p"/api/v1/tickets/#{project.name}/1/artifacts/ticket?version=abc")
             |> json_response(400)

    assert %{"error" => %{"reason" => "not_found"}} =
             conn
             |> get(~p"/api/v1/tickets/#{project.name}/1/artifacts/ticket?version=9")
             |> json_response(404)
  end

  # **The API is the product and the UI is a client of it** (`docs/design/api-and-ui.md`), so a
  # fact only the LiveViews carry is a fact no other client can read. Which ceiling stopped a
  # `budget_exhausted` job is the whole point of recording it — "ran out of money" and "ran out
  # of turns" want different responses — and it shipped on three LiveView rows and nowhere here.
  test "a job says which ceiling stopped it", %{conn: conn, project: project} do
    name = project.name
    {:ok, ticket} = Tickets.admit(project, %{title: "x"}, {:user, project_owner(project).id})

    scenario("max_turns", "refinement.md")
    run_pending(ticket.id)

    assert %{"jobs" => [%{"outcome" => "budget_exhausted", "exhausted" => "turns"}]} =
             conn |> get(~p"/api/v1/tickets/#{name}/#{ticket.number}") |> json_response(200)

    # And nothing for a job no ceiling stopped, rather than a guess at one of the three.
    {:ok, other} = Tickets.admit(project, %{title: "y"}, {:user, project_owner(project).id})
    scenario("success", "refinement.md")
    run_pending(other.id)

    assert %{"jobs" => [%{"outcome" => "converged", "exhausted" => nil}]} =
             conn |> get(~p"/api/v1/tickets/#{name}/#{other.number}") |> json_response(200)
  end

  defp project_owner(project) do
    [%{user_id: user_id} | _rest] = Projects.members(project)
    Forge.Repo.get!(Forge.Accounts.User, user_id)
  end

  test "admits, shows, approves, answers, transitions and reads artifacts and events", %{
    conn: conn,
    project: project
  } do
    name = project.name

    assert %{"ref" => ref, "state" => "refining", "number" => 1} =
             conn
             |> post(~p"/api/v1/projects/#{name}/tickets", %{
               title: "Persist scores",
               body: "gone",
               on_hold: false
             })
             |> json_response(201)

    assert ref == "#{name}#1"
    ticket = Tickets.get_by_number!(project, 1)

    assert %{
             "ticket" => %{"state" => "refining"},
             "jobs" => [%{"state" => "refining", "status" => "pending"}],
             "artifacts" => [%{"name" => "ticket"}],
             "open_questions" => []
           } =
             conn |> get(~p"/api/v1/tickets/#{name}/1") |> json_response(200)

    assert %{"error" => %{"reason" => "not_found"}} =
             conn |> get(~p"/api/v1/tickets/#{name}/99") |> json_response(404)

    # nothing to approve yet
    assert %{"error" => %{"reason" => "nothing_pending"}} =
             conn |> post(~p"/api/v1/tickets/#{name}/1/approve", %{}) |> json_response(409)

    scenario("success", "refinement.md")
    run_pending(ticket.id)

    assert %{"items" => [%{"kind" => "approval", "ticket" => ^ref}]} =
             conn |> get(~p"/api/v1/queue") |> json_response(200)

    # A reject needs a note, and the API meets the rule where every caller does: in the
    # operation, with nothing written (`docs/design/ui.md` § The decision row).
    for comment <- [nil, "", "  \n"] do
      assert %{"error" => %{"reason" => "note_required"}} =
               conn
               |> post(~p"/api/v1/tickets/#{name}/1/approve", %{
                 decision: "rejected",
                 comment: comment
               })
               |> json_response(422)
    end

    assert Tickets.get!(ticket.id).pending_transition != nil

    assert %{"state" => "planning", "pending_transition" => nil} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/approve", %{comment: "ok"})
             |> json_response(200)

    scenario("blocking", "plan.md")
    run_pending(ticket.id)

    assert %{
             "open_questions" => [
               %{
                 "key" => "backend",
                 "blocking" => true,
                 "options" => [
                   %{"label" => "a", "detail" => "About a", "recommended" => true},
                   %{"label" => "b", "detail" => "About b", "recommended" => false}
                 ],
                 "artifact" => "plan.md"
               } = question
             ]
           } =
             conn |> get(~p"/api/v1/tickets/#{name}/1") |> json_response(200)

    # The recommendation is the option's flag; `default` went with the bare labels.
    refute Map.has_key?(question, "default")

    assert %{"error" => %{"reason" => "job_live"}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/transition", %{to: "implementing"})
             |> json_response(409)

    assert %{"error" => %{"reason" => "no_open_question"}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/answers", %{key: "nope", choice: "a"})
             |> json_response(404)

    # A choice is one of the question's labels, whichever surface sends it: the pages only offer
    # those, and a client can send anything.
    assert %{
             "error" => %{
               "reason" => "not_an_option",
               "detail" => ~s("c" is not an option of backend)
             }
           } =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/answers", %{key: "backend", choice: "c"})
             |> json_response(422)

    assert %{"error" => %{"reason" => "empty_answer"}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/answers", %{key: "backend", text: "  "})
             |> json_response(422)

    # JSON can put an object where text is meant; `answers.md` is text, and it used to be a 500.
    assert %{"error" => %{"reason" => "invalid_answer"}} =
             conn
             |> put_req_header("content-type", "application/json")
             |> post(
               ~p"/api/v1/tickets/#{name}/1/answers",
               Jason.encode!(%{key: "backend", text: %{"no" => "text"}})
             )
             |> json_response(422)

    assert %{"state" => "planning"} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/answers", %{key: "backend", choice: "b"})
             |> json_response(200)

    assert [%{status: :pending}] =
             Enum.filter(Jobs.for_ticket(ticket.id), &(&1.state == "planning"))

    assert %{"artifact" => "answers.md", "content" => content, "version" => 1} =
             conn |> get(~p"/api/v1/tickets/#{name}/1/artifacts/answers.md") |> json_response(200)

    assert content =~ "A: b"

    assert %{"version" => 1, "content" => "---\noutcome: done\n---\n# Plan" <> _} =
             conn
             |> get(~p"/api/v1/tickets/#{name}/1/artifacts/plan.md?version=1")
             |> json_response(200)

    assert %{"version" => 2} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/artifacts/plan.md", %{
               content: "---\noutcome: done\n---\n# Better plan\n"
             })
             |> json_response(200)

    assert %{"error" => %{"reason" => "invalid_document"}} =
             conn
             |> post(~p"/api/v1/tickets/#{name}/1/artifacts/plan.md", %{content: "---\nbroken"})
             |> json_response(422)

    assert %{"events" => events} =
             conn |> get(~p"/api/v1/tickets/#{name}/1/events") |> json_response(200)

    assert "question.answered" in Enum.map(events, & &1["type"])

    # By state, not by position: `for_ticket/1` orders by `inserted_at`, which is
    # second-granular, so two jobs created in the same second tie and come back in
    # whichever order Postgres chose.
    job = Enum.find(Jobs.for_ticket(ticket.id), &(&1.state == "refining"))

    assert %{"job" => %{"spec" => %{"state" => "refining"}}, "events" => job_events} =
             conn |> get(~p"/api/v1/tickets/#{name}/1/jobs/#{job.id}") |> json_response(200)

    assert Enum.any?(job_events, &(&1["type"] == "job.harness.started"))

    assert %{"tickets" => [%{"ref" => ^ref}]} =
             conn |> get(~p"/api/v1/tickets?project=#{name}") |> json_response(200)
  end

  describe "paging a timeline" do
    setup %{project: project} do
      ticket = Forge.ForgeFixtures.ticket_fixture(%{project: project, number: 1})
      job = Forge.ForgeFixtures.job_fixture(%{ticket: ticket})

      seqs =
        for n <- 1..12 do
          {:ok, event} =
            Forge.Events.append("job.harness.text", {:job, job.id}, %{
              ticket_id: ticket.id,
              job_id: job.id,
              payload: %{"text" => "#{n}"}
            })

          event.seq
        end

      %{ticket: ticket, job: job, seqs: seqs, name: project.name}
    end

    defp seqs_of(conn), do: for(%{"seq" => seq} <- json_response(conn, 200)["events"], do: seq)

    test "the newest `limit` below `before`, oldest first; either alone; neither is the whole", %{
      conn: conn,
      name: name,
      job: job,
      seqs: seqs
    } do
      for path <- [
            ~p"/api/v1/tickets/#{name}/1/events",
            ~p"/api/v1/tickets/#{name}/1/jobs/#{job.id}"
          ] do
        all = conn |> get(path) |> seqs_of()
        assert Enum.take(all, -12) == seqs
        assert conn |> get(path <> "?limit=3") |> seqs_of() == Enum.take(seqs, -3)

        assert conn |> get(path <> "?before=#{Enum.at(seqs, 4)}") |> seqs_of() |> Enum.take(-4) ==
                 Enum.take(seqs, 4)

        assert conn |> get(path <> "?limit=2&before=#{Enum.at(seqs, 4)}") |> seqs_of() ==
                 Enum.slice(seqs, 2, 2)
      end
    end

    test "a limit or a before that is not a whole number in range is refused by name", %{
      conn: conn,
      name: name,
      job: job
    } do
      for path <- [
            ~p"/api/v1/tickets/#{name}/1/events",
            ~p"/api/v1/tickets/#{name}/1/jobs/#{job.id}"
          ] do
        for bad <- ["0", "1001", "abc", "1.5", "-3", "%2B5", String.duplicate("9", 25), "", "5x"] do
          assert %{"error" => %{"detail" => detail}} =
                   conn |> get(path <> "?limit=#{bad}") |> json_response(400)

          assert detail =~ "limit"

          # 1001 is a limit too many and a perfectly good place in the log.
          if bad != "1001" do
            assert %{"error" => %{"detail" => detail}} =
                     conn |> get(path <> "?before=#{bad}") |> json_response(400)

            assert detail =~ "before"
          end
        end

        assert conn |> get(path <> "?limit=1000") |> json_response(200)
        assert conn |> get(path <> "?limit=1") |> json_response(200)
      end
    end

    test "a seq of another ticket only bounds this one's events", %{
      conn: conn,
      name: name,
      project: project,
      seqs: seqs
    } do
      other = Forge.ForgeFixtures.ticket_fixture(%{project: project, number: 2})
      {:ok, foreign} = Forge.Events.append("ticket.noted", :system, %{ticket_id: other.id})

      assert conn |> get(~p"/api/v1/tickets/#{name}/1/events?before=#{foreign.seq}") |> seqs_of() ==
               seqs
    end
  end

  describe "ticket proposals" do
    setup %{project: project} do
      ticket = Forge.ForgeFixtures.ticket_fixture(%{project: project, number: 1})
      job = Forge.ForgeFixtures.job_fixture(%{ticket: ticket})
      version = Forge.ForgeFixtures.proposal_fixture(%{job: job})

      %{version: version, job: job}
    end

    test "lists what is open on a project", %{conn: conn, project: project, version: version} do
      id = version.id

      assert %{"proposals" => [proposal]} =
               conn |> get(~p"/api/v1/projects/#{project.name}/proposals") |> json_response(200)

      assert %{
               "version_id" => ^id,
               "title" => "Extract the score table",
               "readable" => true,
               "file" => "proposal-score-table.md"
             } = proposal
    end

    test "accepting one answers with the ticket it made", %{
      conn: conn,
      project: project,
      version: version
    } do
      assert %{"number" => number, "title" => "Extract the score table"} =
               conn
               |> post(~p"/api/v1/proposals/#{version.id}/accept", %{
                 comment: "yes",
                 on_hold: false
               })
               |> json_response(200)

      assert %{"ticket" => %{"number" => ^number, "title" => "Extract the score table"}} =
               conn |> get(~p"/api/v1/tickets/#{project.name}/#{number}") |> json_response(200)
    end

    test "declining one records it and stops listing it", %{
      conn: conn,
      project: project,
      version: version
    } do
      assert %{"decision" => "declined"} =
               conn
               |> post(~p"/api/v1/proposals/#{version.id}/decline", %{comment: "out of scope"})
               |> json_response(200)

      assert %{"proposals" => []} =
               conn |> get(~p"/api/v1/projects/#{project.name}/proposals") |> json_response(200)
    end

    # Deciding twice is a client mistake with an answer, not a platform fault. Answering it with
    # 500 is the shape of failure `docs/open-questions.md` § Message reliability records.
    test "deciding twice is a conflict, not a 500", %{conn: conn, version: version} do
      conn |> post(~p"/api/v1/proposals/#{version.id}/decline", %{}) |> json_response(200)

      assert %{"error" => %{"reason" => "already_decided"}} =
               conn
               |> post(~p"/api/v1/proposals/#{version.id}/accept", %{on_hold: false})
               |> json_response(409)
    end

    test "accepting one a person edited into nonsense is answerable, not a 500", %{
      conn: conn,
      job: job
    } do
      version = Forge.ForgeFixtures.proposal_fixture(%{job: job, file: "b.md", content: "no h1"})

      assert %{"error" => %{"reason" => "invalid_proposal", "detail" => detail}} =
               conn
               |> post(~p"/api/v1/proposals/#{version.id}/accept", %{on_hold: false})
               |> json_response(422)

      assert detail =~ "level-one heading"
    end

    test "a proposal that is not there is a 404", %{conn: conn} do
      assert %{"error" => %{"reason" => "not_found"}} =
               conn
               |> post(~p"/api/v1/proposals/#{Ecto.UUID.generate()}/accept", %{on_hold: false})
               |> json_response(404)
    end
  end
end
