defmodule Forge.Look.Setups.Access do
  @moduledoc """
  A job's and a conversation's access (`docs/design/ui.md` § Access, ticket 109): `game`, where
  `member` and `admin` are members, with

  - `game#41`, whose *implementing* job has asked for more and is **waiting for access** (its run
    stopped for the request and the job is parked, as `Forge.Jobs` leaves it), with a long reason
    that is hostile on purpose (markup, a link, a very long word) and names two projects nobody in
    `game` is in, which the sheet draws as written and cannot grant;
  - `game#42`, whose running job holds what `admin` granted it — documents write, every other area
    read, developer git — unasked, so that its page has *Change it* and *Withdraw*;
  - `game#43`, whose job has no request and no grant, the default;
  - a conversation in `game` that has asked to read `sundive` and whose turn has ended, so it waits
    on its reader.

  Users: `member` (a member, never an admin), `admin`. Paths: `queue`, `asked` (the job asking),
  `granted`, `plain`, `chat` and `chat_details`.

  Made from fixtures with no machine; `game` has a repository of one commit, which a conversation's
  branch needs. The projects named are made up and hold
  nothing.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.ProjectFixtures, only: [commit_files!: 3]

  alias Forge.{Grants, Repo}
  alias Forge.Jobs.Job
  alias Forge.Look.Setups
  alias Forge.Tokens.Areas

  @impl true
  def build do
    member = user_fixture()
    admin = user_fixture()
    name = Setups.name("game")
    File.rm_rf!(Path.join(Forge.Projects.repos_dir(), name <> ".git"))
    {:ok, project} = Forge.Projects.register_named(name, "main", admin)
    commit_files!(Forge.Projects.repo_path(project), "main", %{"README.md" => "# Game\n"})
    funded!(project)
    join!(project, member, :member)

    asked = job_for!(project, 41, "Persist the high score table")
    granted = job_for!(project, 42, "Add a settings screen")
    plain = job_for!(project, 43, "Tidy the build output")

    {:ok, _request, nil} = Grants.request(asked, request())
    asked |> Job.progress_changeset(%{status: :waiting}) |> Repo.update!()

    {:ok, _grant, nil, nil} =
      Grants.grant(granted, admin, %{
        reach: :project,
        projects: [],
        areas: Areas.build(Map.put(Map.new(Areas.areas(), &{&1, :read}), :documents, :write)),
        git: :developer,
        git_ticket_id: nil
      })

    chat = chat!(project)

    :ok =
      Forge.Jobs.record_harness_event(chat.id, %{
        type: "job.harness.text",
        payload: %{text: "I cannot read sundive from here, so I have asked to read its docs."}
      })

    {:ok, _request, nil} =
      Grants.request(chat, %{
        "reason" =>
          "You asked how sundive deploys: I need to read its docs, which I cannot from here.",
        "projects" => ["sundive"],
        "areas" => %{"documents" => "read"}
      })

    {:ok, _chat} =
      Forge.Conversations.record_turn(chat, %{
        "turn" => 1,
        "harness" => %{"turns" => 1, "cost_usd" => 0.02, "session_id" => "look"}
      })

    {:ok, _chat} = Forge.Conversations.ended(Forge.Jobs.get(chat.id), nil, "idle")

    %{
      users: %{"member" => member, "admin" => admin},
      paths: %{
        "queue" => "/",
        "asked" => job_path(project, asked),
        "granted" => job_path(project, granted),
        "plain" => job_path(project, plain),
        "chat" => "/chats/#{chat.id}",
        "chat_details" => "/chats/#{chat.id}?details=1"
      }
    }
  end

  defp request do
    %{
      "reason" =>
        "The refactor touches the shared score format, which lives in sundive and not here. " <>
          "<script>alert('not run')</script> I would like to read **its** documents and write " <>
          "mine " <>
          "[see the notes](https://example.invalid/notes). " <>
          String.duplicate("A_very_long_unbroken_word_that_must_not_widen_the_page_", 6) <>
          "\n\nI also need to push the branch of the sibling ticket so the two meet.",
      "projects" => ["sundive", "a-project-nobody-here-is-in"],
      "areas" => %{"documents" => "write", "tickets" => "read"},
      "git" => "developer"
    }
  end

  defp job_for!(project, number, title) do
    ticket =
      ticket_fixture(%{
        project: project,
        number: number,
        branch: "forge/game-#{number}",
        title: title,
        state: "implementing"
      })

    job =
      job_fixture(%{
        ticket: ticket,
        state: "implementing",
        attempt: 1,
        spec: %{
          "prompt" => "Implement the plan. Run the tests before you say you are done.",
          "branch" => ticket.branch,
          "commit" => "9f3c1a0b2d4e6f8a",
          "env" => "implement",
          "budget" => %{"turns" => 30, "cost" => 4.0},
          "inputs" => [],
          "outcomes" => ["done", "blocked"],
          "produces" => ["summary.md"]
        }
      })

    job
    |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
    |> Repo.update!()
  end

  defp chat!(project) do
    {:ok, chat} = Forge.Conversations.open(project, "How does sundive deploy?")

    chat
    |> Job.progress_changeset(%{status: :running, started_at: DateTime.utc_now(:second)})
    |> Repo.update!()
    |> chat_started!()
  end

  defp job_path(project, job) do
    ticket = Repo.get!(Forge.Tickets.Ticket, job.ticket_id)
    "/tickets/#{project.name}/#{ticket.number}/jobs/#{job.id}"
  end
end
