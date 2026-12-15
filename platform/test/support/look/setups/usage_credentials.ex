defmodule Forge.Look.Setups.UsageCredentials do
  @moduledoc """
  A member's credentials as ticket 116 draws them (`docs/design/ui.md` § Usage, § Account settings):
  a Max, running two jobs and a chat in projects the member is in and a job in one they are not; a Pro; a Custom one
  that is rate-limited until later; a Team Standard held off by a rule; one with no plan and no
  windows yet; and one whose name is long and has markup in it. A colleague's credential is in
  `game`'s pool, which the panel on that project counts and never names.

  Users: `member`. Paths: `usage`, `project` (`game`, for the panel over its pool), `settings`.

  The values are made up and none is a real credential (`docs/design/look.md` § Only made-up data).
  """

  @behaviour Forge.Look.Setups

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.UsageFixtures

  alias Forge.Credentials.Rules
  alias Forge.Jobs.Job
  alias Forge.Look.Setups
  alias Forge.Repo

  @impl true
  def build do
    member = user_fixture()
    game = project_fixture(%{name: Setups.name("game")}) |> join!(member)
    forge = project_fixture(%{name: Setups.name("forge")}) |> join!(member)
    elsewhere = project_fixture(%{name: Setups.name("somewhere-else")})
    now = DateTime.utc_now(:second)

    five_hour = DateTime.add(now, 72 * 60)
    week = DateTime.add(now, 2 * 86_400 + 3 * 3_600)

    max = pool!(game, credential_fixture(member, name: "work-max", weight_plan: "max"))
    pool!(forge, max)
    reported!(game, max, %{"five_hour" => {0.95, five_hour}, "seven_day" => {0.70, week}})

    pro = pool!(game, credential_fixture(member, name: "spare-pro", weight_plan: "pro"))

    reported!(game, pro, %{
      "five_hour" => {0.87, DateTime.add(now, 40 * 60)},
      "seven_day" => {0.56, week}
    })

    custom =
      pool!(
        game,
        credential_fixture(member,
          name: "limited-custom",
          weight_plan: "custom",
          weight_five_hour: Decimal.new("2.5"),
          weight_weekly: Decimal.new("2")
        )
      )

    limit!(game, custom, DateTime.add(now, 95 * 60))

    team =
      pool!(game, credential_fixture(member, name: "weekend-off", weight_plan: "team_standard"))

    reported!(game, team, %{"five_hour" => {0.20, five_hour}, "seven_day" => {0.10, week}})
    switch_off!(member, team)

    pool!(game, credential_fixture(member, name: "new-key"))

    long = "<b>a-very-long-credential-name</b> that must be cut to its card, never widen the page"
    pool!(game, credential_fixture(member, name: long, weight_plan: "max"))

    colleague = member_fixture(game)
    theirs = pool!(game, credential_fixture(colleague, name: "colleague-max", weight_plan: "max"))
    reported!(game, theirs, %{"five_hour" => {0.40, five_hour}})

    running!(game, forge, elsewhere, max, now)

    %{
      users: %{"member" => member},
      paths: %{
        "usage" => "/usage",
        "project" => "/projects/#{game.name}",
        "settings" => "/users/settings"
      }
    }
  end

  defp running!(game, forge, elsewhere, credential, now) do
    ticket = ticket_fixture(%{project: game, title: "Persist the high score table", number: 41})

    job =
      %{ticket: ticket, state: "implementing", attempt: 2}
      |> job_fixture()
      |> Job.progress_changeset(%{status: :running})
      |> Repo.update!()

    spent!(job, credential, 220_000, now, open: true)

    chat = chat_fixture(%{project: game, status: :running})
    spent!(chat, credential, 110_000, now, open: true)

    review =
      ticket_fixture(%{project: forge, title: "Retry backoff for the worker socket", number: 118})

    %{ticket: review, state: "review", attempt: 1}
    |> job_fixture()
    |> Job.progress_changeset(%{status: :running})
    |> Repo.update!()
    |> spent!(credential, 90_000, now, open: true)

    hidden = ticket_fixture(%{project: elsewhere, title: "Not the member's to read"})

    %{ticket: hidden, state: "implementing", attempt: 1}
    |> job_fixture()
    |> Job.progress_changeset(%{status: :running})
    |> Repo.update!()
    |> spent!(credential, 50_000, now, open: true)
  end

  # Limited the way a harness says it: a rejected report from a run on the credential.
  defp limit!(project, credential, until) do
    chat = chat_fixture(%{project: project})
    Repo.update_all(from(j in Job, where: j.id == ^chat.id), set: [credential_id: credential.id])

    :ok =
      Forge.Jobs.record_harness_event(chat.id, %{
        type: "job.harness.rate_limit",
        payload: %{
          status: "rejected",
          rate_limit_type: "five_hour",
          resets_at: DateTime.to_unix(until)
        }
      })
  end

  defp switch_off!(member, credential) do
    {:ok, rule} =
      Rules.create_rule(member, %{"name" => "weekend-off", "kind" => "always", "effect" => "off"})

    {:ok, set} = Rules.create_ruleset(member, %{"name" => "parked", "rules" => [rule.id]})
    {:ok, _} = Rules.follow(member, credential.id, set.id)
  end
end
