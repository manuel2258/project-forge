defmodule Forge.Look.Setups.Sorting do
  @moduledoc """
  One backlog to sort (`docs/design/ui.md` § The backlog page, § The queue): a project with a current
  milestone whose tickets have priorities, one of them waiting on another, tickets in no milestone,
  and **two new proposals waiting in the queue** — one of a ticket's job, with a suggested priority
  and dependency, and one more, so the item says *1 of 2*. Users: `member` (a project admin).
  Paths: `queue`, `backlog`, `milestone`, `details` (the waiting ticket's details), `source` (the
  ticket whose job proposed) and `new` (the ticket form).

  Every name is made up.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures

  alias Ecto.Multi
  alias Forge.{Milestones, Proposals, Repo}
  alias ForgeCore.Proposal

  @impl true
  def build do
    member = user_fixture()
    project = project_fixture(%{name: Forge.Look.Setups.name("look-sorting")}) |> join!(member)
    actor = {:user, member.id}

    {:ok, current} =
      Milestones.create(
        project,
        %{name: "0.4 · saves", description: "Scores and settings survive a restart."},
        actor
      )

    {:ok, _} = Milestones.set_current(project.id, current.id, actor)

    first = place!(project, "Persist the high score table across restarts", current, member)
    waiting = place!(project, "Show the table on the title screen", current, member)

    urgent =
      place!(
        project,
        "Fix the crash when the save folder is read-only, on every platform",
        current,
        member
      )

    later = place!(project, "Tidy the settings menu", nil, member)

    {:ok, _} = Milestones.set_priority(urgent, :high, actor)
    {:ok, _} = Milestones.set_priority(later, :low, actor)
    {:ok, _} = Forge.Tickets.Dependencies.add(waiting, first.number, actor)

    source = place!(project, "Write the save format", current, member)

    propose!(source, %{
      "cache.md" => "# Cache textures by content hash\n\nEvery push rebuilds all of them.",
      "version.md" =>
        "---\npriority: high\ndepends: [#{first.number}]\n---\n" <>
          "# Put a version number in every save file\n\n" <>
          "A save written today cannot be told from one written after the format changes, so the " <>
          "first change to it would read old saves as damaged ones. A version number in the " <>
          "header, checked on load, keeps every player's scores.\n\n" <>
          "## What it takes\n\nOne field, one check, and a test with a save of each version."
    })

    base = "/projects/#{project.name}"

    %{
      users: %{"member" => member},
      paths: %{
        "queue" => "/",
        "backlog" => base <> "/backlog",
        "milestone" => base <> "/milestones/#{current.id}",
        "details" => "/tickets/#{project.name}/#{waiting.number}?details=1",
        "source" => "/tickets/#{project.name}/#{source.number}?details=1",
        "new" => "/tickets/new?project=#{project.name}"
      }
    }
  end

  defp place!(project, title, milestone, member) do
    ticket = ticket_fixture(%{project: project, title: title})

    {:ok, placed} =
      Milestones.set_ticket_milestone(ticket, milestone && milestone.id, {:user, member.id})

    {:ok, held} = Forge.Engine.hold(placed, {:user, member.id})
    held
  end

  # A proposal of the ticket's job, recorded as a result records one, so that it is in the queue.
  defp propose!(ticket, files) do
    job = job_fixture(%{ticket: ticket})
    proposals = Map.new(files, fn {file, text} -> {file, Proposal.parse!(text)} end)

    {:ok, changes} =
      Multi.new() |> Proposals.put_from_result(job, proposals, %{}) |> Repo.transaction()

    Proposals.announce(changes)
  end
end
