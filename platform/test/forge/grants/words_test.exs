defmodule Forge.Grants.WordsTest do
  @moduledoc """
  What a job holds, in words, for its manifest and for a run told how its request was decided
  (`docs/design/tokens.md` § A job's access). Pure: structs, no database.

  What this guards: a job with no grant is told it holds its own project and the read of every
  area, a grant is told with its granter's name, and git is never worded as more than the grant's
  level.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Accounts.User
  alias Forge.Grants.{Grant, Words}
  alias Forge.Tokens.Areas

  defp grant(attrs) do
    struct!(
      Grant,
      Map.merge(
        %{
          reach: :project,
          areas: Areas.build(%{documents: :write, tickets: :read}),
          git_access: :none,
          granter: %User{email: "ana@example.test"}
        },
        Map.new(attrs)
      )
    )
  end

  test "a job with no grant holds its own project, the read of every area and its own branch" do
    assert %{
             "reach" => "game, its own project",
             "git" => "its own branch",
             "granted_by" => nil,
             "may" => may
           } = Words.access("game", nil)

    assert may =~ "Read: " and not (may =~ "Write")
  end

  test "a grant names what it reaches, what it may and who gave it" do
    access = Words.access("game", grant(reach: :every_project, git_access: :developer))

    assert access["reach"] == "every project ana@example.test is in"
    assert access["may"] == "Write: documents · Read: tickets"
    assert access["git"] == "its own branch, and push any open ticket's branch"
    assert access["granted_by"] == "ana@example.test"

    assert Words.held("game", grant([])) ==
             "reaches game, its own project · Write: documents · Read: tickets" <>
               " · git: its own branch"
  end

  test "no area held is said as nothing" do
    assert Words.may(Areas.build(%{})) == "nothing"
  end

  test "git is worded at each level, and a branch grant names its ticket when it has one" do
    words = fn attrs -> Words.git(grant(attrs)) end

    assert words.(git_access: :none) == "its own branch"
    assert words.(git_access: :reader) == "its own branch, and read every branch"
    assert words.(git_access: :branch) == "its own branch, and write one ticket's branch"

    assert words.(git_access: :branch, git_ticket: %{number: 7}) ==
             "its own branch, and write #7's branch"

    assert words.(git_access: :admin) =~ "and the default branch"
  end

  test "a request is worded with the reach, the areas and the git it asks for" do
    bound = & &1

    own = Words.event("access.requested", %{"reason" => "why", "git" => "branch"}, bound)
    assert own =~ "asked for access: "
    assert own =~ "Git: write one ticket's branch" and own =~ " · why"
    refute own =~ "reach "

    tickets =
      Words.event("access.requested", %{"reach" => "tickets", "tickets" => ["#1", "#2"]}, bound)

    assert tickets =~ "reach #1, #2"

    asked = %{"reach" => "every_project", "git" => "admin"}
    every = Words.event("access.requested", asked, bound)
    assert every =~ "reach every project" and every =~ "Git: push any open ticket's branch and"
  end

  # Activity draws `Forge.Events.detail/1`: the access events are said in these words there, and not
  # as the payload's keys and values.
  test "an access event is described in words in Activity, the reason cut where it is bounded" do
    event = fn type, payload -> %Forge.Events.Event{type: type, payload: payload} end
    long = String.duplicate("z", 300)

    asked = event.("access.requested", %{"reason" => long, "git" => "reader"})
    assert Forge.Events.detail(asked) =~ "asked for access: "
    assert Forge.Events.detail(asked) =~ "Git: read every branch"
    assert String.length(Forge.Events.summary(asked)) < String.length(Forge.Events.detail(asked))

    granted = event.("access.granted", %{"how" => "unasked", "covers" => %{}})
    assert Forge.Events.detail(granted) =~ "granted access (unasked)"
    refute Forge.Events.detail(granted) =~ "how="

    assert Forge.Events.detail(event.("access.refused", %{"comment" => "no"})) ==
             "refused the request: no"

    assert Forge.Events.detail(event.("access.withdrawn", %{})) == "withdrew the grant"
  end

  test "a grant is worded with how it was decided and what it covers" do
    bound = & &1

    as_asked = Words.event("access.granted", %{"how" => "as_asked"}, bound)
    assert as_asked =~ "granted access (as it asked)" and as_asked =~ "reaches its own project"

    unasked =
      Words.event(
        "access.granted",
        %{"covers" => %{"reach" => "projects", "projects" => ["a", "b"], "git" => "reader"}},
        bound
      )

    assert unasked =~ "(unasked)" and unasked =~ "2 chosen projects"
    assert unasked =~ "Git: read every branch"
    refute Words.event("access.granted", %{"covers" => %{"git" => "other"}}, bound) =~ "Git:"
  end
end
