defmodule Forge.Look.Setups.OwnWorkflow do
  @moduledoc """
  A ticket that may change its own workflow (ticket 108, `docs/design/own-workflow.md`,
  `docs/design/ui.md` § The details): tickets of one project, each in the shape one screen of the
  ticket draws differently — the switch off; the switch on and the pin read from the ticket's own
  branch; the same switched off again, still on its own workflow; a change that could not be
  applied; and a job whose push was refused for changing `.forge/` with the switch off. Those are
  made from fixtures, with no repository. A second project has a repository and a milestone, for
  the new-ticket form and the chat's merge row (`ui.md` § A chat): a conversation about a ticket
  whose switch is on, with a commit and a commit message to merge, once where the ticket takes it
  (held, nothing running) and once where its own job refuses it.

  Users: `member` (a project admin). Paths: `off`, `on`, `refused` (and each with `_details`, the
  details open), `off_branch_details`, `push_refused`, `new` (the new-ticket form), `chat`,
  `chat_refused`.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.ProjectFixtures, only: [commit_files!: 3]

  alias Forge.{Conversations, Engine, Events, Jobs, Milestones, Projects, Repo, Tickets}

  @workflow """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
    review_ready: {}
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: review_ready }
    - { from: review_ready, to: merged, approve: [changeset] }
  limits:
    ticket_tokens: 5M
  """

  @impl true
  def build do
    member = user_fixture()
    project = project_fixture(%{name: Forge.Look.Setups.name("look-own")}) |> join!(member)

    off = ticket_fixture(%{project: project, title: "Persist the high score table"})
    on = project |> ticket_fixture(2, "Add a lint step to the checks") |> from_branch!()
    refused = project |> ticket_fixture(3, "Rename the check command") |> refused!()
    pushed = ticket_fixture(%{project: project, number: 4, title: "Tidy the prompts"})

    off_branch =
      project
      |> ticket_fixture(5, "Cache the asset downloads")
      |> from_branch!()
      |> Ecto.Changeset.change(workflow_edits: false)
      |> Repo.update!()

    job = job_fixture(%{ticket: pushed, state: "implementing"})
    push_refused!(pushed, job)
    {repository, chat, chat_refused} = chats!(member)

    page = &"/tickets/#{project.name}/#{&1.number}"

    %{
      users: %{"member" => member},
      paths: %{
        "off" => page.(off),
        "on" => page.(on),
        "refused" => page.(refused),
        "off_details" => page.(off) <> "?details=1",
        "on_details" => page.(on) <> "?details=1",
        "refused_details" => page.(refused) <> "?details=1",
        "off_branch_details" => page.(off_branch) <> "?details=1",
        "push_refused" => "#{page.(pushed)}/jobs/#{job.id}",
        "new" => "/tickets/new?project=#{repository.name}",
        "chat" => "/chats/#{chat.id}?tab=talk",
        "chat_refused" => "/chats/#{chat_refused.id}?tab=talk"
      }
    }
  end

  # A repository of their own: a merge row is drawn only for commits that are really on a branch.
  defp chats!(member) do
    name = Forge.Look.Setups.name("look-own-chat")
    # A repository registered by name outlives the run that made it (`Projects.repos_dir/0`).
    File.rm_rf!(Path.join(Projects.repos_dir(), name <> ".git"))
    {:ok, project} = Projects.register_named(name, "main", member)
    {:ok, _milestone} = Milestones.create(project, %{name: "First release"}, {:user, member.id})

    commit_files!(Projects.repo_path(project), "main", %{
      "README.md" => "# Game\n",
      ".forge/workflow.yml" => @workflow,
      ".forge/agents/implement.md" => "Implement.\n"
    })

    {project, chat!(project, member, "Add a lint step to the checks", true),
     chat!(project, member, "Rename the check command", false)}
  end

  defp chat!(project, member, title, held?) do
    attrs = %{title: title, on_hold: held?}
    {:ok, ticket} = Tickets.admit(project, attrs, {:user, member.id})
    ticket = ticket |> Ecto.Changeset.change(workflow_edits: true) |> Repo.update!()
    {:ok, chat} = Conversations.open(project, "Raise the turn budget", ticket: ticket)

    commit_files!(Projects.repo_path(project), Jobs.chat_branch(chat), %{
      ".forge/workflow.yml" => String.replace(@workflow, "turns: 20", "turns: 30")
    })

    {:ok, chat} =
      Conversations.record_turn(chat, %{
        "turn" => 1,
        "harness" => %{"turns" => 1, "cost_usd" => 0.02, "session_id" => "look"},
        "documents" => %{"commit-message" => "Raise the implementer's turn budget\n"}
      })

    chat
  end

  defp ticket_fixture(project, number, title),
    do:
      Forge.ForgeFixtures.ticket_fixture(%{
        project: project,
        number: number,
        branch: "ticket/#{number}",
        title: title
      })

  defp from_branch!(ticket),
    do:
      ticket
      |> Ecto.Changeset.change(
        workflow_edits: true,
        workflow_from: :branch,
        baseline_secrets: [],
        workflow_commit: String.duplicate("b", 40)
      )
      |> Repo.update!()

  defp refused!(ticket) do
    ticket = from_branch!(ticket)

    facts = %{
      "commit" => String.duplicate("c", 40),
      "code" => "invalid",
      "why" => "state \"review_ready\" cannot be reached from \"implementing\"",
      "secret" => nil,
      "stays_on" => String.duplicate("b", 40)
    }

    {:ok, stuck} =
      Engine.stick(ticket, "its workflow change was not applied", {:workflow_refused, facts})

    stuck
  end

  defp push_refused!(ticket, job) do
    paths = [".forge/workflows/dev.yml", ".forge/agents/implement.md", ".forge/common.yml"]

    {:ok, _} =
      Events.append("job.push_refused", {:job, job.id}, %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{"paths" => paths, "count" => length(paths)}
      })
  end
end
