defmodule ForgeWeb.RestatedUsageLiveTest do
  @moduledoc """
  The job page's run line after past runs are restated from their kept results
  (`Forge.Jobs.Restate`, ticket 122): a run recorded from a placeholder stream is drawn with the
  output its results say, in its kinds line and in its windows figure; and, since ticket 120, a run
  that has its tokens per model lists them, one head line per model with its class and its share of
  the run, the tokens beneath, and a flag on a Claude model in no class.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ForgeFixtures
  import Phoenix.LiveViewTest

  alias Forge.Jobs.Restate
  alias Forge.Repo

  setup :register_and_log_in_user

  test "a run recorded from placeholders shows the real output once restated", %{
    conn: conn,
    user: user
  } do
    project = project_fixture()
    join!(project, user, :member)
    ticket = ticket_fixture(%{project: project})
    job = job_fixture(%{ticket: ticket})
    started = DateTime.add(DateTime.utc_now(:second), -600, :second)
    finished = DateTime.add(started, 300, :second)
    old = %{input: 694, cache_write: 0, cache_read: 0, output: 3_706}

    run =
      run!(job,
        started_at: started,
        finished_at: finished,
        tokens: old,
        usage: ForgeCore.Usage.weigh(old)
      )

    Repo.query!(
      "INSERT INTO events (job_id, ticket_id, actor, type, payload, inserted_at) " <>
        ~s|VALUES ($1, $2, '{"kind":"system","id":null}'::jsonb, 'job.harness.finished', $3::jsonb, $4)|,
      [
        Ecto.UUID.dump!(job.id),
        Ecto.UUID.dump!(ticket.id),
        %{
          "raw" => %{
            "model_usage_since_last_result" => %{
              "opus" => %{"inputTokens" => 694, "outputTokens" => 343_117}
            }
          }
        },
        NaiveDateTime.add(DateTime.to_naive(started), 100)
      ]
    )

    path = ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}"

    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#run-#{run.id}", "3706 output")

    Restate.run(Repo)

    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#run-#{run.id}", "343117 output")
    refute has_element?(view, "#run-#{run.id}", "3706 output")
    # Restated by model: the one model the results name is the run's one part.
    assert has_element?(view, "#run-#{run.id}-model-0", "opus")
    assert has_element?(view, "#run-#{run.id}-model-0", "· opus")
    # The windows figure follows: 694 + 343,117 * 5.
    assert has_element?(view, ~s(#run-#{run.id} [title="1,716,279 weighted tokens"]))
  end

  describe "a run's tokens per model" do
    defp kinds(input, output \\ 0),
      do: %{input: input, cache_write: 0, cache_read: 0, output: output}

    defp page(%{conn: conn, user: user}, harness \\ nil) do
      project = project_fixture()
      join!(project, user, :member)
      ticket = ticket_fixture(%{project: project})

      job =
        job_fixture(if harness, do: %{ticket: ticket, harness: harness}, else: %{ticket: ticket})

      {job, ~p"/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}", conn}
    end

    defp finished_run(job, attrs) do
      started = DateTime.add(DateTime.utc_now(:second), -600, :second)
      run!(job, [started_at: started, finished_at: DateTime.add(started, 300, :second)] ++ attrs)
    end

    test "each model has a head line with its class and share, and its tokens beneath", context do
      {job, path, conn} = page(context)

      # Haiku 80,000 fresh input (2,000), Opus 1,000 (1,000), a model in no class 100 (100), and 500
      # that no name accounts for, at the common weights (500).
      models = %{
        "claude-opus-5-5" => kinds(1_000),
        "claude-haiku-5-5" => kinds(80_000),
        "claude-nova-6" => kinds(100)
      }

      run = finished_run(job, tokens: kinds(81_600), models: models, usage: 3_600)

      {:ok, view, _html} = live(conn, path)
      id = "#run-#{run.id}"

      # Heaviest first, the part no name accounts for last, whatever it weighs.
      assert has_element?(view, "#{id}-model-0", "claude-haiku-5-5")
      assert has_element?(view, "#{id}-model-0", "· haiku")
      assert has_element?(view, "#{id}-model-0", "80k fresh input")
      assert has_element?(view, ~s(#{id}-model-0 [title="2,000 weighted tokens"]))
      assert has_element?(view, "#{id}-model-1", "· opus")
      assert has_element?(view, ~s(#{id}-model-1 [title="1,000 weighted tokens"]))
      assert has_element?(view, "#{id}-model-2", "claude-nova-6")
      # No class beside its name (the kinds line has its own dots).
      refute has_element?(view, "#{id}-model-2 .job-run-model .flex-none")
      assert has_element?(view, "#{id}-model-3", "model not recorded")
      assert has_element?(view, "#{id}-model-3", "500 fresh input")
      # The shares are the run's figure split, and add up to it.
      assert has_element?(view, ~s(#{id}-model-3 [title="500 weighted tokens"]))
      assert has_element?(view, ~s(#{id} > .job-run-head [title="3,600 weighted tokens"]))
      # Each share is drawn in windows.
      assert has_element?(view, "#{id}-model-1", ForgeWeb.Format.windows(1_000))
    end

    test "a Claude model in no class is flagged, and neither a class nor the unrecorded part is",
         context do
      {job, path, conn} = page(context)

      run =
        finished_run(job,
          tokens: kinds(1_600),
          models: %{"claude-opus-5-5" => kinds(1_000), "claude-nova-6" => kinds(100)},
          usage: 1_600
        )

      {:ok, view, _html} = live(conn, path)
      id = "#run-#{run.id}"
      flag = "in no model class: counted at the common weights"

      assert has_element?(view, "#{id}-model-0", "· opus")
      refute has_element?(view, "#{id}-model-0", flag)
      assert has_element?(view, "#{id}-model-1 .text-warning", flag)
      # The remainder, 500 input, is "model not recorded" and unflagged.
      assert has_element?(view, "#{id}-model-2", "model not recorded")
      refute has_element?(view, "#{id}-model-2", flag)
    end

    test "a Codex model is never flagged", context do
      {job, path, conn} = page(context, "codex")

      run =
        finished_run(job, tokens: kinds(100), models: %{"gpt-5-codex" => kinds(100)}, usage: 100)

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#run-#{run.id}-model-0", "gpt-5-codex")
      refute has_element?(view, "#run-#{run.id}", "in no model class")
    end

    test "a run with no tokens per model is drawn as one line, and a converted one says so",
         context do
      {job, path, conn} = page(context)
      plain = finished_run(job, tokens: kinds(700, 3), usage: 715)

      converted =
        finished_run(job, tokens: nil, usage: 1_000)
        |> Ecto.Changeset.change(converted: true)
        |> Repo.update!()

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#run-#{plain.id}", "700 fresh input")
      refute has_element?(view, "#run-#{plain.id}-model-0")
      refute has_element?(view, "#run-#{plain.id}", "in no model class")
      assert has_element?(view, "#run-#{converted.id}", "converted from dollars")
      refute has_element?(view, "#run-#{converted.id}-model-0")
    end

    test "a share too small for a weighted token is under a hundredth of a window, not none",
         context do
      {job, path, conn} = page(context)
      # Opus's 10 input and Haiku's 1 share a figure of 10: Haiku's share is nothing whole.
      run =
        finished_run(job,
          tokens: kinds(11),
          models: %{"claude-opus-5-5" => kinds(10), "claude-haiku-5-5" => kinds(1)},
          usage: 10
        )

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#run-#{run.id}-model-1", "· haiku")
      assert has_element?(view, "#run-#{run.id}-model-1", "<0.01 windows")
    end

    test "a name is drawn as text and a long one is cut to the line with the whole in its title",
         context do
      {job, path, conn} = page(context)
      hostile = "<script>alert(1)</script>"
      long = String.duplicate("x", 300)

      run =
        finished_run(job,
          tokens: kinds(300),
          models: %{hostile => kinds(100), long => kinds(200)},
          usage: 300
        )

      {:ok, view, html} = live(conn, path)
      refute html =~ "<script>alert(1)"
      assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert has_element?(view, ~s(#run-#{run.id}-model-0 .truncate[title="#{long}"]))
      assert has_element?(view, "#run-#{run.id}-model-1 .truncate", hostile)
    end
  end
end
