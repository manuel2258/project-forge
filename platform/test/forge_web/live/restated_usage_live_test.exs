defmodule ForgeWeb.RestatedUsageLiveTest do
  @moduledoc """
  The job page's run line after past runs are restated from their kept results
  (`Forge.Jobs.Restate`, ticket 122): a run recorded from a placeholder stream is drawn with the
  output its results say, in its kinds line and in its windows figure.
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
    # The windows figure follows: 694 + 343,117 * 5.
    assert has_element?(view, ~s(#run-#{run.id} [title="1,716,279 weighted tokens"]))
  end
end
