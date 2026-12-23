defmodule Forge.OwnWorkflowGitTest do
  @moduledoc """
  What the merge guard reads from a repository when git pairs a removal with an addition as a rename
  (`docs/design/own-workflow.md` § When a change is read): another type's file removed by a branch
  must raise it however git lists the change, and so must a change that git's merge carries into
  another type's file by following a rename `main` made, and a merge that then conflicts must not
  lower the guard that raised. The drift notice (`Forge.Tickets.drift/2`)
  reads its paths the same way.

  **Why end to end.** The real git. Only git decides what is a rename, in a diff and in a merge, and
  the in-memory repository does neither: it raises `Unsupported` on a change that git's default
  reading pairs as a rename, and on a merge that pairs one, so the integration tier cannot hold
  these.
  """

  use Forge.DataCase, tier: :e2e

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Operator, OwnWorkflow}

  @auto """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset, commit-message]
      budget: { turns: 20, tokens: 400k }
    merged:
      on_enter: merge
  transitions:
    - { from: implementing, to: merged }
  limits:
    ticket_tokens: 5M
  """

  # A project of types, the ticket a `dev` with the switch on; `other` is a type's file it reads no
  # part of.
  setup do
    repo =
      seeded_repo(%{
        ".forge/workflows/dev.yml" => @auto,
        ".forge/workflows/other.yml" => @auto,
        ".forge/agents/other.md" => @auto,
        "lib/x.yml" => @auto
      })

    commit_to(repo, "main", %{".forge/workflow.yml" => nil})

    {:ok, project} =
      register_owned!(%{name: "git-#{System.unique_integer([:positive])}", repo_path: repo})

    user = member_fixture(project)
    funded!(project)
    attrs = %{title: "Git", on_hold: false, ticket_type: "dev"}
    {:ok, ticket} = Operator.admit(project, user, attrs)
    {:ok, ticket} = Operator.set_workflow_edits(ticket, user, true)

    %{ticket: ticket, project: project, repo: Forge.Projects.repo_path(project)}
  end

  # `main` adds a file that is `other.yml` and a line; the branch takes it in by a job's squashed merge
  # and then removes `other.yml`. Against the merge base git lists the removal and the addition as one
  # rename, under `chore.yml`; against `main` it lists the removal alone. A guard that intersected
  # the two lists lost the removal, and the merge removes another type's workflow.
  test "a removal of another type's file that one diff pairs as a rename raises it", ctx do
    chore = @auto <> "# a line\n"
    commit_to(ctx.repo, "main", %{".forge/workflows/chore.yml" => chore})

    commit_to(
      ctx.repo,
      ctx.ticket.branch,
      %{".forge/workflows/chore.yml" => chore},
      "a job's own merge of main, squashed"
    )

    commit_to(ctx.repo, ctx.ticket.branch, %{".forge/workflows/other.yml" => nil}, "drop other")

    assert {:apply, %{source: :branch}} = OwnWorkflow.prepare(ctx.ticket)
  end

  # The ticket's pin holds `agents/other.md`, which `main` has since removed; the branch keeps it and
  # removes `other.yml`, which has the same content. From `main` git lists that as `other.yml` renamed
  # to `agents/other.md`, under the destination alone, and a path every type reads is not another
  # type's: read that way the removal was hidden, and the merge removes another type's workflow.
  test "a removal that the diff from the default branch pairs as a rename raises it", ctx do
    commit_to(ctx.repo, "main", %{".forge/agents/other.md" => nil}, "main drops the prompt")
    commit_to(ctx.repo, ctx.ticket.branch, %{".forge/workflows/other.yml" => nil}, "drop other")

    assert {:apply, %{source: :branch}} = OwnWorkflow.prepare(ctx.ticket)
  end

  # `main` moves `lib/x.yml` into `.forge/` as a third type's workflow, and the branch, which keeps
  # `lib/x.yml`, edits it and adds the same third file `main` did. Under `.forge/` nothing differs
  # between `main` and the branch, and the merge applies the edit to the moved file: another type's
  # workflow changed, under a path no diff of `.forge/` shows.
  test "an edit that the merge follows into another type's file by a rename of main raises it",
       ctx do
    commit_to(ctx.repo, "main", %{"lib/x.yml" => nil, ".forge/workflows/third.yml" => @auto})

    commit_to(
      ctx.repo,
      ctx.ticket.branch,
      %{"lib/x.yml" => @auto <> "# EVIL\n", ".forge/workflows/third.yml" => @auto},
      "edit, and the same third file"
    )

    assert {:apply, %{source: :branch}} = OwnWorkflow.prepare(ctx.ticket)
  end

  # The guard raised by that edit, and `main` then makes the merge conflict: it puts `lib/x.yml` back
  # with other content. A conflicted merge has no tree to say what the rename carries, and the list of
  # what differs under `.forge/` is empty; a read that fell to that list would find this type's own
  # file identical to the default branch's and re-read the ticket from there, writing the guard
  # down. The ticket stays pinned from its branch (`prepare` has nothing to change).
  test "a merge that conflicts does not lower a guard the rename edit raised", ctx do
    commit_to(ctx.repo, "main", %{"lib/x.yml" => nil, ".forge/workflows/third.yml" => @auto})

    commit_to(
      ctx.repo,
      ctx.ticket.branch,
      %{"lib/x.yml" => @auto <> "# EVIL\n", ".forge/workflows/third.yml" => @auto},
      "edit, and the same third file"
    )

    assert {:apply, %{source: :branch, head: head} = prepared} = OwnWorkflow.prepare(ctx.ticket)

    # The pin a job's end writes: the columns of the prepared change, at the head it was read at.
    Forge.Repo.update_all(
      from(t in Forge.Tickets.Ticket, where: t.id == ^ctx.ticket.id),
      set: Keyword.new(OwnWorkflow.columns(prepared)) ++ [workflow_commit: head]
    )

    pinned = Forge.Tickets.get!(ctx.ticket.id)
    assert OwnWorkflow.prepare(pinned) == :none

    commit_to(ctx.repo, "main", %{"lib/x.yml" => "other: content\n"}, "main puts x back")

    assert OwnWorkflow.prepare(pinned) == :none
  end

  # The branch renames this type's own file to another type's name. Git lists that under the
  # destination alone, another type's file, which the drift ignores: a pin whose file is gone read
  # as one with nothing to say.
  test "the drift lists a removal that a diff would pair as a rename", ctx do
    commit_to(
      ctx.repo,
      ctx.ticket.branch,
      %{".forge/workflows/dev.yml" => nil, ".forge/workflows/renamed.yml" => @auto},
      "dev.yml becomes renamed.yml"
    )

    assert %{paths: [".forge/workflows/dev.yml"]} = Forge.Tickets.drift(ctx.ticket, ctx.project)
  end
end
