defmodule ForgeWeb.TokenWordsTest do
  @moduledoc """
  Every word a token's row and its issued band say (`docs/design/ui.md` § Project settings ›
  Tokens). The words are one module's so that the form, the list and the band — on project
  settings and on You — cannot disagree, and each is pinned here as the person reads it.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Git.Token
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.{Areas, ChosenProject, ChosenTicket}
  alias ForgeWeb.TokenWords

  @now ~U[2026-12-01 12:00:00Z]

  defp token(attrs \\ []) do
    struct!(
      Token,
      Map.merge(
        %{
          id: "t1",
          name: "ci",
          owner_id: "u1",
          reach: :every_project,
          areas: Areas.none(),
          git_access: :none,
          register_projects: false,
          chosen_projects: [],
          chosen_tickets: [],
          expires_at: DateTime.add(@now, 5 * 86_400, :second)
        },
        Map.new(attrs)
      )
    )
  end

  defp ctx(extra \\ %{}) do
    Map.merge(
      %{
        member_ids: MapSet.new(["p1", "p2"]),
        project_names: %{"p1" => "forge", "p2" => "sundive", "p3" => "elsewhere"},
        tickets: %{},
        default_branch: nil,
        viewer_id: "u1",
        show_project: true
      },
      extra
    )
  end

  describe "capability" do
    test "is grouped by level, in the form's words, then git, then Register projects" do
      token =
        token(
          areas: Areas.build(tickets: :write, pages: :write, documents: :read, builds: :read),
          git_access: :reader,
          register_projects: true
        )

      assert TokenWords.capability(token, ctx()) ==
               "Write: tickets, pages · Read: documents, build copies · " <>
                 "Git: read every branch · Register projects"
    end

    test "git none is not mentioned, and a token that does nothing says so" do
      assert TokenWords.capability(token(areas: Areas.build(tickets: :read)), ctx()) ==
               "Read: tickets"

      assert TokenWords.capability(token(), ctx()) == "nothing"
    end

    test "Decisions is a write and only a write" do
      assert TokenWords.capability(token(areas: Areas.build(decisions: :write)), ctx()) ==
               "Write: decisions"
    end
  end

  describe "git" do
    test "each of the five choices in the one set of words" do
      assert TokenWords.git(token(git_access: :none), ctx()) == "none"
      assert TokenWords.git(token(git_access: :reader), ctx()) == "read every branch"

      assert TokenWords.git(token(git_access: :developer), ctx()) ==
               "push any open ticket's branch"

      assert TokenWords.git(token(git_access: :admin), ctx(%{default_branch: "main"})) ==
               "push any open ticket's branch and main"

      assert TokenWords.git(token(git_access: :admin), ctx()) ==
               "push any open ticket's branch and the default branch"
    end

    test "a branch token names its ticket, and on You its project" do
      token = token(git_access: :branch, ticket_id: "k1", ref: "refs/heads/ticket/3")
      tickets = %{"k1" => %{number: 3, project_id: "p1"}}

      assert TokenWords.git(token, ctx(%{tickets: tickets})) == "write #3's branch in forge"

      assert TokenWords.git(token, ctx(%{tickets: tickets, show_project: false})) ==
               "write #3's branch"

      # A ticket the page did not look up: the ref says it, whole.
      assert TokenWords.git(token, ctx()) == "write ticket/3"
    end
  end

  describe "reach" do
    test "every project, and a project's token by its project's name" do
      assert TokenWords.reach(token(), ctx()) == "every project"

      project_token = token(owner_id: nil, project_id: "p2", reach: :project)
      assert TokenWords.reach(project_token, ctx(%{member_ids: nil})) == "sundive"
    end

    test "chosen projects by name" do
      token =
        token(
          reach: :projects,
          chosen_projects: [%ChosenProject{project_id: "p1"}, %ChosenProject{project_id: "p2"}]
        )

      assert TokenWords.reach(token, ctx()) == "forge, sundive"
    end

    test "a project the viewer has left is drawn without its name, and counts for nothing" do
      token =
        token(
          reach: :projects,
          chosen_projects: [%ChosenProject{project_id: "p1"}, %ChosenProject{project_id: "p3"}]
        )

      words = TokenWords.reach(token, ctx())

      assert words == "forge, a project you are no longer in"
      refute words =~ "elsewhere"
    end

    test "a deleted project is the same words, and when every one is gone it reaches nothing" do
      deleted = token(reach: :projects, chosen_projects: [%ChosenProject{project_id: nil}])

      assert TokenWords.reach(deleted, ctx()) ==
               "reaches nothing · a project you are no longer in"

      left = token(reach: :projects, chosen_projects: [%ChosenProject{project_id: "p3"}])
      words = TokenWords.reach(left, ctx())
      assert words =~ "reaches nothing"
      refute words =~ "elsewhere"
    end

    test "a ticket token names its tickets, by project" do
      tickets = [
        %ChosenTicket{ticket: %Ticket{number: 14, project_id: "p1"}},
        %ChosenTicket{ticket: %Ticket{number: 3, project_id: "p2"}},
        %ChosenTicket{ticket: %Ticket{number: 12, project_id: "p1"}}
      ]

      token = token(reach: :tickets, chosen_tickets: tickets)

      assert TokenWords.reach(token, ctx()) == "#12, #14 in forge · #3 in sundive"
    end

    test "a ticket in a project the viewer has left does not give its project's name" do
      tickets = [%ChosenTicket{ticket: %Ticket{number: 3, project_id: "p3"}}]
      words = TokenWords.reach(token(reach: :tickets, chosen_tickets: tickets), ctx())

      assert words == "#3 in a project you are no longer in"
    end
  end

  describe "expiry" do
    test "never expires, and the words for the time left in whole units" do
      assert TokenWords.expiry(token(expires_at: nil), @now) == {:never, "never expires"}
      assert TokenWords.expiry(token(), @now) == {:live, "in 5 days"}

      assert TokenWords.expiry(token(expires_at: DateTime.add(@now, 86_400, :second)), @now) ==
               {:live, "in 1 day"}

      assert TokenWords.expiry(token(expires_at: DateTime.add(@now, 3 * 3600 + 5, :second)), @now) ==
               {:live, "in 3 hours"}

      assert TokenWords.expiry(token(expires_at: DateTime.add(@now, 12 * 60, :second)), @now) ==
               {:live, "in 12 minutes"}

      assert TokenWords.expiry(token(expires_at: DateTime.add(@now, 30, :second)), @now) ==
               {:live, "in under a minute"}
    end

    test "a revoked or lapsed token says when, and is spent" do
      revoked = token(revoked_at: DateTime.add(@now, -2 * 3600, :second))
      assert TokenWords.expiry(revoked, @now) == {:spent, "revoked 2h ago"}

      lapsed = token(expires_at: DateTime.add(@now, -3 * 86_400, :second))
      assert TokenWords.expiry(lapsed, @now) == {:spent, "expired 3d ago"}
    end

    test "never, and under three days, are in warning; four days and a job's token are not" do
      assert TokenWords.warn_expiry?(token(expires_at: nil), @now)
      assert TokenWords.warn_expiry?(token(expires_at: DateTime.add(@now, 2 * 86_400)), @now)
      refute TokenWords.warn_expiry?(token(expires_at: DateTime.add(@now, 4 * 86_400)), @now)

      refute TokenWords.warn_expiry?(
               token(job_id: "j1", expires_at: DateTime.add(@now, 60)),
               @now
             )

      refute TokenWords.warn_expiry?(token(revoked_at: @now), @now)
    end
  end

  describe "last use and issuer" do
    test "when and through which door, or never" do
      assert TokenWords.last_used(token(), @now) == "never used"

      used = token(last_used_at: DateTime.add(@now, -2 * 3600, :second), last_used_via: :mcp)
      assert TokenWords.last_used(used, @now) == "used 2h ago via mcp"

      assert TokenWords.last_used(%{used | last_used_via: nil}, @now) == "used 2h ago via git"
    end

    test "issued by you, by an address, on the host, or not recorded" do
      assert TokenWords.issuer(token(issued_by_id: "u1"), ctx()) == "issued by you"

      other = token(issued_by_id: "u2", issued_by: %{email: "ana@example.com"})
      assert TokenWords.issuer(other, ctx()) == "issued by ana@example.com"

      assert TokenWords.issuer(token(), ctx()) == "issued on the host"

      project_token = token(owner_id: nil, project_id: "p1", reach: :project)
      assert TokenWords.issuer(project_token, ctx()) == nil

      assert TokenWords.issuer(token(job_id: "j1", owner_id: nil), ctx()) == "issued by a job"
    end
  end

  describe "row" do
    test "a token converted from an earlier one is drawn like a new one" do
      converted =
        token(
          name: "earlier token",
          areas: Areas.all(:write),
          register_projects: true,
          expires_at: nil
        )

      row = TokenWords.row(converted, ctx(), @now)

      assert row.live
      assert row.reach == "every project"
      assert row.expiry == "never expires"
      assert row.warn
      assert row.capability =~ "Write: tickets, decisions, documents, pages, build copies"
      assert row.capability =~ "Register projects"
      assert row.issuer == "issued on the host"
      assert row.last_used == "never used"
    end

    test "a job's token says so" do
      row = TokenWords.row(token(name: nil, job_id: "j1", owner_id: nil), ctx(), @now)

      assert row.name == "a job's token"
      assert row.held_by_job
    end
  end

  describe "the form's own words" do
    test "every area has a line about it" do
      for area <- Areas.areas(), do: assert(TokenWords.area_hint(area) != "")
    end

    test "five git choices, nothing that writes first, and the last is a warning on You too" do
      assert [
               {"none", _, nil},
               {"reader", _, nil},
               {"branch", _, nil},
               {"developer", _, nil},
               admin
             ] =
               TokenWords.git_choices("main", false)

      assert {"admin", "push any open ticket's branch and main", detail} = admin
      assert detail =~ "every job builds on"
      refute detail =~ "you are an administrator"

      assert {"admin", _, person} = List.last(TokenWords.git_choices("main", true))
      assert person =~ "only in projects where you are an administrator"
    end
  end
end
