defmodule ForgeWeb.JobLiveTest do
  @moduledoc """
  The job page (`docs/design/ui.md` § The job page, `6e`, `21a`, `21b`): inside its ticket's
  frame, the outcome as the headline, Stream · Manifest · Wrote behind a switch, and where the job
  stands — its plan, its facts, the attempts at its state in this visit — beside it.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Forge.GitFixtures

  alias Forge.{Jobs, Projects, Repo, Tickets}
  alias Forge.Jobs.{Job, Run}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, project} =
      Projects.register(
        %{name: "job-#{System.unique_integer([:positive])}", repo_path: seeded_repo()},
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

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, user.id})
    %{project: project, ticket: ticket}
  end

  defp page(project, ticket, job),
    do: ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}"

  # The worker is this process (`Forge.FakeWorker`): it takes the assignment and answers it.
  defp run_pending(ticket, scenario \\ "success", doc \\ "plan.md") do
    [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
    {:ok, job} = Forge.FakeWorker.run(job, Process.get(:worker), scenario, doc: doc)
    job
  end

  defp progress!(job, attrs),
    do: job |> Job.progress_changeset(attrs) |> Repo.update!()

  defp harness!(job, type, payload),
    do: :ok = Jobs.record_harness_event(job.id, %{type: type, payload: payload})

  defp bash!(job, id, command, error? \\ false) do
    harness!(job, "job.harness.tool_use", %{
      id: id,
      name: "Bash",
      input: %{"command" => command}
    })

    harness!(job, "job.harness.tool_result", %{
      tool_use_id: id,
      is_error: error?,
      excerpt: if(error?, do: "1 failure", else: "ok"),
      bytes: 2
    })
  end

  # An event recorded at a moment of the test's choosing: the table is append-only, so it is
  # written with its time rather than moved to one.
  defp event_at!(job, type, payload, at) do
    Repo.insert!(%Forge.Events.Event{
      actor: %{"kind" => "job", "id" => job.id},
      type: type,
      payload: payload,
      job_id: job.id,
      ticket_id: job.ticket_id,
      project_id: job.project_id,
      inserted_at: at
    })
  end

  defp text(view, selector), do: view |> element(selector) |> render() |> strip()

  defp strip(html),
    do:
      html |> Floki.parse_fragment!() |> Floki.text(sep: " ") |> String.split() |> Enum.join(" ")

  describe "the headline" do
    test "the declared outcome is the headline and the engine's is beside it, captioned", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket) |> progress!(%{declared_outcome: "done", outcome: :error})

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      # The largest thing on the page is the agent's own word; the engine's is the smaller one.
      assert text(view, "#job-headline .job-outcome") == "done"
      assert text(view, "#job-headline") =~ "done error"

      assert text(view, "#job-caption") ==
               "What the agent declared, then what the engine concluded."
    end

    test "with nothing declared the engine's outcome is the headline and the caption says so", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket) |> progress!(%{declared_outcome: nil, outcome: :did_not_converge})

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert text(view, "#job-headline .job-outcome") == "did_not_converge"
      assert text(view, "#job-caption") == "The engine's outcome. The agent declared nothing."
    end

    test "a running job has no outcome to caption", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :running})

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert text(view, "#job-headline") == "running"
      refute has_element?(view, "#job-caption")
    end

    test "the three figures are one line: turns, usage from the run ledger, duration", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket)
      now = DateTime.utc_now(:second)

      # The job's own column says one thing and its runs another: the figure is the runs'
      # (`Forge.Jobs.Runs`, where spend is read from since `credentials.md` § Spend).
      job =
        progress!(job, %{
          turns: 30,
          usage: 19_800_000,
          started_at: DateTime.add(now, -700, :second),
          finished_at: now
        })

      # The machine FakeWorker ran it on, for the runs put in place of its own.
      [%{worker_id: worker} | _] = Forge.Jobs.Runs.for_job(job.id)
      Repo.delete_all(from r in Run, where: r.job_id == ^job.id)

      # Two runs, 620k weighted tokens between them, at the configured 1M a window.
      for usage <- [300_000, 320_000] do
        Repo.insert!(%Run{
          job_id: job.id,
          worker_id: worker,
          started_at: now,
          finished_at: now,
          usage: usage
        })
      end

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert text(view, "#job-figures") =~ ~r/^30 turns · 0\.62 windows · 11m 40s$/

      # Where it ran: the latest run's machine.
      assert text(view, "#job-facts") =~ "worker machine #{String.slice(worker, 0, 8)}"
    end
  end

  describe "where it ran" do
    # *machine 4c2e91a0 · windows* where the page names the machine, in the facts and in the back
    # row (`docs/design/ui.md` § The job page); a Linux job says nothing more than it did.
    test "says windows after a Windows job's machine, and nothing after a Linux one's", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket)
      [%{worker_id: worker} | _] = Forge.Jobs.Runs.for_job(job.id)
      short = String.slice(worker, 0, 8)

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert text(view, "#job-facts") =~ "worker machine #{short}"

      # ("windows" alone is also the name of the usage unit: it is the machine's mark that is asked.)
      refute text(view, "#job-facts") =~ "· windows"
      refute text(view, ".job-back-row") =~ "· windows"

      job |> Ecto.Changeset.change(os: :windows) |> Repo.update!()

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert text(view, "#job-facts") =~ "worker machine #{short} · windows"
      assert text(view, ".job-back-row") =~ "machine #{short} · windows"
    end
  end

  describe "the ticket's frame" do
    test "the strip is the ticket's, leading back to its views with its counts", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      {:ok, ticket_view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

      for tab <- ~w(steps changes docs activity) do
        assert has_element?(
                 view,
                 ~s(#tab-#{tab}[href="/tickets/#{project.name}/#{ticket.number}?tab=#{tab}"])
               )

        # The same count the ticket's own strip draws.
        assert text(view, "#tab-#{tab}") == text(ticket_view, "#tab-#{tab}")
      end

      assert text(view, "#tab-docs") =~ ~r/Docs \d/
      assert text(view, "#tab-activity") =~ ~r/Activity \d/
    end

    # The same builder as the ticket's own (`TicketViews.strip/5`): while the ticket has a live
    # conversation, its job's page offers Talk as the ticket's page does.
    test "the strip carries Talk while the ticket has a conversation", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#tab-talk")

      {:ok, chat} =
        Forge.Conversations.open(project, "about this", ticket: Tickets.get!(ticket.id))

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      {:ok, ticket_view, _html} = live(conn, ~p"/tickets/#{project.name}/#{ticket.number}")

      assert has_element?(view, ~s(#tab-talk[href="/chats/#{chat.id}"]))
      assert has_element?(ticket_view, ~s(#tab-talk[href="/chats/#{chat.id}"]))
    end

    test "the chip points at the job running now while another is read", %{
      conn: conn,
      user: user,
      project: project,
      ticket: ticket
    } do
      failed = run_pending(ticket, "max_turns", "refinement.md")
      {:ok, _retried} = Forge.Engine.retry(Tickets.get!(ticket.id), user.id)
      [_failed, second] = Jobs.for_ticket(ticket.id)
      second = progress!(second, %{status: :running})

      {:ok, view, _html} = live(conn, page(project, ticket, failed))
      assert has_element?(view, ~s(#job-chip[href="#{page(project, ticket, second)}"]))

      # Reading the running one itself, the chip would point at the page it is on.
      {:ok, running, _html} = live(conn, page(project, ticket, second))
      refute has_element?(running, "#job-chip")
    end
  end

  describe "where it stands" do
    test "the attempts at this state in this visit are listed, the others linked", %{
      conn: conn,
      user: user,
      project: project,
      ticket: ticket
    } do
      first = run_pending(ticket, "max_turns", "refinement.md")
      {:ok, _retried} = Forge.Engine.retry(Tickets.get!(ticket.id), user.id)
      second = run_pending(ticket, "max_turns", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, second))

      assert has_element?(view, "#attempt-#{first.id} a[href='#{page(project, ticket, first)}']")
      assert has_element?(view, "#attempt-#{second.id}", "this one")
      refute has_element?(view, "#attempt-#{second.id} a")
    end

    test "a job of another state is not an attempt at this one", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      refining = run_pending(ticket, "max_turns", "refinement.md")

      other =
        Forge.ForgeFixtures.job_fixture(%{ticket: ticket, state: "planning", status: :running})

      {:ok, view, _html} = live(conn, page(project, ticket, other))

      refute has_element?(view, "#attempt-#{refining.id}")
      refute has_element?(view, "#job-attempts")
    end

    test "its plan is the agent's latest TodoWrite", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :running})

      for {id, todos} <- [
            {"p1", [%{"content" => "Write the schema", "status" => "in_progress"}]},
            {"p2",
             [
               %{"content" => "Write the schema", "status" => "completed"},
               %{"content" => "Run the full check", "status" => "pending"}
             ]}
          ] do
        harness!(job, "job.harness.tool_use", %{
          id: id,
          name: "TodoWrite",
          input: %{"todos" => todos}
        })
      end

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      plan = text(view, "#job-plan")
      assert plan =~ "Run the full check"
      assert plan =~ "☑ Write the schema"
    end

    test "a running job's start is its current run's, not its first", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      now = DateTime.utc_now(:second)
      job = progress!(job, %{status: :running, started_at: DateTime.add(now, -3 * 3600, :second)})

      Repo.insert!(%Run{
        job_id: job.id,
        started_at: DateTime.add(now, -3 * 3600, :second),
        finished_at: DateTime.add(now, -2 * 3600, :second)
      })

      Repo.insert!(%Run{job_id: job.id, started_at: DateTime.add(now, -300, :second)})

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert text(view, "#job-facts") =~ ~r/started \d\d:\d\d · 5m/
    end
  end

  describe "Stream · Manifest · Wrote" do
    test "the manifest and what it wrote are a tap away; the stream is first", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      # `refining` declares refinement.md, and this run writes it.
      job = run_pending(ticket, "success", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert has_element?(view, "#job-events")
      refute has_element?(view, "#job-manifest")

      view |> element(~s(#job-panes button[value="manifest"])) |> render_click()
      manifest = text(view, "#job-manifest")
      assert manifest =~ "Pinned manifest"
      assert manifest =~ "Inputs, at their exact version"
      assert manifest =~ "20 turns per run"
      assert manifest =~ "refinement.md"
      refute manifest =~ "not written"

      view |> element(~s(#job-panes button[value="wrote"])) |> render_click()

      # What the run produced, with its type's tile, opening its exact version where it is with
      # its bytes one button further (`ui.md` § Reading an artifact).
      row = "#" <> ForgeWeb.Peek.id("wrote", "refinement.md", 1)
      assert has_element?(view, row <> ~s( > button [data-file-type="markdown"]))

      view |> element(row <> " > button") |> render_click()

      assert has_element?(view, row <> ~s(-body a[href$="/artifacts/refinement.md/1"]))
    end

    # Ticket 126: an agent's text is an `li` of `ol#job-events`, so an `li` its Markdown writes
    # outside a list ends that entry in a browser and drops every later one out of the stream.
    # Parsed as LiveView's own DOM is (LazyHTML), never with Floki, which is the sanitiser's.
    test "an agent's list items after code stay in their entry, and so does the next one", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket)

      harness!(job, "job.harness.text", %{
        text: "Options:\n\n- a\n  ```\n  x\n  ```\n  - n1\n- b\n- c\n"
      })

      harness!(job, "job.harness.text", %{text: "A second entry."})

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      doc = view |> render() |> LazyHTML.from_document()
      count = fn css -> doc |> LazyHTML.query(css) |> LazyHTML.to_tree() |> length() end

      assert count.("li[id^=job-events-]") >= 2
      assert count.("li[id^=job-events-]") == count.("#job-events > li")
      assert LazyHTML.text(LazyHTML.query(doc, "#job-events")) =~ "A second entry."

      # Each said-box is still in its own entry, and none has fallen out of the list.
      assert count.(".job-said") >= 2
      assert count.("#job-events > li > .job-entry-main > .job-said") == count.(".job-said")

      items = doc |> LazyHTML.query("#job-events ul > li") |> LazyHTML.to_tree()
      assert Enum.any?(items, &match?({"li", _, ["b"]}, &1))
      assert Enum.any?(items, &match?({"li", _, ["c"]}, &1))
    end

    # A run that was resumed or extended is still one job, and writes a document again: two rows
    # of Wrote name `refinement.md`, and LiveView raises on two components with one id.
    test "a run that wrote a document twice has a row for each version", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")

      {:ok, _v2} =
        Forge.Artifacts.record_version(ticket.id, "refinement.md", :document, {:job, job.id}, %{
          content: "# Second\n\nWritten after the first.\n"
        })

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      view |> element(~s(#job-panes button[value="wrote"])) |> render_click()

      for v <- [1, 2] do
        row = "#" <> ForgeWeb.Peek.id("wrote", "refinement.md", v)
        view |> element(row <> " > button") |> render_click()
        assert has_element?(view, row <> ~s(-body a[href$="/artifacts/refinement.md/#{v}"]))
      end
    end

    # `docs/design/ui.md` § The job page: a page is one row of Wrote, which opens it, and its
    # files — blobs named `<page>/<file>` — are none.
    test "a page it published is one row, and its files are not", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")
      scope = {:ticket, ticket.id}
      {:ok, page} = Forge.Pages.ensure(scope, "form")

      {:ok, file} =
        Forge.Artifacts.record_version(ticket.id, "form/index.html", :blob, {:job, job.id}, %{
          blob_uri: "store:page-test/index.html",
          content_hash: "sha256:" <> String.duplicate("0", 64)
        })

      Repo.insert!(%Forge.Pages.Version{
        page_id: page.id,
        version: 1,
        job_id: job.id,
        files: %{"index.html" => file.id}
      })

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      view |> element(~s(#job-panes button[value="wrote"])) |> render_click()

      assert has_element?(
               view,
               ~s(#wrote-page-form a[href="/tickets/#{project.name}/#{ticket.number}/pages/form"] [data-file-type="page"])
             )

      assert has_element?(view, "#wrote-page-form .job-file-name", "form")

      refute has_element?(view, ~s(#job-wrote a[href*="form%2Findex.html"]))
      refute render(view) =~ "form/index.html"
      assert has_element?(view, "#" <> ForgeWeb.Peek.id("wrote", "refinement.md", 1))
      html = view |> element("#job-wrote") |> render()
      assert length(Regex.scan(~r{/pages/form"}, html)) == 1
    end

    test "a pane the switch does not draw changes nothing", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))

      render_click(view, "pane", %{"value" => "elsewhere"})
      render_click(view, "show", %{"value" => "elsewhere"})

      assert has_element?(view, "#job-events")
    end

    test "a job that did not write what it declared says so", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      # The default scenario writes plan.md, which `refining` does not declare, so the
      # refinement.md it *did* declare is missing — the case the two lists exist to tell apart.
      job = run_pending(ticket)

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      view |> element(~s(#job-panes button[value="manifest"])) |> render_click()

      assert text(view, "#job-manifest") =~ "refinement.md not written"
    end

    # A document that did not parse is not kept, so the job page is where why is said.
    test "a refused document says why", %{conn: conn, project: project, ticket: ticket} do
      job = run_pending(ticket, "invalid_document", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      view |> element(~s(#job-panes button[value="manifest"])) |> render_click()

      assert view |> element("#refused-refinement\\.md") |> render() =~
               Jobs.refusals(job)["refinement.md"]

      assert Jobs.refusals(job)["refinement.md"] =~ "front_matter: is not closed"
      refute text(view, "#job-manifest") =~ "not written"
    end

    # One switch on the page (UX pass, B14): the raw log is a toggle in the stream's head, and the
    # prompt, an input, is the Manifest's first section.
    test "the stream toggles to the raw log; the prompt is the Manifest's", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      # What the harness said, drawn as the transcript draws it.
      assert text(view, "#job-events") =~ "Reading the plan."
      refute has_element?(view, "#job-shows")
      assert has_element?(view, "#job-panes")
      refute has_element?(view, "#state-prompt")
      assert has_element?(view, ~s(#job-raw-toggle[aria-pressed="false"]))

      # A browser sends a clicked button's own `value` over `phx-value-value` (`ForgeWeb.UI.Forms.
      # segmented/1` says so), so the toggle carries both: without `value` it sent `""` and did
      # nothing, which no `render_click` reproduces.
      assert has_element?(view, ~s(#job-raw-toggle[value="raw"][phx-value-value="raw"]))

      view |> element("#job-raw-toggle") |> render_click()
      assert text(view, "#job-raw") =~ "job.harness.started fake-model · session sess-42"
      refute has_element?(view, "#job-events")
      assert has_element?(view, ~s(#job-raw-toggle[aria-pressed="true"]))

      view |> element("#job-raw-toggle") |> render_click()
      assert has_element?(view, "#job-events")
      refute has_element?(view, "#job-raw")

      # The prompt is not a show of the stream any longer.
      render_click(view, "show", %{"value" => "prompt"})
      refute has_element?(view, "#state-prompt")
      assert has_element?(view, "#job-events")

      view |> element(~s(#job-panes button[value="manifest"])) |> render_click()

      assert [prompt] =
               view
               |> element("#job-manifest")
               |> render()
               |> Floki.parse_fragment!()
               |> Floki.find("#job-manifest > details#job-prompt")

      assert Floki.attribute(prompt, "open") == []

      assert text(view, "#job-prompt #state-prompt") =~
               "Refine the ticket into a crisp problem statement."
    end
  end

  describe "the stream" do
    test "reads in order, newest at the bottom", %{conn: conn, project: project, ticket: ticket} do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :running})
      bash!(job, "a", "mix compile")
      bash!(job, "b", "mix test")

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      stream = text(view, "#job-events")
      assert :binary.match(stream, "mix compile") < :binary.match(stream, "mix test")
    end

    test "First error leads to the first failure on screen", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :running})
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-first-error")

      bash!(job, "a", "mix compile")
      bash!(job, "b", "mix test", true)
      bash!(job, "c", "mix test again", true)

      [first | _] =
        job.id
        |> Forge.Events.for_job()
        |> Enum.filter(&(&1.type == "job.harness.tool_use" and &1.payload["id"] != "a"))

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      # A button in the stream's head, saying how many failed (UX pass, B15) and, pressed, scrolling
      # to the first: the failures are counted by the database, wherever they are.
      assert has_element?(
               view,
               ~s(.job-stream-head button#job-first-error),
               "✗ 2 failed · first ↑"
             )

      view |> element("#job-first-error") |> render_click()
      assert_push_event(view, "scroll-to", %{id: id})
      assert id == "job-events-#{first.seq}"
    end

    # On a phone the time is said once a minute (UX pass, B5): a row opens its minute only when
    # it is not the row above's, which the CSS draws as a divider.
    test "marks the row that opens each minute", %{conn: conn, project: project, ticket: ticket} do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :running})

      # Each call and its result a second apart: a at :10 of a minute, b at :30 of it, c at :10 of the
      # next. The minute is an hour ago and never this one: a row opens its minute only when the one
      # above it differs, and something recorded as the test runs sits above these. With these rows
      # in the current minute the first was not marked (seen), so a fixed `12:00` failed whenever
      # the suite ran in that minute of the day.
      hour_ago = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)
      at = %{hour_ago | second: 10}
      minute = &Calendar.strftime(&1, "%H:%M")
      first_minute = minute.(at)
      next_minute = minute.(DateTime.add(at, 60))

      [a, b, c] =
        for {id, offset} <- [{"a", 0}, {"b", 20}, {"c", 60}] do
          use =
            event_at!(
              job,
              "job.harness.tool_use",
              %{"id" => id, "name" => "Bash", "input" => %{"command" => "mix #{id}"}},
              DateTime.add(at, offset)
            )

          event_at!(
            job,
            "job.harness.tool_result",
            %{"tool_use_id" => id, "bytes" => 2},
            DateTime.add(at, offset + 1)
          )

          use
        end

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert has_element?(view, ~s(#job-events-#{a.seq}[data-minute="#{first_minute}"]))
      refute has_element?(view, "#job-events-#{b.seq}[data-minute]")
      assert has_element?(view, ~s(#job-events-#{c.seq}[data-minute="#{next_minute}"]))

      view |> element("#job-raw-toggle") |> render_click()
      assert has_element?(view, ~s(#job-raw-#{a.seq}[data-minute="#{first_minute}"]))
      refute has_element?(view, "#job-raw-#{b.seq}[data-minute]")
    end

    test "a finished job's stream ends with its outcome", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "max_turns", "refinement.md")

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert text(view, "#job-stream-end") =~ ~r/^finished · budget_exhausted · \d\d:\d\d:\d\d$/
    end

    # Claude Code turns every `system` message into a `notice`, and the counter alone
    # outnumbered everything else in the stream on the dev node. Recorded, and behind their count.
    test "hides the harness's own telemetry until asked", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = run_pending(ticket, "success", "refinement.md")

      harness!(job, "job.harness.notice", %{
        "subtype" => "plugin_install",
        "raw" => %{"tokens" => 128}
      })

      {:ok, view, html} = live(conn, page(project, ticket, job))

      refute html =~ "plugin_install"
      assert html =~ "Show 1 harness notices"
      assert html =~ "Reading the plan."

      shown = render_click(view, "notices")

      assert shown =~ "plugin_install"
      assert shown =~ "Hide 1 harness notices"
    end
  end

  # **A credential's name is its owner's** (`docs/design/ui.md` § The job page, ticket 105): the
  # *credential* fact and the runs' *on {name}* say it to the person whose it is; anybody else is
  # told only that a run was on another member's credential, and a run a usage limit ended says so
  # to everyone.
  describe "the credential a job ran on" do
    setup %{user: user, project: project, ticket: ticket} do
      mine =
        Forge.ForgeFixtures.pool!(
          project,
          Forge.ForgeFixtures.credential_fixture(user, %{name: "<i>my-account</i>"})
        )

      stranger = Forge.AccountsFixtures.user_fixture()

      theirs =
        Forge.ForgeFixtures.pool!(
          project,
          Forge.ForgeFixtures.credential_fixture(stranger, %{name: "the-strangers-account"})
        )

      job = run_pending(ticket)
      [%{worker_id: worker} | _] = Forge.Jobs.Runs.for_job(job.id)
      Repo.delete_all(from r in Run, where: r.job_id == ^job.id)
      now = DateTime.utc_now(:second)

      insert = fn attrs ->
        Repo.insert!(
          struct(
            Run,
            Map.merge(
              %{job_id: job.id, worker_id: worker, started_at: now, finished_at: now},
              attrs
            )
          )
        )
      end

      %{job: job, mine: mine, theirs: theirs, insert: insert}
    end

    test "the fact names it to its owner and is not a row for anybody else", ctx do
      %{conn: conn, project: project, ticket: ticket, job: job, mine: mine, theirs: theirs} = ctx

      # Set on the row, not through the struct made before the job's own pick: a change to what the
      # struct already holds would be no change at all.
      set = fn id ->
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [credential_id: id])
      end

      set.(mine.id)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert has_element?(view, "#job-credential", "<i>my-account</i>")
      # As text, not as markup.
      refute render(view) =~ "<i>my-account</i>"
      assert render(view) =~ ~s(title="&lt;i&gt;my-account&lt;/i&gt;")

      set.(theirs.id)
      {:ok, view, html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-credential")
      refute html =~ "the-strangers-account"

      set.(nil)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-credential")
    end

    test "each run says what it ran on, and how a usage limit ended it", ctx do
      %{conn: conn, project: project, ticket: ticket, job: job, mine: mine, theirs: theirs} = ctx

      limited = ctx.insert.(%{credential_id: mine.id})
      other = ctx.insert.(%{credential_id: theirs.id})
      none = ctx.insert.(%{credential_id: nil})

      {:ok, _event} =
        Forge.Events.append("job.rate_limited", :system, %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{"credential_id" => mine.id, "status" => "rejected", "run_id" => limited.id}
        })

      {:ok, view, html} = live(conn, page(project, ticket, job))

      assert has_element?(view, "#run-#{limited.id}-credential", "on <i>my-account</i>")
      assert has_element?(view, "#run-#{limited.id}-limited", "stopped by its usage limit")

      assert has_element?(
               view,
               "#run-#{other.id}-credential",
               "on another member's credential"
             )

      refute has_element?(view, "#run-#{other.id}-limited")
      refute html =~ "the-strangers-account"
      refute has_element?(view, "#run-#{none.id}-credential")
      refute has_element?(view, "#run-#{none.id}-limited")
    end

    test "a run a usage limit ended says so to a person whose credential it was not", ctx do
      %{conn: conn, project: project, ticket: ticket, job: job, theirs: theirs} = ctx
      run = ctx.insert.(%{credential_id: theirs.id})

      {:ok, _event} =
        Forge.Events.append("job.rate_limited", :system, %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{"credential_id" => theirs.id, "status" => "rejected", "run_id" => run.id}
        })

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert has_element?(view, "#run-#{run.id}-limited", "stopped by its usage limit")
      refute has_element?(view, "#run-#{run.id}-credential", "the-strangers-account")
    end

    # A report from before the field named no run: nothing is said of the runs it might have ended.
    test "a report that names no run limits none", ctx do
      %{conn: conn, project: project, ticket: ticket, job: job, mine: mine} = ctx
      run = ctx.insert.(%{credential_id: mine.id})

      {:ok, _event} =
        Forge.Events.append("job.rate_limited", :system, %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{"credential_id" => mine.id, "status" => "rejected"}
        })

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#run-#{run.id}-limited")
    end
  end

  # The way forward's bar and sheet are the ticket's own (`docs/design/ui.md` § The way forward,
  # ticket 107): what waits on a person is decided from the page of the run that led to it, with the
  # same operations and the same guards.
  describe "the way forward" do
    import ForgeTest.Way

    defp pend_approval(ticket) do
      {:ok, _version} =
        Forge.Artifacts.record_version(ticket.id, "refinement.md", :document, :system, %{
          content: "---\noutcome: done\n---\n# Refinement\n"
        })

      ticket
      |> Ecto.Changeset.change(
        status: :active,
        pending_transition: %{
          "from" => "refining",
          "to" => "planning",
          "outcome" => "done",
          "approve" => ["refinement.md"]
        }
      )
      |> Repo.update!()
    end

    defp finished_and_stuck(ticket) do
      [job] = Jobs.for_ticket(ticket.id)
      job = progress!(job, %{status: :finished, outcome: :converged})

      {:ok, _version} =
        Forge.Artifacts.record_version(ticket.id, "refinement.md", :document, :system, %{
          content: "---\noutcome: done\n---\n# Refinement\n"
        })

      {:ok, _stuck} = Forge.Engine.stick(Tickets.get!(ticket.id), "a reason")
      job
    end

    test "a ticket that waits on an approval is decided from the job's page", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      pend_approval(ticket)

      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert has_element?(
               view,
               "#frame-composer #way-bar #way-forward",
               "Approve, go to planning"
             )

      # One press, on what the bar drew.
      view |> form("#way-forward-form") |> render_submit()

      assert %{state: "planning", pending_transition: nil} = Tickets.get!(ticket.id)
      refute has_element?(view, "#way-bar #way-forward", "Approve")
    end

    test "a stuck ticket's ways are the sheet's, and a way is taken through its operation", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = finished_and_stuck(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))

      assert has_element?(view, "#frame-composer #way-bar #way-other", "Pick a way forward")
      open!(view)
      assert has_element?(view, ~s(#way-sheet input[value="to:planning"]))
      assert take_disabled?(view)

      take(view, "to:planning")

      assert %{state: "planning", status: :active} = Tickets.get!(ticket.id)
      refute has_element?(view, "#way-sheet")
    end

    test "nothing waiting draws no bar", %{conn: conn, project: project, ticket: ticket} do
      [job] = Jobs.for_ticket(ticket.id)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#way-bar")
    end

    # The page stays connected after its viewer leaves the project: a press is checked against who
    # they are when it arrives (`Forge.Operator`), as on the ticket's own page.
    test "a press by somebody no longer in the project decides nothing", %{
      user: admin,
      project: project,
      ticket: ticket
    } do
      [job] = Jobs.for_ticket(ticket.id)
      pend_approval(ticket)

      member = Forge.AccountsFixtures.user_fixture()
      {:ok, _} = Projects.put_member(project, member, :member, admin)
      {:ok, view, _html} = live(log_in_user(build_conn(), member), page(project, ticket, job))
      :ok = Projects.remove_member(project, member, admin)

      ExUnit.CaptureLog.capture_log(fn ->
        view |> form("#way-forward-form") |> render_submit()
      end)

      assert %{state: "refining"} = Tickets.get!(ticket.id)
      assert Tickets.get!(ticket.id).pending_transition != nil
    end
  end

  # Stop (`docs/design/ui.md` § The job page, ticket 107): a hold and a stop, the two operations that
  # exist, from the page of the run they stop.
  describe "Stop" do
    defp running!(ticket) do
      [job] = Enum.filter(Jobs.for_ticket(ticket.id), &(&1.status == :pending))
      progress!(job, %{status: :running})
    end

    defp types(ticket), do: ticket.id |> Forge.Events.for_ticket() |> Enum.map(& &1.type)

    test "is drawn for a running job of the ticket's state, and for no other", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = running!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      assert has_element?(view, "#job-stop-ask", "Stop")
      assert text(view, "#job-stop-confirm") =~ "put on hold"
      assert text(view, "#job-stop-confirm") =~ "runs again when you release"

      # A job of another state than the ticket's now.
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [state: "elsewhere"])
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-stop-ask")
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [state: ticket.state])

      # A run that is over.
      progress!(job, %{status: :finished, outcome: :cancelled})
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-stop-ask")
      progress!(job, %{status: :running, outcome: nil})

      # A ticket that is no longer open.
      Repo.update_all(from(t in Tickets.Ticket, where: t.id == ^ticket.id),
        set: [status: :cancelled]
      )

      {:ok, view, _html} = live(conn, page(project, ticket, job))
      refute has_element?(view, "#job-stop-ask")
    end

    test "puts the ticket on hold as the person and stops the run", %{
      conn: conn,
      user: user,
      project: project,
      ticket: ticket
    } do
      job = running!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))

      view |> element("#job-stop") |> render_click()

      assert Tickets.get!(ticket.id).held_at
      assert %Job{status: :finished, outcome: :cancelled} = Jobs.get!(job.id)

      assert %{actor: %{"kind" => "user", "id" => id}} =
               ticket.id |> Forge.Events.for_ticket() |> Enum.find(&(&1.type == "ticket.held"))

      assert id == user.id
      assert "ticket.stopped" in types(ticket)
      refute has_element?(view, "#job-stop-ask")
      refute has_element?(view, "#job-stop-refusal")
    end

    test "on a ticket already on hold it only stops", %{
      conn: conn,
      user: user,
      project: project,
      ticket: ticket
    } do
      job = running!(ticket)
      {:ok, _held} = Forge.Operator.hold(Tickets.get!(ticket.id), user)
      {:ok, view, _html} = live(conn, page(project, ticket, job))

      view |> element("#job-stop") |> render_click()

      assert %Job{status: :finished, outcome: :cancelled} = Jobs.get!(job.id)
      assert Enum.count(types(ticket), &(&1 == "ticket.held")) == 1
      assert Enum.count(types(ticket), &(&1 == "ticket.stopped")) == 1
      refute has_element?(view, "#job-stop-refusal")
    end

    test "a run that ended before the press is refused in words, and nothing is held", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = running!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      # Over, with nothing telling the page.
      progress!(job, %{status: :finished, outcome: :cancelled})

      view |> element("#job-stop") |> render_click()

      assert text(view, "#job-stop-refusal") =~ "not running any more"
      refute Tickets.get!(ticket.id).held_at
      refute "ticket.held" in types(ticket)
      refute "ticket.stopped" in types(ticket)
    end

    # A press names the run it was drawn on: attempt 1 ended and the retry's attempt 2 runs in the
    # same state when the press for attempt 1 arrives. Stopping attempt 2 is not what was pressed.
    test "a press drawn on an attempt that ended does not stop the one that runs now", %{
      conn: conn,
      user: user,
      project: project,
      ticket: ticket
    } do
      first = running!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, first))

      # Attempt 1 failed, the person ran the state again, and attempt 2 is running: all before the
      # press for attempt 1 arrives.
      progress!(first, %{status: :finished, outcome: :error})
      {:ok, stuck} = Forge.Engine.stick(Tickets.get!(ticket.id), "boom")
      {:ok, _} = Forge.Operator.retry(stuck, user)
      second = running!(ticket)
      assert second.id != first.id

      # The page may already have been told and have dropped the button; the press is the event a
      # page drawn before that sends.
      render_hook(view, "job:stop", %{})

      assert text(view, "#job-stop-refusal") =~ "not running any more"
      assert %Job{status: :running} = Jobs.get!(second.id)
      refute Tickets.get!(ticket.id).held_at
    end

    # Crafted presses are refusals, never a crashed page: no job to extend, and no step to accept
    # on a page that is not a conversation.
    test "a crafted way press does nothing and the page survives", %{
      conn: conn,
      project: project,
      ticket: ticket
    } do
      job = running!(ticket)
      {:ok, view, _html} = live(conn, page(project, ticket, job))
      before = length(types(ticket))

      render_hook(view, "way:take", %{"way" => "extend"})
      render_hook(view, "way:take", %{"way" => "accept:done"})
      render_hook(view, "way:take", %{"way" => "nonsense"})

      assert Process.alive?(view.pid)
      assert length(types(ticket)) == before
    end

    # The page stays connected after its viewer leaves the project: a press is checked against who
    # they are when it arrives (`Forge.Operator.hold/2`).
    test "a press by somebody no longer in the project holds and stops nothing", %{
      user: admin,
      project: project,
      ticket: ticket
    } do
      member = Forge.AccountsFixtures.user_fixture()
      {:ok, _} = Projects.put_member(project, member, :member, admin)
      job = running!(ticket)
      {:ok, view, _html} = live(log_in_user(build_conn(), member), page(project, ticket, job))
      :ok = Projects.remove_member(project, member, admin)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          view |> element("#job-stop") |> render_click()
        end)

      refute Tickets.get!(ticket.id).held_at
      assert %Job{status: :running} = Jobs.get!(job.id)
      assert log =~ ":forbidden"
      refute "ticket.held" in types(ticket)
    end
  end
end
